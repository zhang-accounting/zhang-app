import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tally_llm/tally_llm.dart';

import 'tally_backend.dart';
import 'tally_prompt.dart';

/// Persistence hook for the local native runtime circuit breaker.
///
/// When native initialization fails on an unsupported architecture (e.g.
/// 32-bit `armeabi-v7a` devices where `libtally_llm.so` is intentionally
/// omitted) or hits an unrecoverable native error, the circuit breaker records
/// the reason locally so the app degrades cleanly to manual transaction entry.
abstract interface class TallyCircuitBreakerStore {
  String? readReason();
  Future<void> writeReason(String reason);
  Future<void> clear();
}

/// In-memory [TallyCircuitBreakerStore] for tests and ephemeral runtimes.
class InMemoryTallyCircuitBreakerStore implements TallyCircuitBreakerStore {
  InMemoryTallyCircuitBreakerStore([this._reason]);

  String? _reason;

  @override
  String? readReason() => _reason;

  @override
  Future<void> writeReason(String reason) async {
    _reason = reason;
  }

  @override
  Future<void> clear() async {
    _reason = null;
  }
}

/// [SharedPreferences]-backed [TallyCircuitBreakerStore] persisted across app
/// restarts until cleared (e.g. after downloading/importing a fresh model or
/// re-enabling local AI in settings).
class SharedPrefsTallyCircuitBreakerStore implements TallyCircuitBreakerStore {
  SharedPrefsTallyCircuitBreakerStore(
    this._prefs, {
    this.prefsKey = defaultPrefsKey,
  });

  static const String defaultPrefsKey = 'tally.native_circuit_breaker_reason';

  final SharedPreferences _prefs;
  final String prefsKey;

  @override
  String? readReason() => _prefs.getString(prefsKey);

  @override
  Future<void> writeReason(String reason) => _prefs.setString(prefsKey, reason);

  @override
  Future<void> clear() => _prefs.remove(prefsKey);
}

/// Production [TallyInferenceBackend] backed by the thin C-ABI `llama.cpp` FFI
/// plugin running inside a persistent background Worker Isolate.
///
/// Key safety invariants:
/// - **Atomic prefix + generation**: Never skips prefix reconciliation using a
///   stale Dart-side hash cache; the Worker Isolate atomically checks the
///   native engine's pinned prefix hash, prefills or clears KV as needed, and
///   runs generation inside one serialized command.
/// - **Full-lifecycle cancellation & ledger isolation**: Every `load`,
///   `warmUp`, and `infer` captures a ledger + operation generation before its
///   first `await` and re-checks it after every `await`. Stale/cancelled calls
///   return `cancelled: true` and never overwrite [lastTelemetry].
/// - **Pre-Metal memory guard**: Checks lightweight OS available memory before
///   creating the engine or probing Metal; treats `0` or unknown memory under
///   a positive threshold as transient [TallyErrorCode.insufficientMemory].
/// - **Idle timer safety**: Both `warmUp` and `infer` keep [status] at
///   [TallyBackendStatus.busy], and [onActivity] fires both after loading and
///   whenever operations return to idle (including after errors or cancels).
class NativeTallyBackend implements TallyInferenceBackend, TallyDeletionGate {
  NativeTallyBackend({
    required this.configProvider,
    TallyRuntimeExecutor? executor,
    TallyCircuitBreakerStore? circuitBreakerStore,
    this.onActivity,
  }) : _executor = executor ?? IsolateTallyWorkerClient(),
       _ownsExecutor = executor == null,
       _circuitBreakerStore =
           circuitBreakerStore ?? InMemoryTallyCircuitBreakerStore() {
    final persistedReason = _circuitBreakerStore.readReason();
    if (persistedReason != null && persistedReason.isNotEmpty) {
      _circuitBreakerReason = persistedReason;
      _status = TallyBackendStatus.error;
    }
    _executor.onWorkerExited = _workerExitCallback;
  }

  final TallyEngineConfig Function() configProvider;
  final TallyRuntimeExecutor _executor;
  final bool _ownsExecutor;
  final TallyCircuitBreakerStore _circuitBreakerStore;

  /// Optional hook invoked whenever the backend becomes ready/idle so
  /// [TallyLifecycleController] can arm or reset its 90-second idle timer.
  VoidCallback? onActivity;

  late final VoidCallback _workerExitCallback = _handleWorkerExited;

  TallyBackendStatus _status = TallyBackendStatus.unloaded;
  TallyBackendCapabilities _capabilities = const TallyBackendCapabilities(
    backendName: 'native',
    supportsKvPrefixCache: true,
    supportsGbnfGrammar: true,
    maxContextTokens: 2048,
  );
  TallyRuntimeInfo? _runtimeInfo;
  TallyGenerationResult? _lastTelemetry;
  String? _circuitBreakerReason;
  Object? _lastError;

  Future<void>? _loadInFlight;
  int? _loadInFlightOpGen;
  int? _loadInFlightLedgerGen;
  Future<void>? _unloadInFlight;

  /// Monotonically incremented on [clearKvCache], [unload], [dispose], and
  /// unexpected worker exit to isolate ledger sessions across async boundaries.
  int _ledgerGeneration = 0;

  /// Monotonically incremented on [cancel], [clearKvCache], [unload],
  /// [dispose], background suspension, and unexpected worker exit so
  /// cancellation covers `load`, `warmUp`, and `infer` alike.
  int _operationGeneration = 0;

  int _busyOps = 0;
  int _inferSeq = 0;
  int? _activeInferSeq;
  Object? _lifecycleOwner;
  bool _backgroundSuspended = false;
  int _deletionSuspensionCount = 0;
  bool _disposed = false;

  @override
  TallyBackendStatus get status => _status;

  @override
  TallyBackendCapabilities get capabilities => _capabilities;

  @override
  int get sessionGeneration => _ledgerGeneration;

  @override
  int get operationGeneration => _operationGeneration;

  bool get isBackgroundSuspended => _backgroundSuspended;

  @override
  bool get isDeletionSuspended => _deletionSuspensionCount > 0;

  bool get _isEntrySuspended =>
      _backgroundSuspended || _deletionSuspensionCount > 0;

  @override
  void setDeletionSuspended(bool suspended) {
    if (_disposed) return;
    if (suspended) {
      _deletionSuspensionCount++;
      _operationGeneration++;
      _activeInferSeq = null;
    } else if (_deletionSuspensionCount > 0) {
      _deletionSuspensionCount--;
    }
  }

  /// Registers [owner] as the active lifecycle controller managing background
  /// suspension so disposing a superseded controller cannot lift suspension.
  void claimLifecycleOwner(Object owner) {
    if (_disposed) return;
    _lifecycleOwner = owner;
  }

  /// Releases lifecycle controller ownership if [owner] is still the active
  /// holder. Never lifts [_backgroundSuspended] on disposal so tearing down a
  /// controller while the app is still backgrounded cannot impersonate a
  /// foreground resume.
  void releaseLifecycleOwner(Object owner) {
    if (identical(_lifecycleOwner, owner)) {
      _lifecycleOwner = null;
    }
  }

  /// Closes or re-opens new `load`/`warmUp`/`infer` entry points while the app
  /// is backgrounded so weights can never be loaded in the background.
  ///
  /// When [owner] is supplied and another controller has already claimed
  /// ownership via [claimLifecycleOwner], the stale controller's update is
  /// ignored.
  void setBackgroundSuspended(bool suspended, {Object? owner}) {
    if (_disposed) return;
    if (owner != null &&
        _lifecycleOwner != null &&
        !identical(_lifecycleOwner, owner)) {
      return;
    }
    if (_backgroundSuspended == suspended) return;
    _backgroundSuspended = suspended;
    if (suspended) {
      _operationGeneration++;
      _activeInferSeq = null;
    }
  }

  void _handleWorkerExited() {
    if (_disposed) return;
    _ledgerGeneration++;
    _operationGeneration++;
    _activeInferSeq = null;
    _lastTelemetry = null;
    _loadInFlight = null;
    _loadInFlightOpGen = null;
    _loadInFlightLedgerGen = null;
    if (!isCircuitBroken) {
      _status = TallyBackendStatus.unloaded;
    }
  }

  TallyRuntimeInfo? get runtimeInfo => _runtimeInfo;

  TallyGenerationResult? get lastTelemetry => _lastTelemetry;

  bool get isCircuitBroken => _circuitBreakerReason != null;

  String? get circuitBreakerReason => _circuitBreakerReason;

  Object? get lastError => _lastError;

  /// Queries platform runtime info (Metal/CPU backend, ABI, available memory)
  /// on the Worker Isolate without loading model weights or initializing Metal.
  Future<TallyRuntimeInfo> probeRuntimeInfo() async {
    _ensureNotDisposed();
    try {
      final info = await _executor.runtimeInfo();
      _runtimeInfo = info;
      _capabilities = TallyBackendCapabilities(
        backendName: info.backendName,
        supportsKvPrefixCache: true,
        supportsGbnfGrammar: true,
        maxContextTokens: configProvider().nCtx,
      );
      return info;
    } on TallyNativeException catch (e) {
      if (e.code == TallyErrorCode.unsupportedPlatform) {
        await _tripCircuitBreaker(e.message, e);
      }
      rethrow;
    }
  }

  /// Queries currently available memory on the Worker Isolate without touching
  /// Metal or loading weights.
  Future<int> availableMemoryBytes() async {
    _ensureNotDisposed();
    return _executor.availableMemoryBytes();
  }

  /// Clears a persisted circuit-breaker flag so the backend can attempt native
  /// initialization again (e.g. after importing a valid model).
  Future<void> resetCircuitBreaker() async {
    _circuitBreakerReason = null;
    _lastError = null;
    await _circuitBreakerStore.clear();
    if (_status == TallyBackendStatus.error) {
      _status = TallyBackendStatus.unloaded;
    }
  }

  /// Waits for any in-progress unload to finish before allowing a new load.
  Future<void> _awaitPendingUnload() async {
    while (_unloadInFlight != null) {
      await _unloadInFlight;
    }
  }

  bool _isStale(int ledgerGen, int opGen) =>
      _disposed ||
      _isEntrySuspended ||
      _ledgerGeneration != ledgerGen ||
      _operationGeneration != opGen;

  Future<void> _safeExecutorUnload() async {
    try {
      await _executor.unload();
    } catch (_) {
      // Rollback cleanup must never mask the primary failure reason.
    }
  }

  /// Loads model weights on the background Worker Isolate if not already ready.
  Future<void> ensureLoaded() async {
    _ensureNotDisposed();
    if (_isEntrySuspended) {
      throw TallyNativeException(
        TallyErrorCode.cancelled,
        isDeletionSuspended
            ? 'Native runtime suspended during model deletion'
            : 'Native runtime suspended in background',
      );
    }
    await _ensureLoadedFor(_ledgerGeneration, _operationGeneration);
  }

  Future<void> _ensureLoadedFor(int ledgerGen, int opGen) async {
    while (true) {
      await _awaitPendingUnload();
      if (_isStale(ledgerGen, opGen)) {
        throw const TallyNativeException(
          TallyErrorCode.cancelled,
          'Load cancelled before starting',
        );
      }

      if (isCircuitBroken) {
        _status = TallyBackendStatus.error;
        throw TallyNativeException(
          TallyErrorCode.circuitBroken,
          'Native Tally runtime disabled: $_circuitBreakerReason',
        );
      }
      if (_status == TallyBackendStatus.ready ||
          _status == TallyBackendStatus.busy) {
        return;
      }

      final inFlight = _loadInFlight;
      if (inFlight != null) {
        final sameGeneration =
            _loadInFlightLedgerGen == ledgerGen && _loadInFlightOpGen == opGen;
        if (sameGeneration) {
          await inFlight;
          if (_isStale(ledgerGen, opGen)) {
            throw const TallyNativeException(
              TallyErrorCode.cancelled,
              'Load cancelled while awaiting in-flight initialization',
            );
          }
          if (_status == TallyBackendStatus.ready ||
              _status == TallyBackendStatus.busy) {
            return;
          }
          continue;
        }

        // An older generation's load is still unwinding (e.g. cancelled slow
        // load A before new request B arrived). Wait for A's cleanup without
        // inheriting A's cancellation/failure, then retry cleanly under B's
        // generation.
        try {
          await inFlight;
        } catch (_) {
          // Ignore older generation's error; loop re-checks current state.
        }
        if (_isStale(ledgerGen, opGen)) {
          throw const TallyNativeException(
            TallyErrorCode.cancelled,
            'Load cancelled while awaiting previous generation cleanup',
          );
        }
        continue;
      }

      final future = _doLoad(ledgerGen, opGen);
      _loadInFlight = future;
      _loadInFlightLedgerGen = ledgerGen;
      _loadInFlightOpGen = opGen;
      try {
        await future;
      } finally {
        if (identical(_loadInFlight, future)) {
          _loadInFlight = null;
          _loadInFlightLedgerGen = null;
          _loadInFlightOpGen = null;
        }
      }
      if (_isStale(ledgerGen, opGen)) {
        throw const TallyNativeException(
          TallyErrorCode.cancelled,
          'Load cancelled after completion',
        );
      }
      return;
    }
  }

  Future<void> _doLoad(int ledgerGen, int opGen) async {
    _status = TallyBackendStatus.loading;
    _lastError = null;
    var engineLoaded = false;
    var delivered = false;
    try {
      final config = configProvider();

      // Pre-Metal lightweight memory check: treat both real 0 headroom and
      // unreadable probes as insufficient memory when threshold > 0.
      if (config.minAvailableMemoryBytes > 0) {
        final mem = await _executor.queryAvailableMemory();
        if (_isStale(ledgerGen, opGen)) {
          if (!_disposed && !isCircuitBroken) {
            _status = TallyBackendStatus.unloaded;
          }
          throw const TallyNativeException(
            TallyErrorCode.cancelled,
            'Load cancelled during memory check',
          );
        }
        if (!mem.known || mem.bytes < config.minAvailableMemoryBytes) {
          _status = TallyBackendStatus.unloaded;
          final err = TallyNativeException(
            TallyErrorCode.insufficientMemory,
            mem.known
                ? 'Insufficient available memory: available=${mem.bytes} '
                      'bytes, required=${config.minAvailableMemoryBytes} bytes'
                : 'Unable to determine available memory '
                      '(required=${config.minAvailableMemoryBytes} bytes)',
          );
          _lastError = err;
          throw err;
        }
      }

      await _executor.load(config);
      engineLoaded = true;
      if (_isStale(ledgerGen, opGen)) {
        await _safeExecutorUnload();
        engineLoaded = false;
        if (!_disposed && !isCircuitBroken) {
          _status = TallyBackendStatus.unloaded;
        }
        throw const TallyNativeException(
          TallyErrorCode.cancelled,
          'Load cancelled before completion',
        );
      }

      final info = await _executor.runtimeInfo();
      if (_isStale(ledgerGen, opGen)) {
        await _safeExecutorUnload();
        engineLoaded = false;
        if (!_disposed && !isCircuitBroken) {
          _status = TallyBackendStatus.unloaded;
        }
        throw const TallyNativeException(
          TallyErrorCode.cancelled,
          'Load cancelled after runtime info probe',
        );
      }

      _runtimeInfo = info;
      _capabilities = TallyBackendCapabilities(
        backendName: info.backendName,
        supportsKvPrefixCache: true,
        supportsGbnfGrammar: true,
        maxContextTokens: config.nCtx,
      );
      delivered = true;
      _status = _busyOps > 0
          ? TallyBackendStatus.busy
          : TallyBackendStatus.ready;
      if (_status == TallyBackendStatus.ready) {
        onActivity?.call();
      }
    } on TallyNativeException catch (e) {
      // Roll back any already-created native engine handle + Metal buffers
      // whenever post-load setup (such as runtimeInfo) fails before delivery
      // while preserving the original error.
      if (engineLoaded && !delivered) {
        await _safeExecutorUnload();
        engineLoaded = false;
      }
      // Never allow a superseded/cancelled generation's error to trip the
      // circuit breaker for a newer generation.
      if (_isStale(ledgerGen, opGen)) {
        if (!_disposed &&
            !isCircuitBroken &&
            _status == TallyBackendStatus.loading) {
          _status = TallyBackendStatus.unloaded;
        }
        if (e.code == TallyErrorCode.cancelled) rethrow;
        throw const TallyNativeException(
          TallyErrorCode.cancelled,
          'Superseded load cancelled',
        );
      }
      _lastError = e;
      if (e.code == TallyErrorCode.cancelled) {
        if (!_disposed && !isCircuitBroken) {
          _status = TallyBackendStatus.unloaded;
        }
      } else if (_shouldTripCircuitBreaker(e.code)) {
        await _tripCircuitBreaker(e.message, e);
      } else {
        _status = TallyBackendStatus.unloaded;
      }
      rethrow;
    } catch (e) {
      if (engineLoaded && !delivered) {
        await _safeExecutorUnload();
        engineLoaded = false;
      }
      if (_isStale(ledgerGen, opGen)) {
        if (!_disposed &&
            !isCircuitBroken &&
            _status == TallyBackendStatus.loading) {
          _status = TallyBackendStatus.unloaded;
        }
        throw const TallyNativeException(
          TallyErrorCode.cancelled,
          'Superseded load cancelled',
        );
      }
      _lastError = e;
      await _tripCircuitBreaker(e.toString(), e);
      rethrow;
    }
  }

  bool _shouldTripCircuitBreaker(TallyErrorCode code) => switch (code) {
    TallyErrorCode.unsupportedPlatform ||
    TallyErrorCode.contextInit ||
    TallyErrorCode.internal => true,
    _ => false,
  };

  Future<void> _tripCircuitBreaker(String reason, Object error) async {
    _circuitBreakerReason = reason;
    _lastError = error;
    _status = TallyBackendStatus.error;
    await _circuitBreakerStore.writeReason(reason);
  }

  void _enterBusy() {
    _busyOps++;
    if (!_disposed &&
        !isCircuitBroken &&
        _unloadInFlight == null &&
        _status != TallyBackendStatus.unloaded) {
      _status = TallyBackendStatus.busy;
    }
  }

  void _leaveBusy() {
    if (_busyOps > 0) {
      _busyOps--;
    }
    if (!_disposed &&
        !isCircuitBroken &&
        _unloadInFlight == null &&
        _status == TallyBackendStatus.busy &&
        _busyOps == 0) {
      _status = TallyBackendStatus.ready;
      // Always re-arm the 90s idle timer when returning to idle, even after
      // failed warmUp or cancelled infer.
      onActivity?.call();
    }
  }

  @override
  Future<TallyWarmUpResult> warmUp(
    String systemPrefix, {
    String? prefixHash,
  }) async {
    _ensureNotDisposed();
    final hash = prefixHash ?? tallySha256Hex(systemPrefix);
    if (_isEntrySuspended) {
      return TallyWarmUpResult(systemPrefixHash: hash, cancelled: true);
    }
    final ledgerGen = _ledgerGeneration;
    final opGen = _operationGeneration;

    await _awaitPendingUnload();
    if (_isStale(ledgerGen, opGen)) {
      return TallyWarmUpResult(systemPrefixHash: hash, cancelled: true);
    }

    try {
      await _ensureLoadedFor(ledgerGen, opGen);
    } on TallyNativeException catch (e) {
      if (e.code == TallyErrorCode.cancelled) {
        return TallyWarmUpResult(systemPrefixHash: hash, cancelled: true);
      }
      rethrow;
    }

    if (_isStale(ledgerGen, opGen) ||
        _status == TallyBackendStatus.unloaded ||
        _unloadInFlight != null) {
      return TallyWarmUpResult(systemPrefixHash: hash, cancelled: true);
    }

    _enterBusy();
    try {
      final stats = await _executor.setPrefix(systemPrefix, hash);
      final stale =
          _isStale(ledgerGen, opGen) ||
          _status == TallyBackendStatus.unloaded ||
          _unloadInFlight != null;
      return TallyWarmUpResult(
        systemPrefixHash: hash,
        promptTokens: stats.promptTokens,
        latencyMs: stats.prefillMs,
        cacheHit: !stale && !stats.cancelled && stats.cacheHit,
        cancelled: stale || stats.cancelled,
      );
    } on TallyNativeException catch (e) {
      if (e.code == TallyErrorCode.cancelled) {
        return TallyWarmUpResult(systemPrefixHash: hash, cancelled: true);
      }
      rethrow;
    } finally {
      _leaveBusy();
    }
  }

  @override
  Future<TallyInferenceResponse> infer(
    TallyInferenceRequest request, {
    void Function(String token)? onToken,
  }) async {
    _ensureNotDisposed();
    if (_isEntrySuspended) {
      return const TallyInferenceResponse(rawOutput: '', cancelled: true);
    }
    final ledgerGen = _ledgerGeneration;
    final opGen = _operationGeneration;

    await _awaitPendingUnload();
    if (_isStale(ledgerGen, opGen)) {
      return const TallyInferenceResponse(rawOutput: '', cancelled: true);
    }

    try {
      await _ensureLoadedFor(ledgerGen, opGen);
    } on TallyNativeException catch (e) {
      if (e.code == TallyErrorCode.cancelled) {
        return const TallyInferenceResponse(rawOutput: '', cancelled: true);
      }
      rethrow;
    }

    if (_isStale(ledgerGen, opGen) ||
        _status == TallyBackendStatus.unloaded ||
        _unloadInFlight != null) {
      return const TallyInferenceResponse(rawOutput: '', cancelled: true);
    }

    // Cancel any older in-flight inference so sequence IDs never interleave,
    // then re-check generation before enqueueing the new request.
    if (_activeInferSeq != null) {
      await _executor.cancel();
      if (_isStale(ledgerGen, opGen) ||
          _status == TallyBackendStatus.unloaded ||
          _unloadInFlight != null) {
        return const TallyInferenceResponse(rawOutput: '', cancelled: true);
      }
    }

    final seq = ++_inferSeq;
    _activeInferSeq = seq;
    _enterBusy();

    try {
      // Single atomic worker command: reconciles prefix hash + generates.
      final result = await _executor.infer(
        systemPrefix: request.prompt.systemPrefix,
        prefixHash: request.prompt.systemPrefixHash,
        userSuffix: request.prompt.userSuffix,
        gbnfGrammar: request.gbnfGrammar,
        maxTokens: request.maxTokens,
        onToken: (String chunk) {
          if (!_isStale(ledgerGen, opGen) && _activeInferSeq == seq) {
            onToken?.call(chunk);
          }
        },
      );

      final stale =
          _isStale(ledgerGen, opGen) ||
          _activeInferSeq != seq ||
          _status == TallyBackendStatus.unloaded ||
          _unloadInFlight != null;

      if (stale || result.cancelled) {
        return TallyInferenceResponse(
          rawOutput: '',
          promptTokens: result.promptTokens,
          completionTokens: 0,
          ttftMs: result.ttftMs,
          latencyMs: result.totalLatencyMs,
          prefixCacheHit: result.cachedPrefixTokens > 0,
          cancelled: true,
        );
      }

      if (result.stopReason == TallyStopReason.contextFull) {
        throw const TallyNativeException(
          TallyErrorCode.contextOverflow,
          'Generation exhausted context window before reaching end-of-output',
        );
      }

      _lastTelemetry = result;

      return TallyInferenceResponse(
        rawOutput: result.text,
        promptTokens: result.promptTokens,
        completionTokens: result.generatedTokens,
        ttftMs: result.ttftMs,
        latencyMs: result.totalLatencyMs,
        prefixCacheHit: result.cachedPrefixTokens > 0,
        cancelled: false,
      );
    } on TallyNativeException catch (e) {
      if (e.code == TallyErrorCode.cancelled) {
        return const TallyInferenceResponse(rawOutput: '', cancelled: true);
      }
      rethrow;
    } finally {
      if (_activeInferSeq == seq) {
        _activeInferSeq = null;
      }
      _leaveBusy();
    }
  }

  @override
  Future<void> cancel() async {
    if (_disposed) return;
    _operationGeneration++;
    _activeInferSeq = null;
    await _executor.cancel();
  }

  @override
  Future<void> clearKvCache() async {
    if (_disposed) return;
    _ledgerGeneration++;
    _operationGeneration++;
    _activeInferSeq = null;
    _lastTelemetry = null;
    await _executor.clearKv();
  }

  @override
  Future<void> unload() async {
    if (_disposed) return;
    _ledgerGeneration++;
    _operationGeneration++;
    _activeInferSeq = null;
    _lastTelemetry = null;
    if (!isCircuitBroken) {
      // Immediately reflect unloaded state so concurrent callers never observe
      // `ready` while teardown is queued on the worker.
      _status = TallyBackendStatus.unloaded;
    }
    final existing = _unloadInFlight;
    if (existing != null) {
      await existing;
      return;
    }
    final future = _doUnload();
    _unloadInFlight = future;
    try {
      await future;
    } finally {
      if (identical(_unloadInFlight, future)) {
        _unloadInFlight = null;
      }
    }
  }

  Future<void> _doUnload() async {
    try {
      await _executor.unload();
    } finally {
      if (!_disposed && !isCircuitBroken) {
        _status = TallyBackendStatus.unloaded;
      }
    }
  }

  /// Releases model weights and terminates the Worker Isolate (when owned).
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _ledgerGeneration++;
    _operationGeneration++;
    _activeInferSeq = null;
    _lastTelemetry = null;
    if (identical(_executor.onWorkerExited, _workerExitCallback)) {
      _executor.onWorkerExited = null;
    }
    try {
      await _executor.unload();
    } catch (_) {
      // Ignore cleanup errors during disposal.
    }
    if (_ownsExecutor) {
      await _executor.dispose();
    }
    if (!isCircuitBroken) {
      _status = TallyBackendStatus.unloaded;
    }
  }

  void _ensureNotDisposed() {
    if (_disposed) {
      throw StateError('NativeTallyBackend has been disposed.');
    }
  }
}
