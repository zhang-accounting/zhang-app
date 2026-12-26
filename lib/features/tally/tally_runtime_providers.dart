import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tally_llm/tally_llm.dart';

import '../../data/profiles/profile_providers.dart';
import 'tally_backend.dart';
import 'tally_lifecycle_controller.dart';
import 'tally_model_manager.dart';
import 'tally_native_backend.dart';

/// Factory creating the [TallyInferenceBackend] managed by [TallyRuntime].
typedef TallyBackendFactory = TallyInferenceBackend Function(
  TallyModelManager modelManager,
  SharedPreferences prefs,
);

/// Default production backend factory wrapping [NativeTallyBackend].
///
/// Reads the installed `.gguf` file path dynamically from [modelManager] on
/// each load and persists native circuit-breaker state in [prefs] so
/// unsupported 32-bit or low-memory devices degrade cleanly.
TallyInferenceBackend createDefaultNativeTallyBackend(
  TallyModelManager modelManager,
  SharedPreferences prefs,
) {
  return NativeTallyBackend(
    configProvider: () {
      if (modelManager.isModelAccessSuspended) {
        throw const TallyNativeException(
          TallyErrorCode.cancelled,
          'Tally model file access is suspended during deletion or replacement',
        );
      }
      final path = modelManager.value.installedFilePath;
      if (path == null || path.isEmpty) {
        throw const TallyNativeException(
          TallyErrorCode.modelLoad,
          'No installed Tally model file available',
        );
      }
      return TallyEngineConfig(modelPath: path);
    },
    circuitBreakerStore: SharedPrefsTallyCircuitBreakerStore(prefs),
  );
}

/// Coordinates the app-wide [TallyInferenceBackend], its
/// [TallyLifecycleController], and pre-delete `unload()` registration on
/// [TallyModelManager].
class TallyRuntime {
  TallyRuntime({
    required this.backend,
    required this.modelManager,
    TallyLifecycleController? lifecycle,
    this.ownsBackend = false,
    bool attachLifecycle = true,
  }) : lifecycle = lifecycle ?? TallyLifecycleController(backend: backend) {
    modelManager.addDeleteLifecycleHooks(
      onBeginDelete: _onBeginDelete,
      onEndDelete: _onEndDelete,
    );
    // Synchronously inherit any already-active model deletion/replacement
    // suspension so a runtime constructed mid-deletion never loads a stale
    // model path from disk.
    if (modelManager.isModelAccessSuspended && backend is TallyDeletionGate) {
      (backend as TallyDeletionGate).setDeletionSuspended(true);
      _heldDeleteGates++;
    }
    if (attachLifecycle) {
      this.lifecycle.attach();
    }
  }

  final TallyInferenceBackend backend;
  final TallyLifecycleController lifecycle;
  final TallyModelManager modelManager;
  final bool ownsBackend;

  late final TallyBeforeDeleteHook _onBeginDelete =
      _suspendAndUnloadBeforeDelete;
  late final TallyAfterDeleteHook _onEndDelete = _resumeAfterDelete;
  int _heldDeleteGates = 0;
  bool _disposed = false;

  bool get isDisposed => _disposed;

  Future<void> _suspendAndUnloadBeforeDelete() async {
    if (_disposed) return;
    if (backend is TallyDeletionGate) {
      (backend as TallyDeletionGate).setDeletionSuspended(true);
      _heldDeleteGates++;
    }
    try {
      await backend.cancel();
    } catch (_) {
      // Best-effort cancellation before unload.
    }
    await backend.unload();
  }

  void _resumeAfterDelete() {
    if (_heldDeleteGates <= 0) return;
    _heldDeleteGates--;
    if (backend is TallyDeletionGate) {
      (backend as TallyDeletionGate).setDeletionSuspended(false);
    }
  }

  /// Evicts the pinned ledger system-prompt KV prefix without unloading the
  /// 272 MB model weights when switching between `ServerProfile` sessions.
  ///
  /// If KV eviction fails (e.g. worker error), falls back to unloading the
  /// backend so stale ledger accounts can never leak across profiles and no
  /// uncaught async exception escapes.
  Future<void> onLedgerProfileChanged() async {
    if (_disposed) return;
    try {
      await lifecycle.onLedgerProfileChanged();
    } catch (_) {
      try {
        await backend.unload();
      } catch (_) {
        // Best-effort safety teardown on ledger switch.
      }
    }
  }

  /// Syncs any tripped circuit-breaker or unsupported-platform runtime state
  /// back into [TallyModelManager] so both Settings and Entry UI degrade
  /// consistently within the current session.
  Future<void> syncCircuitBreakerState() async {
    if (_disposed) return;
    await modelManager.initialize(force: true);
  }

  /// Backwards-compatible alias for [syncCircuitBreakerState].
  Future<void> syncUnsupportedPlatform() => syncCircuitBreakerState();

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    modelManager.removeDeleteLifecycleHooks(
      onBeginDelete: _onBeginDelete,
      onEndDelete: _onEndDelete,
    );
    while (_heldDeleteGates > 0) {
      _heldDeleteGates--;
      if (backend is TallyDeletionGate) {
        (backend as TallyDeletionGate).setDeletionSuspended(false);
      }
    }
    lifecycle.dispose();
    if (ownsBackend && backend is NativeTallyBackend) {
      unawaited((backend as NativeTallyBackend).dispose());
    }
  }
}

/// App-lifetime holder owned by `LedgerSessionHost` (alongside
/// [TallyModelManagerSlot]) so a single [TallyRuntime] survives switching
/// between `ServerProfile` sessions without reloading model weights while
/// immediately evicting the previous ledger's KV prefix.
class TallyRuntimeSlot {
  TallyRuntime? _instance;
  bool _disposed = false;

  TallyRuntime? get current => _instance;

  TallyRuntime getOrCreate(TallyRuntime Function() create) {
    if (_disposed) {
      throw StateError('TallyRuntimeSlot has been disposed.');
    }
    return _instance ??= create();
  }

  /// Clears the active ledger's pinned KV prefix when the active
  /// `ServerProfile` changes.
  Future<void> onLedgerProfileChanged() async {
    if (_disposed) return;
    final runtime = _instance;
    if (runtime != null) {
      await runtime.onLedgerProfileChanged();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _instance?.dispose();
    _instance = null;
  }
}

/// Overridden by `LedgerSessionHost` so every ledger session shares the same
/// app-wide [TallyRuntime]. `null` outside `LedgerSessionHost`.
final tallyRuntimeSlotProvider = Provider<TallyRuntimeSlot?>((ref) => null);

/// Overridable factory for building the [TallyInferenceBackend] inside
/// [tallyRuntimeProvider]. Tests may override either this factory (to also
/// exercise [TallyRuntime]'s lifecycle + before-delete hook) or
/// [tallyInferenceBackendProvider] directly.
final tallyBackendFactoryProvider = Provider<TallyBackendFactory>(
  (ref) => createDefaultNativeTallyBackend,
);

/// App-wide [TallyRuntime] singleton (survives ledger switches inside
/// `LedgerSessionHost`, or container-scoped in standalone unit/widget tests).
final tallyRuntimeProvider = Provider<TallyRuntime>((ref) {
  final slot = ref.watch(tallyRuntimeSlotProvider);
  if (slot != null) {
    return slot.getOrCreate(() {
      final modelManager = ref.read(tallyModelManagerInstanceProvider);
      final prefs = ref.read(sharedPreferencesProvider);
      final factory = ref.read(tallyBackendFactoryProvider);
      final backend = factory(modelManager, prefs);
      final ownsBackend = identical(factory, createDefaultNativeTallyBackend);
      return TallyRuntime(
        backend: backend,
        modelManager: modelManager,
        ownsBackend: ownsBackend,
      );
    });
  }
  final modelManager = ref.watch(tallyModelManagerInstanceProvider);
  final prefs = ref.watch(sharedPreferencesProvider);
  final factory = ref.watch(tallyBackendFactoryProvider);
  final backend = factory(modelManager, prefs);
  final ownsBackend = identical(factory, createDefaultNativeTallyBackend);
  final runtime = TallyRuntime(
    backend: backend,
    modelManager: modelManager,
    ownsBackend: ownsBackend,
  );
  ref.onDispose(runtime.dispose);
  return runtime;
});

/// Active [TallyInferenceBackend] used by smart-fill UI screens.
///
/// Easily overridable with a `FakeTallyBackend` in widget tests.
final tallyInferenceBackendProvider = Provider<TallyInferenceBackend>(
  (ref) => ref.watch(tallyRuntimeProvider).backend,
);

/// Active [TallyReceiptOcrBridge] used by `NewTransactionScreen` for 100%
/// offline receipt scanning (Apple Vision on iOS, ML Kit on Android).
///
/// Easily overridable with [FakeTallyReceiptOcrBridge] in widget tests.
final tallyReceiptOcrBridgeProvider = Provider<TallyReceiptOcrBridge>(
  (ref) => MethodChannelTallyReceiptOcrBridge(),
);
