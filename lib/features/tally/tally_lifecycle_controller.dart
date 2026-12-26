import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:tally_llm/tally_llm.dart';

import 'tally_backend.dart';
import 'tally_native_backend.dart';

/// Coordinates [TallyInferenceBackend] memory lifecycle against Flutter app
/// lifecycle events, OS memory-pressure notifications, idle timeouts, and
/// ledger profile switches.
///
/// Guardrails (aligned with iOS Jetsam prevention):
/// - App backgrounded (`paused` / `detached`):
///   1. Immediately cancels any in-flight prefill or generation;
///   2. Requests an iOS background task via [TallyBackgroundTaskBridge] so the
///      15-second grace timer can reliably execute before iOS suspends the app;
///   3. If background execution time is denied or expires early, unloads
///      immediately;
///   4. On returning to `resumed`, checks the real wall-clock deadline so an
///      overdue timer after suspension still unloads cleanly instead of being
///      silently cancelled.
/// - OS `didHaveMemoryPressure`: cancels active ops and unloads **immediately**.
/// - Idle for **90 seconds** with no activity: unloads automatically (`mmap`
///   warm reload takes ~150–300 ms); never interrupts an active `busy` op.
/// - Ledger `ServerProfile` switch: immediately clears the pinned KV prefix.
class TallyLifecycleController with WidgetsBindingObserver {
  TallyLifecycleController({
    required this.backend,
    this.backgroundUnloadDelay = defaultBackgroundUnloadDelay,
    this.backgroundSafetyMargin = defaultBackgroundSafetyMargin,
    this.idleUnloadDelay = defaultIdleUnloadDelay,
    TallyBackgroundTaskBridge? backgroundTaskBridge,
    DateTime Function()? clock,
    AppLifecycleState? Function()? lifecycleStateProvider,
    bool autoAttach = false,
  }) : _backgroundTaskBridge =
           backgroundTaskBridge ?? MethodChannelTallyBackgroundTaskBridge(),
       _clock = clock ?? DateTime.now,
       _hasCustomLifecycleStateProvider = lifecycleStateProvider != null,
       _lifecycleStateProvider =
           lifecycleStateProvider ??
           (() => WidgetsBinding.instance.lifecycleState) {
    // Do NOT claim backend ownership or overwrite onActivity until attach()
    // (or explicit bindToBackend()) so constructing an unattached controller
    // never steals the lifecycle gate from an actively attached controller.
    if (autoAttach) {
      attach();
    }
  }

  static const Duration defaultBackgroundUnloadDelay = Duration(seconds: 15);
  static const Duration defaultBackgroundSafetyMargin = Duration(seconds: 3);
  static const Duration defaultIdleUnloadDelay = Duration(seconds: 90);

  final TallyInferenceBackend backend;
  final Duration backgroundUnloadDelay;
  final Duration backgroundSafetyMargin;
  final Duration idleUnloadDelay;
  final TallyBackgroundTaskBridge _backgroundTaskBridge;
  final DateTime Function() _clock;
  final bool _hasCustomLifecycleStateProvider;
  final AppLifecycleState? Function() _lifecycleStateProvider;

  /// Unique identity token representing this controller instance when managing
  /// [NativeTallyBackend]'s background suspension gate.
  final Object _lifecycleOwner = Object();

  /// Stored callback instance so [dispose] unbinds reliably via [identical].
  late final VoidCallback _activityCallback = recordActivity;

  Timer? _backgroundTimer;
  Timer? _idleTimer;
  DateTime? _backgroundDeadline;
  int _backgroundEpoch = 0;
  int? _activeBgTaskToken;
  bool _isBackgrounded = false;
  bool _attached = false;
  bool _boundToBackend = false;
  bool _disposed = false;

  bool get isAttached => _attached;
  bool get isBoundToBackend => _boundToBackend;
  bool get isBackgrounded => _isBackgrounded;
  bool get hasPendingBackgroundUnload => _backgroundTimer?.isActive ?? false;
  bool get hasPendingIdleUnload => _idleTimer?.isActive ?? false;

  void _syncLifecycleState(AppLifecycleState? state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _onBackgrounded();
        break;
      case AppLifecycleState.resumed:
        _onResumed();
        break;
      case AppLifecycleState.inactive:
      case null:
        break;
    }
  }

  /// Explicitly claims ownership of [backend]'s lifecycle gate and activity
  /// hook, and synchronizes against [initialState] (or the injected
  /// `lifecycleStateProvider` / current `WidgetsBinding` state when attached)
  /// so manual takeover while backgrounded immediately enforces the gate.
  void bindToBackend({AppLifecycleState? initialState}) {
    if (_disposed) return;
    _boundToBackend = true;
    if (backend is NativeTallyBackend) {
      final nativeBackend = backend as NativeTallyBackend;
      nativeBackend.claimLifecycleOwner(_lifecycleOwner);
      nativeBackend.onActivity = _activityCallback;
    }
    final stateToSync =
        initialState ??
        ((_hasCustomLifecycleStateProvider || _attached)
            ? _lifecycleStateProvider()
            : null);
    _syncLifecycleState(stateToSync);
  }

  void _unbindBackendIfOwner() {
    _boundToBackend = false;
    if (backend is NativeTallyBackend) {
      final nativeBackend = backend as NativeTallyBackend;
      // Never lift background suspension on detach/disposal: releasing an old
      // controller must neither impersonate a foreground resume nor override a
      // newer controller that has taken over ownership.
      nativeBackend.releaseLifecycleOwner(_lifecycleOwner);
      if (identical(nativeBackend.onActivity, _activityCallback)) {
        nativeBackend.onActivity = null;
      }
    }
  }

  /// Registers this controller with [WidgetsBinding.instance], transfers
  /// backend lifecycle ownership + activity callback, and immediately
  /// synchronizes against the current [AppLifecycleState] so a controller
  /// attached while the app is already backgrounded still enforces the
  /// background suspension gate and unload schedule.
  void attach() {
    if (_attached || _disposed) return;
    WidgetsBinding.instance.addObserver(this);
    _attached = true;
    bindToBackend(initialState: _lifecycleStateProvider());
  }

  /// Unregisters from [WidgetsBinding.instance] (when attached) and always
  /// conditionally releases backend ownership by identity without lifting any
  /// active background suspension gate.
  void detach() {
    if (_attached) {
      WidgetsBinding.instance.removeObserver(this);
      _attached = false;
    }
    _unbindBackendIfOwner();
  }

  /// Resets the 90-second idle unload timer after loading or returning to idle.
  void recordActivity() {
    if (_disposed) return;
    _idleTimer?.cancel();
    _idleTimer = Timer(idleUnloadDelay, _onIdleTimeout);
  }

  void _onIdleTimeout() {
    if (_disposed) return;
    if (backend.status == TallyBackendStatus.busy) {
      // Never interrupt an active generation or prefix warm-up; reschedule.
      recordActivity();
      return;
    }
    if (backend.status == TallyBackendStatus.ready ||
        backend.status == TallyBackendStatus.loading) {
      unawaited(_safeUnload());
    }
  }

  /// Evicts any pinned KV prefix immediately when the active ledger profile
  /// changes so system-prompt accounts cannot leak across ledgers.
  Future<void> onLedgerProfileChanged() async {
    if (_disposed) return;
    await backend.clearKvCache();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _onBackgrounded();
        break;
      case AppLifecycleState.resumed:
        _onResumed();
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        break;
    }
  }

  @override
  void didHaveMemoryPressure() {
    if (_disposed) return;
    _backgroundEpoch++;
    final tokenToEnd = _activeBgTaskToken;
    _activeBgTaskToken = null;
    _cancelBackgroundUnload();
    _backgroundDeadline = null;
    _idleTimer?.cancel();
    _idleTimer = null;
    unawaited(_cancelAndUnloadAndEndBgTask(tokenToEnd));
  }

  void _onBackgrounded() {
    _isBackgrounded = true;
    // Immediately close new load/warmUp/infer entry points while backgrounded
    // so neither an initially unloaded backend nor a freshly unloaded backend
    // can start loading weights in the background.
    if (backend is NativeTallyBackend) {
      (backend as NativeTallyBackend).setBackgroundSuspended(
        true,
        owner: _lifecycleOwner,
      );
    }

    final epoch = ++_backgroundEpoch;
    final previousToken = _activeBgTaskToken;
    _activeBgTaskToken = null;
    if (previousToken != null) {
      unawaited(_safeEndBackgroundTask(previousToken));
    }
    _cancelBackgroundUnload();

    final startedAt = _clock();
    _backgroundDeadline = startedAt.add(backgroundUnloadDelay);

    // Immediately cancel in-flight prefill/generation so unload is never stuck
    // waiting behind heavy compute during backgrounding.
    unawaited(_safeCancel());

    if (backend.status == TallyBackendStatus.unloaded) {
      return;
    }

    // Allocate a process-wide monotonic token so recreating controllers can
    // never collide with an in-flight native reply from a prior controller.
    final token = allocateTallyBackgroundTaskToken();
    _activeBgTaskToken = token;

    // Arm the Dart grace timer immediately so FakeAsync and non-iOS platforms
    // honor the 15s delay synchronously, while simultaneously acquiring an iOS
    // native background task so iOS does not suspend the process early.
    _armBackgroundUnloadTimer(
      epoch: epoch,
      token: token,
      delay: backgroundUnloadDelay,
    );

    unawaited(_acquireNativeBackgroundTask(epoch, token, startedAt));
  }

  void _armBackgroundUnloadTimer({
    required int epoch,
    required int token,
    required Duration delay,
  }) {
    _cancelBackgroundUnload();
    _backgroundTimer = Timer(delay, () {
      if (_disposed || _backgroundEpoch != epoch) return;
      _backgroundDeadline = null;
      _idleTimer?.cancel();
      _idleTimer = null;
      if (_activeBgTaskToken == token) {
        _activeBgTaskToken = null;
      }
      unawaited(_unloadAndEndBgTask(token));
    });
  }

  Future<void> _acquireNativeBackgroundTask(
    int epoch,
    int token,
    DateTime startedAt,
  ) async {
    TallyBackgroundTaskGrant grant;
    try {
      grant = await _backgroundTaskBridge.beginBackgroundTask(
        token: token,
        onExpired: (int expiredToken) {
          if (_disposed ||
              _backgroundEpoch != epoch ||
              expiredToken != token) {
            return;
          }
          _cancelBackgroundUnload();
          _backgroundDeadline = null;
          _idleTimer?.cancel();
          _idleTimer = null;
          if (_activeBgTaskToken == token) {
            _activeBgTaskToken = null;
          }
          unawaited(_cancelAndUnloadAndEndBgTask(token));
        },
      );
    } catch (_) {
      grant = TallyBackgroundTaskGrant(granted: false, token: token);
    }

    if (_disposed || _backgroundEpoch != epoch) {
      // Stale begin reply: release ONLY this stale token so any newer
      // background cycle's active token and expiry callback stay intact.
      if (grant.granted) {
        unawaited(_safeEndBackgroundTask(token));
      }
      return;
    }

    if (!grant.granted) {
      // OS refused background execution time: unload immediately rather than
      // risking suspension while holding model/Metal buffers.
      _cancelBackgroundUnload();
      _backgroundDeadline = null;
      _idleTimer?.cancel();
      _idleTimer = null;
      if (_activeBgTaskToken == token) {
        _activeBgTaskToken = null;
      }
      await _cancelAndUnloadAndEndBgTask(token);
      return;
    }

    // Schedule unload at the earlier of `backgroundUnloadDelay` (15s) and
    // `remainingTime - backgroundSafetyMargin` so Metal teardown finishes
    // well before iOS fires expirationHandler or suspends the process.
    final osRemaining = grant.remainingTime;
    if (osRemaining != null) {
      final safeWindow = osRemaining - backgroundSafetyMargin;
      final clampedSafe = safeWindow.isNegative ? Duration.zero : safeWindow;
      if (clampedSafe < backgroundUnloadDelay) {
        _backgroundDeadline = startedAt.add(clampedSafe);
        final elapsed = _clock().difference(startedAt);
        final remainingDelay = clampedSafe - elapsed;
        if (remainingDelay <= Duration.zero) {
          _cancelBackgroundUnload();
          _backgroundDeadline = null;
          _idleTimer?.cancel();
          _idleTimer = null;
          if (_activeBgTaskToken == token) {
            _activeBgTaskToken = null;
          }
          await _cancelAndUnloadAndEndBgTask(token);
        } else {
          _armBackgroundUnloadTimer(
            epoch: epoch,
            token: token,
            delay: remainingDelay,
          );
        }
      }
    }
  }

  void _onResumed() {
    _isBackgrounded = false;
    if (backend is NativeTallyBackend) {
      (backend as NativeTallyBackend).setBackgroundSuspended(
        false,
        owner: _lifecycleOwner,
      );
    }

    _backgroundEpoch++;
    final deadline = _backgroundDeadline;
    _backgroundDeadline = null;
    _cancelBackgroundUnload();
    final tokenToEnd = _activeBgTaskToken;
    _activeBgTaskToken = null;
    if (tokenToEnd != null) {
      unawaited(_safeEndBackgroundTask(tokenToEnd));
    }

    // If iOS suspended the process before the Dart timer fired and the real
    // wall-clock deadline has already passed on resume, still release stale
    // buffers instead of silently keeping them past the 15s budget.
    if (deadline != null &&
        !_clock().isBefore(deadline) &&
        backend.status != TallyBackendStatus.unloaded) {
      _idleTimer?.cancel();
      _idleTimer = null;
      unawaited(_safeUnload());
    }
  }

  void _cancelBackgroundUnload() {
    _backgroundTimer?.cancel();
    _backgroundTimer = null;
  }

  Future<void> _safeCancel() async {
    try {
      await backend.cancel();
    } catch (_) {
      // Best-effort cancellation on lifecycle transition.
    }
  }

  Future<void> _safeUnload() async {
    try {
      await backend.unload();
    } catch (_) {
      // Lifecycle unload must never crash the app.
    }
  }

  Future<void> _safeEndBackgroundTask(int? token) async {
    if (token == null) return;
    try {
      await _backgroundTaskBridge.endBackgroundTask(token);
    } catch (_) {
      // Best-effort OS background task release.
    }
  }

  Future<void> _unloadAndEndBgTask(int? token) async {
    await _safeUnload();
    await _safeEndBackgroundTask(token);
  }

  Future<void> _cancelAndUnloadAndEndBgTask(int? token) async {
    await _safeCancel();
    await _safeUnload();
    await _safeEndBackgroundTask(token);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _isBackgrounded = false;
    _backgroundEpoch++;
    detach();
    _cancelBackgroundUnload();
    _backgroundDeadline = null;
    _idleTimer?.cancel();
    _idleTimer = null;
    final tokenToEnd = _activeBgTaskToken;
    _activeBgTaskToken = null;
    if (tokenToEnd != null) {
      unawaited(_safeEndBackgroundTask(tokenToEnd));
    }
    _unbindBackendIfOwner();
  }
}
