import 'dart:async';

import 'package:flutter/foundation.dart';

import 'tally_models.dart';
import 'tally_prompt.dart';

/// Lifecycle state of an on-device Tally inference backend.
enum TallyBackendStatus {
  /// Model weights are not loaded in memory (or released after backgrounding).
  unloaded,

  /// Model weights or KV prefix are currently loading.
  loading,

  /// Loaded and ready to accept [TallyInferenceBackend.infer] requests.
  ready,

  /// Actively running a generation request.
  busy,

  /// Initialization or native execution failed; UI degrades to manual entry.
  error,
}

/// Static capability descriptor reported by a [TallyInferenceBackend].
@immutable
class TallyBackendCapabilities {
  const TallyBackendCapabilities({
    required this.backendName,
    this.supportsKvPrefixCache = true,
    this.supportsGbnfGrammar = true,
    this.maxContextTokens = 2048,
  });

  final String backendName;
  final bool supportsKvPrefixCache;
  final bool supportsGbnfGrammar;
  final int maxContextTokens;
}

/// Telemetry returned by [TallyInferenceBackend.warmUp] when pre-filling and
/// pinning the ledger's static system prompt in the KV cache.
@immutable
class TallyWarmUpResult {
  const TallyWarmUpResult({
    required this.systemPrefixHash,
    this.promptTokens = 0,
    this.latencyMs = 0.0,
    this.cacheHit = false,
    this.cancelled = false,
  });

  final String systemPrefixHash;
  final int promptTokens;
  final double latencyMs;
  final bool cacheHit;
  final bool cancelled;
}

/// Parameters passed to a single [TallyInferenceBackend.infer] call.
@immutable
class TallyInferenceRequest {
  const TallyInferenceRequest({
    required this.prompt,
    this.gbnfGrammar,
    this.maxTokens = 512,
    this.temperature = 0.0,
    this.channel = TallyChannel.freeform,
  });

  /// ChatML prompt with separated [TallyChatMlPrompt.systemPrefix] and
  /// [TallyChatMlPrompt.userSuffix] so native runtimes can reuse pinned KV
  /// prefixes on Apple Metal / Android CPU.
  final TallyChatMlPrompt prompt;

  /// Dynamically compiled GBNF grammar constraining `posting.account`.
  final String? gbnfGrammar;

  /// Generation token ceiling.
  final int maxTokens;

  /// Sampling temperature (`0.0` = greedy deterministic decoding).
  final double temperature;

  /// Channel metadata for telemetry and diagnostics.
  final TallyChannel channel;
}

/// Raw completion output and latency/token telemetry from a backend.
@immutable
class TallyInferenceResponse {
  const TallyInferenceResponse({
    required this.rawOutput,
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.ttftMs = 0.0,
    this.latencyMs = 0.0,
    this.prefixCacheHit = false,
    this.cancelled = false,
  });

  final String rawOutput;
  final int promptTokens;
  final int completionTokens;
  final double ttftMs;
  final double latencyMs;
  final bool prefixCacheHit;
  final bool cancelled;
}

/// Abstract inference runtime contract implemented by the native C-ABI FFI
/// plugin (iOS Metal / Android arm64) and by [FakeTallyBackend] in tests.
///
/// Explicitly separates [warmUp] (pinning the ledger's stable system prompt
/// into KV cache), [infer] (evaluating only the per-transaction user suffix),
/// [cancel], [clearKvCache] (on ledger/profile switch), and [unload] (on app
/// backgrounding or memory pressure).
abstract interface class TallyInferenceBackend {
  TallyBackendStatus get status;

  TallyBackendCapabilities get capabilities;

  /// Monotonically incremented whenever the active ledger/KV session resets
  /// (e.g. [clearKvCache], [unload], or unexpected worker exit) so multi-step
  /// callers like [runTallyContractPipeline] can keep `warmUp` and `infer`
  /// bound to the same ledger session.
  int get sessionGeneration;

  /// Monotonically incremented on [cancel], [clearKvCache], [unload], and
  /// background suspension so multi-step pipelines also abort before `infer`
  /// when a plain `cancel()` fires between `warmUp` and `infer`.
  int get operationGeneration;

  /// Pre-fills and pins [systemPrefix] into the runtime KV cache so subsequent
  /// transactions in the same ledger skip system-prompt prefill.
  Future<TallyWarmUpResult> warmUp(String systemPrefix, {String? prefixHash});

  /// Runs constrained completion for [request], optionally streaming partial
  /// tokens to [onToken].
  Future<TallyInferenceResponse> infer(
    TallyInferenceRequest request, {
    void Function(String token)? onToken,
  });

  /// Requests cooperative cancellation of the in-flight [infer] call.
  Future<void> cancel();

  /// Evicts any pinned KV prefix (e.g. when switching ledger profiles or when
  /// the active Chart of Accounts changes).
  Future<void> clearKvCache();

  /// Releases model weights and GPU/CPU buffers (e.g. after backgrounding or
  /// memory-pressure notifications).
  Future<void> unload();
}

/// Handler signature for dynamic responses in [FakeTallyBackend].
typedef FakeTallyHandler = FutureOr<String> Function(
  TallyInferenceRequest request,
);

/// Optional suspension gate implemented by backends to block new `load`,
/// `warmUp`, or `infer` entry points while the model file is being deleted or
/// replaced on disk.
abstract interface class TallyDeletionGate {
  bool get isDeletionSuspended;

  /// Reference-counted suspension toggle: `true` closes load/warmUp/infer
  /// entry points until the matching `false` executes in a `finally` block.
  void setDeletionSuspended(bool suspended);
}

/// Deterministic in-memory [TallyInferenceBackend] for unit and widget tests.
class FakeTallyBackend implements TallyInferenceBackend, TallyDeletionGate {
  FakeTallyBackend({
    List<String> queuedResponses = const [],
    this.handler,
    this.tokenChunkSize = 0,
    this.perTokenDelay = Duration.zero,
    this.capabilities = const TallyBackendCapabilities(
      backendName: 'fake',
      supportsKvPrefixCache: true,
      supportsGbnfGrammar: true,
      maxContextTokens: 2048,
    ),
  }) : _queuedResponses = List<String>.from(queuedResponses);

  final List<String> _queuedResponses;
  final FakeTallyHandler? handler;

  /// When `> 0`, splits output into chunks of this size and emits each chunk
  /// via `onToken` to exercise streaming and cancellation paths.
  final int tokenChunkSize;
  final Duration perTokenDelay;

  @override
  final TallyBackendCapabilities capabilities;

  TallyBackendStatus _status = TallyBackendStatus.unloaded;
  String? _warmedPrefix;
  String? _warmedPrefixHash;
  int _sessionGeneration = 0;
  int _operationGeneration = 0;
  int _deletionSuspensionCount = 0;
  final Set<_FakeRequestToken> _inFlight = <_FakeRequestToken>{};

  @override
  bool get isDeletionSuspended => _deletionSuspensionCount > 0;

  @override
  void setDeletionSuspended(bool suspended) {
    if (suspended) {
      _deletionSuspensionCount++;
      _operationGeneration++;
      for (final token in _inFlight) {
        token.cancelled = true;
      }
    } else if (_deletionSuspensionCount > 0) {
      _deletionSuspensionCount--;
    }
  }

  /// Recorded diagnostics for test assertions.
  final List<TallyInferenceRequest> recordedRequests = [];
  int warmUpCount = 0;
  int clearKvCacheCount = 0;
  int unloadCount = 0;

  String? get lastWarmedPrefix => _warmedPrefix;
  String? get lastWarmedPrefixHash => _warmedPrefixHash;

  void enqueueResponse(String rawJson) => _queuedResponses.add(rawJson);

  @override
  TallyBackendStatus get status => _status;

  @override
  int get sessionGeneration => _sessionGeneration;

  @override
  int get operationGeneration => _operationGeneration;

  @override
  Future<TallyWarmUpResult> warmUp(
    String systemPrefix, {
    String? prefixHash,
  }) async {
    final hash = prefixHash ?? tallySha256Hex(systemPrefix);
    if (isDeletionSuspended) {
      return TallyWarmUpResult(systemPrefixHash: hash, cancelled: true);
    }
    warmUpCount++;
    final hit =
        _warmedPrefixHash == hash && _status == TallyBackendStatus.ready;
    _status = TallyBackendStatus.loading;
    _warmedPrefix = systemPrefix;
    _warmedPrefixHash = hash;
    _status = TallyBackendStatus.ready;
    return TallyWarmUpResult(
      systemPrefixHash: hash,
      promptTokens: systemPrefix.length ~/ 4,
      latencyMs: hit ? 0.1 : 12.0,
      cacheHit: hit,
    );
  }

  @override
  Future<TallyInferenceResponse> infer(
    TallyInferenceRequest request, {
    void Function(String token)? onToken,
  }) async {
    if (isDeletionSuspended) {
      return const TallyInferenceResponse(rawOutput: '', cancelled: true);
    }
    recordedRequests.add(request);
    final generation = _sessionGeneration;
    final token = _FakeRequestToken();
    _inFlight.add(token);
    final cacheHit =
        _warmedPrefixHash == request.prompt.systemPrefixHash &&
        _status == TallyBackendStatus.ready;
    _status = TallyBackendStatus.busy;

    bool isStaleOrCancelled() =>
        token.cancelled || _sessionGeneration != generation;

    TallyInferenceResponse cancelledResponse([String partial = '']) =>
        TallyInferenceResponse(
          rawOutput: partial,
          promptTokens: request.prompt.fullPrompt.length ~/ 4,
          completionTokens: partial.length ~/ 4,
          prefixCacheHit: cacheHit,
          cancelled: true,
        );

    try {
      final String output;
      if (_queuedResponses.isNotEmpty) {
        output = _queuedResponses.removeAt(0);
      } else if (handler != null) {
        output = await handler!(request);
      } else {
        throw StateError(
          'FakeTallyBackend has no queued response or handler for request.',
        );
      }

      if (isStaleOrCancelled()) return cancelledResponse();

      if (tokenChunkSize > 0) {
        final buf = StringBuffer();
        for (var i = 0; i < output.length; i += tokenChunkSize) {
          if (isStaleOrCancelled()) {
            return cancelledResponse(buf.toString());
          }
          final end = (i + tokenChunkSize < output.length)
              ? i + tokenChunkSize
              : output.length;
          final chunk = output.substring(i, end);
          buf.write(chunk);
          onToken?.call(chunk);
          if (perTokenDelay > Duration.zero) {
            await Future<void>.delayed(perTokenDelay);
          }
        }
      } else if (!isStaleOrCancelled() &&
          onToken != null &&
          output.isNotEmpty) {
        onToken(output);
      }

      if (isStaleOrCancelled()) return cancelledResponse();

      return TallyInferenceResponse(
        rawOutput: output,
        promptTokens: request.prompt.fullPrompt.length ~/ 4,
        completionTokens: output.length ~/ 4,
        ttftMs: cacheHit ? 15.0 : 80.0,
        latencyMs: cacheHit ? 120.0 : 240.0,
        prefixCacheHit: cacheHit,
        cancelled: false,
      );
    } finally {
      _inFlight.remove(token);
      if (_sessionGeneration == generation &&
          _status != TallyBackendStatus.unloaded &&
          _inFlight.isEmpty) {
        _status = TallyBackendStatus.ready;
      }
    }
  }

  @override
  Future<void> cancel() async {
    _operationGeneration++;
    for (final token in _inFlight) {
      token.cancelled = true;
    }
  }

  @override
  Future<void> clearKvCache() async {
    clearKvCacheCount++;
    _sessionGeneration++;
    _operationGeneration++;
    _warmedPrefix = null;
    _warmedPrefixHash = null;
  }

  @override
  Future<void> unload() async {
    unloadCount++;
    _sessionGeneration++;
    _operationGeneration++;
    for (final token in _inFlight) {
      token.cancelled = true;
    }
    _inFlight.clear();
    _warmedPrefix = null;
    _warmedPrefixHash = null;
    _status = TallyBackendStatus.unloaded;
  }
}

class _FakeRequestToken {
  bool cancelled = false;
}
