import 'dart:async';

import 'package:flutter/widgets.dart';

import 'tally_backend.dart';
import 'tally_native_backend.dart';

/// Coordinates [TallyInferenceBackend] memory lifecycle against Flutter app
/// lifecycle events, OS memory-pressure notifications, idle timeouts, and
/// ledger profile switches.
///
/// Default guardrails (aligned with iOS Jetsam prevention):
/// - App backgrounded (`paused` / `detached`): unloads after **15 seconds**
///   (timer is cancelled if the app returns to `resumed` beforehand).
/// - OS `didHaveMemoryPressure`: unloads **immediately**.
/// - Idle for **90 seconds** with no inference activity: unloads automatically
///   (`mmap` warm reload takes ~150–300 ms).
/// - Ledger `ServerProfile` switch: immediately clears the pinned KV prefix
///   cache so accounts from one ledger never leak into another.
class TallyLifecycleController with WidgetsBindingObserver {
  TallyLifecycleController({
    required this.backend,
    this.backgroundUnloadDelay = defaultBackgroundUnloadDelay,
    this.idleUnloadDelay = defaultIdleUnloadDelay,
    bool autoAttach = false,
  }) {
    if (backend is NativeTallyBackend) {
      (backend as NativeTallyBackend).onActivity = recordActivity;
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

  Timer? _backgroundTimer;
  Timer? _idleTimer;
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

  /// Resets the 90-second idle unload timer after a `warmUp` or `infer` call.
  void recordActivity() {
    if (_disposed) return;
    _idleTimer?.cancel();
    _idleTimer = Timer(idleUnloadDelay, _onIdleTimeout);
  }

  void _onIdleTimeout() {
    if (_disposed) return;
    if (backend.status == TallyBackendStatus.busy) {
      // Never interrupt an active generation; reschedule instead.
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
        _scheduleBackgroundUnload();
        break;
      case AppLifecycleState.resumed:
        _cancelBackgroundUnload();
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        // Wait for paused/detached before starting the background countdown so
        // brief overlays (Face ID, Notification Center) keep the KV cache warm.
        break;
    }
  }

  @override
  void didHaveMemoryPressure() {
    if (_disposed) return;
    _cancelBackgroundUnload();
    _idleTimer?.cancel();
    _idleTimer = null;
    unawaited(_safeUnload());
  }

  void _scheduleBackgroundUnload() {
    _backgroundTimer?.cancel();
    _backgroundTimer = Timer(backgroundUnloadDelay, () {
      if (_disposed) return;
      _idleTimer?.cancel();
      _idleTimer = null;
      unawaited(_safeUnload());
    });
  }

  void _cancelBackgroundUnload() {
    _backgroundTimer?.cancel();
    _backgroundTimer = null;
  }

  Future<void> _safeUnload() async {
    try {
      await backend.unload();
    } catch (_) {
      // Lifecycle unload must never crash the app.
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    detach();
    _cancelBackgroundUnload();
    _idleTimer?.cancel();
    _idleTimer = null;
    if (backend is NativeTallyBackend &&
        identical((backend as NativeTallyBackend).onActivity, recordActivity)) {
      (backend as NativeTallyBackend).onActivity = null;
    }
  }
}
