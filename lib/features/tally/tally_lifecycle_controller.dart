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
    this.idleUnloadDelay = defaultIdleUnloadDelay,
    TallyBackgroundTaskBridge? backgroundTaskBridge,
    DateTime Function()? clock,
    bool autoAttach = false,
  }) : _backgroundTaskBridge =
           backgroundTaskBridge ?? MethodChannelTallyBackgroundTaskBridge(),
       _clock = clock ?? DateTime.now {
    if (backend is NativeTallyBackend) {
      (backend as NativeTallyBackend).onActivity = _activityCallback;
    }
    if (autoAttach) {
      attach();
    }
  }

  static const Duration defaultBackgroundUnloadDelay = Duration(seconds: 15);
  static const Duration defaultIdleUnloadDelay = Duration(seconds: 90);

  final TallyInferenceBackend backend;
  final Duration backgroundUnloadDelay;
  final Duration idleUnloadDelay;
  final TallyBackgroundTaskBridge _backgroundTaskBridge;
  final DateTime Function() _clock;

  /// Stored callback instance so [dispose] unbinds reliably via [identical].
  late final VoidCallback _activityCallback = recordActivity;

  Timer? _backgroundTimer;
  Timer? _idleTimer;
  DateTime? _backgroundDeadline;
  int _backgroundEpoch = 0;
  bool _attached = false;
  bool _disposed = false;

  bool get isAttached => _attached;
  bool get hasPendingBackgroundUnload => _backgroundTimer?.isActive ?? false;
  bool get hasPendingIdleUnload => _idleTimer?.isActive ?? false;

  /// Registers this controller with [WidgetsBinding.instance].
  void attach() {
    if (_attached || _disposed) return;
    WidgetsBinding.instance.addObserver(this);
    _attached = true;
  }

  /// Unregisters from [WidgetsBinding.instance] without disposing timers.
  void detach() {
    if (!_attached) return;
    WidgetsBinding.instance.removeObserver(this);
    _attached = false;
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
    _cancelBackgroundUnload();
    _backgroundDeadline = null;
    _idleTimer?.cancel();
    _idleTimer = null;
    unawaited(_cancelAndUnloadAndEndBgTask());
  }

  void _onBackgrounded() {
    final epoch = ++_backgroundEpoch;
    _cancelBackgroundUnload();
    _backgroundDeadline = _clock().add(backgroundUnloadDelay);

    // Immediately cancel in-flight prefill/generation so unload is never stuck
    // waiting behind heavy compute during backgrounding.
    unawaited(_safeCancel());

    if (backend.status == TallyBackendStatus.unloaded) {
      return;
    }

    // Arm the Dart grace timer immediately so FakeAsync and non-iOS platforms
    // honor the 15s delay synchronously, while simultaneously acquiring an iOS
    // native background task so iOS does not suspend the process early.
    _backgroundTimer = Timer(backgroundUnloadDelay, () {
      if (_disposed || _backgroundEpoch != epoch) return;
      _backgroundDeadline = null;
      _idleTimer?.cancel();
      _idleTimer = null;
      unawaited(_unloadAndEndBgTask());
    });

    unawaited(_acquireNativeBackgroundTask(epoch));
  }

  Future<void> _acquireNativeBackgroundTask(int epoch) async {
    bool granted;
    try {
      granted = await _backgroundTaskBridge.beginBackgroundTask(
        onExpired: () {
          if (_disposed || _backgroundEpoch != epoch) return;
          _cancelBackgroundUnload();
          _backgroundDeadline = null;
          _idleTimer?.cancel();
          _idleTimer = null;
          unawaited(_cancelAndUnloadAndEndBgTask());
        },
      );
    } catch (_) {
      granted = false;
    }

    if (_disposed || _backgroundEpoch != epoch) {
      if (granted) {
        unawaited(_safeEndBackgroundTask());
      }
      return;
    }

    if (!granted) {
      // OS refused background execution time: unload immediately rather than
      // risking suspension while holding model/Metal buffers.
      _cancelBackgroundUnload();
      _backgroundDeadline = null;
      _idleTimer?.cancel();
      _idleTimer = null;
      await _cancelAndUnloadAndEndBgTask();
    }
  }

  void _onResumed() {
    _backgroundEpoch++;
    final deadline = _backgroundDeadline;
    _backgroundDeadline = null;
    _cancelBackgroundUnload();
    unawaited(_safeEndBackgroundTask());

    // If iOS suspended the process before the Dart timer fired and the real
    // wall-clock deadline has already passed on resume, still release stale
    // buffers instead of silently keeping them past the 15s budget.
    if (deadline != null && !_clock().isBefore(deadline)) {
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

  Future<void> _safeEndBackgroundTask() async {
    try {
      await _backgroundTaskBridge.endBackgroundTask();
    } catch (_) {
      // Best-effort OS background task release.
    }
  }

  Future<void> _unloadAndEndBgTask() async {
    await _safeUnload();
    await _safeEndBackgroundTask();
  }

  Future<void> _cancelAndUnloadAndEndBgTask() async {
    await _safeCancel();
    await _safeUnload();
    await _safeEndBackgroundTask();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _backgroundEpoch++;
    detach();
    _cancelBackgroundUnload();
    _backgroundDeadline = null;
    _idleTimer?.cancel();
    _idleTimer = null;
    unawaited(_safeEndBackgroundTask());
    if (backend is NativeTallyBackend &&
        identical(
          (backend as NativeTallyBackend).onActivity,
          _activityCallback,
        )) {
      (backend as NativeTallyBackend).onActivity = null;
    }
  }
}
