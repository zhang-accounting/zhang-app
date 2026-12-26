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
class NativeTallyBackend implements TallyInferenceBackend {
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
  }

  final TallyEngineConfig Function() configProvider;
  final TallyRuntimeExecutor _executor;
  final bool _ownsExecutor;
  final TallyCircuitBreakerStore _circuitBreakerStore;

  /// Optional hook invoked after successful [warmUp] or [infer] activity so
  /// [TallyLifecycleController] can reset its idle-unload timer.
  VoidCallback? onActivity;

  TallyBackendStatus _status = TallyBackendStatus.unloaded;
  TallyBackendCapabilities _capabilities = const TallyBackendCapabilities(
    backendName: 'native',
    supportsKvPrefixCache: true,
    supportsGbnfGrammar: true,
    maxContextTokens: 2048,
  );
  TallyRuntimeInfo? _runtimeInfo;
  TallyGenerationResult? _lastTelemetry;
  String? _pinnedPrefixHash;
  String? _circuitBreakerReason;
  Object? _lastError;

  Future<void>? _loadInFlight;
  int _sessionGeneration = 0;
  int _inferSeq = 0;
  int? _activeInferSeq;
  bool _disposed = false;

  @override
  TallyBackendStatus get status => _status;

  @override
  TallyBackendCapabilities get capabilities => _capabilities;

  TallyRuntimeInfo? get runtimeInfo => _runtimeInfo;

  TallyGenerationResult? get lastTelemetry => _lastTelemetry;

  String? get pinnedPrefixHash => _pinnedPrefixHash;

  bool get isCircuitBroken => _circuitBreakerReason != null;

  String? get circuitBreakerReason => _circuitBreakerReason;

  Object? get lastError => _lastError;

  /// Queries platform runtime info (Metal/CPU backend, ABI, available memory)
  /// on the Worker Isolate without loading model weights.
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

  /// Queries currently available memory on the Worker Isolate.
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

  /// Loads model weights on the background Worker Isolate if not already ready.
  Future<void> ensureLoaded() async {
    _ensureNotDisposed();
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
    if (_loadInFlight != null) {
      return _loadInFlight!;
    }

    final generation = _sessionGeneration;
    final future = _doLoad(generation);
    _loadInFlight = future;
    try {
      await future;
    } finally {
      if (identical(_loadInFlight, future)) {
        _loadInFlight = null;
      }
    }
  }

  Future<void> _doLoad(int generation) async {
    _status = TallyBackendStatus.loading;
    _lastError = null;
    try {
      final info = await _executor.runtimeInfo();
      if (_disposed || _sessionGeneration != generation) {
        return;
      }
      _runtimeInfo = info;
      final config = configProvider();
      _capabilities = TallyBackendCapabilities(
        backendName: info.backendName,
        supportsKvPrefixCache: true,
        supportsGbnfGrammar: true,
        maxContextTokens: config.nCtx,
      );

      await _executor.load(config);
      if (_disposed || _sessionGeneration != generation) {
        await _executor.unload();
        return;
      }
      _pinnedPrefixHash = null;
      _status = TallyBackendStatus.ready;
    } on TallyNativeException catch (e) {
      _lastError = e;
      if (_shouldTripCircuitBreaker(e.code)) {
        await _tripCircuitBreaker(e.message, e);
      } else {
        // Transient errors such as low memory leave the backend unloaded so
        // manual entry works now and inference can retry once RAM recovers.
        _status = TallyBackendStatus.unloaded;
      }
      rethrow;
    } catch (e) {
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

  @override
  Future<TallyWarmUpResult> warmUp(
    String systemPrefix, {
    String? prefixHash,
  }) async {
    _ensureNotDisposed();
    final hash = prefixHash ?? tallySha256Hex(systemPrefix);
    await ensureLoaded();

    if (_status != TallyBackendStatus.ready &&
        _status != TallyBackendStatus.busy) {
      throw const TallyNativeException(
        TallyErrorCode.cancelled,
        'Engine unloaded before warmUp could run',
      );
    }

    // Fast path: idempotent skip when the identical ledger prefix is already
    // pinned in KV cache.
    if (_pinnedPrefixHash == hash && _status == TallyBackendStatus.ready) {
      onActivity?.call();
      return TallyWarmUpResult(
        systemPrefixHash: hash,
        promptTokens: 0,
        latencyMs: 0.0,
        cacheHit: true,
      );
    }

    final generation = _sessionGeneration;
    final stats = await _executor.setPrefix(systemPrefix, hash);
    if (_disposed || _sessionGeneration != generation) {
      return TallyWarmUpResult(
        systemPrefixHash: hash,
        promptTokens: stats.promptTokens,
        latencyMs: stats.prefillMs,
        cacheHit: false,
      );
    }
    _pinnedPrefixHash = hash;
    onActivity?.call();
    return TallyWarmUpResult(
      systemPrefixHash: hash,
      promptTokens: stats.promptTokens,
      latencyMs: stats.prefillMs,
      cacheHit: stats.cacheHit,
    );
  }

  @override
  Future<TallyInferenceResponse> infer(
    TallyInferenceRequest request, {
    void Function(String token)? onToken,
  }) async {
    _ensureNotDisposed();
    await ensureLoaded();

    final generation = _sessionGeneration;
    if (_status != TallyBackendStatus.ready &&
        _status != TallyBackendStatus.busy) {
      return const TallyInferenceResponse(rawOutput: '', cancelled: true);
    }

    // Cancel any older in-flight inference so sequence IDs never interleave.
    if (_activeInferSeq != null) {
      await _executor.cancel();
    }

    final seq = ++_inferSeq;
    _activeInferSeq = seq;
    _status = TallyBackendStatus.busy;

    try {
      // Ensure the request's system prefix is pinned before evaluating the
      // user suffix (idempotent zero-cost check on hash hit).
      if (request.prompt.systemPrefix.isNotEmpty &&
          _pinnedPrefixHash != request.prompt.systemPrefixHash) {
        final stats = await _executor.setPrefix(
          request.prompt.systemPrefix,
          request.prompt.systemPrefixHash,
        );
        if (_disposed ||
            _sessionGeneration != generation ||
            _activeInferSeq != seq) {
          return TallyInferenceResponse(
            rawOutput: '',
            promptTokens: stats.promptTokens,
            cancelled: true,
          );
        }
        _pinnedPrefixHash = request.prompt.systemPrefixHash;
      }

      final result = await _executor.generate(
        userSuffix: request.prompt.userSuffix,
        gbnfGrammar: request.gbnfGrammar,
        maxTokens: request.maxTokens,
        onToken: (String chunk) {
          if (!_disposed &&
              _sessionGeneration == generation &&
              _activeInferSeq == seq) {
            onToken?.call(chunk);
          }
        },
      );

      final stale =
          _disposed ||
          _sessionGeneration != generation ||
          _activeInferSeq != seq;
      _lastTelemetry = result;

      if (!stale) {
        onActivity?.call();
      }

      return TallyInferenceResponse(
        rawOutput: stale ? '' : result.text,
        promptTokens: result.promptTokens,
        completionTokens: result.generatedTokens,
        ttftMs: result.ttftMs,
        latencyMs: result.totalLatencyMs,
        prefixCacheHit: result.cachedPrefixTokens > 0,
        cancelled: stale || result.cancelled,
      );
    } finally {
      if (_activeInferSeq == seq) {
        _activeInferSeq = null;
      }
      if (!_disposed &&
          _sessionGeneration == generation &&
          _status == TallyBackendStatus.busy &&
          _activeInferSeq == null) {
        _status = TallyBackendStatus.ready;
      }
    }
  }

  @override
  Future<void> cancel() async {
    if (_disposed) return;
    _activeInferSeq = null;
    await _executor.cancel();
  }

  @override
  Future<void> clearKvCache() async {
    if (_disposed) return;
    _sessionGeneration++;
    _activeInferSeq = null;
    _pinnedPrefixHash = null;
    await _executor.clearKv();
    if (!_disposed && _status == TallyBackendStatus.busy) {
      _status = TallyBackendStatus.ready;
    }
  }

  @override
  Future<void> unload() async {
    if (_disposed) return;
    _sessionGeneration++;
    _activeInferSeq = null;
    _pinnedPrefixHash = null;
    await _executor.unload();
    if (!_disposed && !isCircuitBroken) {
      _status = TallyBackendStatus.unloaded;
    }
  }

  /// Releases model weights and terminates the Worker Isolate (when owned).
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _sessionGeneration++;
    _activeInferSeq = null;
    _pinnedPrefixHash = null;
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
