import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:decimal/decimal.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tally_llm/tally_llm.dart';
import 'package:zhang_app/data/models/account.dart';
import 'package:zhang_app/data/models/amount.dart';
import 'package:zhang_app/features/tally/tally.dart';
import 'package:zhang_app/features/transaction_new/create_intent.dart';

/// Explicit test-only cancel flag writer for pure-Dart fake worker isolates
/// that do not load a real native `.so` / `.framework`.
void _testFakeCancelFlagWriter(Pointer<Int32> flag, int value) {
  flag.value = value;
}

/// Explicit test-only no-op epoch reclaimer for pure-Dart fake worker isolates
/// that do not open a real native `.so` / `.framework`.
int _testNoOpEpochReclaimer(int ownerEpoch) => 0;

int _testOwnerEpochSeq = 0;

/// Explicit test-only owner epoch allocator for pure-Dart fake worker isolates.
int _testOwnerEpochAllocator() => ++_testOwnerEpochSeq;

/// Top-level fake native API factory that runs inside a real background
/// `Isolate` to exercise `IsolateTallyWorkerClient`, cancel-flag ownership,
/// atomic prefix+generate reconciliation, streaming token ports, and lifecycle
/// isolation.
TallyNativeApi _createIsolateFakeApi(String? mode) =>
    _IsolateFakeNativeApi(mode: mode ?? 'normal');

class _IsolateFakeNativeApi implements TallyNativeApi {
  _IsolateFakeNativeApi({required this.mode});

  final String mode;
  int _nextHandle = 1;
  final Map<int, _FakeEngineState> _engines = {};

  @override
  int abiVersion() => kTallyExpectedAbiVersion;

  @override
  int lastErrorCode() => TallyErrorCode.ok.code;

  @override
  void setCancelFlag(int address, int value) {
    if (address == 0) return;
    Pointer<Int32>.fromAddress(address).value = value;
  }

  @override
  int getCancelFlag(int address) {
    if (address == 0) return 0;
    return Pointer<Int32>.fromAddress(address).value;
  }

  @override
  TallyMemoryQueryResult queryAvailableMemory() => switch (mode) {
    'mem_zero' => const TallyMemoryQueryResult(known: true, bytes: 0),
    'mem_449' => const TallyMemoryQueryResult(
      known: true,
      bytes: 449 * 1024 * 1024,
    ),
    'mem_450' => const TallyMemoryQueryResult(
      known: true,
      bytes: 450 * 1024 * 1024,
    ),
    'mem_unknown' => const TallyMemoryQueryResult(known: false, bytes: 0),
    _ => const TallyMemoryQueryResult(
      known: true,
      bytes: 2 * 1024 * 1024 * 1024,
    ),
  };

  @override
  int availableMemoryBytes() {
    final q = queryAvailableMemory();
    return q.known ? q.bytes : 0;
  }

  @override
  TallyRuntimeInfo runtimeInfo() {
    if (mode == 'unsupported') {
      throw const TallyNativeException(
        TallyErrorCode.unsupportedPlatform,
        'libtally_llm.so unavailable on armeabi-v7a',
      );
    }
    final mem = queryAvailableMemory();
    return TallyRuntimeInfo(
      abiVersion: kTallyExpectedAbiVersion,
      backendName: 'metal',
      archAbi: 'arm64-v8a',
      metalSupported: true,
      flashAttnSupported: true,
      kvQ8Supported: true,
      isSimulator: false,
      availableMemoryKnown: mem.known,
      availableMemoryBytes: mem.bytes,
      recommendedThreads: 2,
      recommendedThreadsBatch: 4,
      recommendedGpuLayers: 99,
      llamaCppTag: 'b13718',
    );
  }

  @override
  TallyEngineConfig defaultConfig() => const TallyEngineConfig(modelPath: '');

  int _nextEpoch = 1;

  @override
  int allocOwnerEpoch() => _nextEpoch++;

  @override
  int createEngine(TallyEngineConfig config, {int ownerEpoch = 0}) {
    if (mode == 'unsupported') {
      throw const TallyNativeException(
        TallyErrorCode.unsupportedPlatform,
        'Unsupported ABI',
      );
    }
    if (mode == 'slow_load') {
      final sw = Stopwatch()..start();
      while (sw.elapsedMilliseconds < 120) {}
    }
    if (config.minAvailableMemoryBytes > 0) {
      final mem = queryAvailableMemory();
      if (!mem.known || mem.bytes < config.minAvailableMemoryBytes) {
        throw const TallyNativeException(
          TallyErrorCode.insufficientMemory,
          'Insufficient available memory',
        );
      }
    }
    final handle = _nextHandle++;
    _engines[handle] = _FakeEngineState()..ownerEpoch = ownerEpoch;
    return handle;
  }

  @override
  TallyPrefixStats setPrefix(
    int handle,
    String systemPrefix,
    String prefixHash, {
    int cancelFlagAddress = 0,
  }) {
    final engine = _engines[handle]!;
    if (prefixHash.isNotEmpty &&
        engine.prefixHash == prefixHash &&
        engine.nKeep > 0) {
      return TallyPrefixStats(
        promptTokens: engine.nKeep,
        cacheHit: true,
        prefillMs: 0.0,
      );
    }

    if (mode == 'slow_warmup') {
      final sw = Stopwatch()..start();
      while (sw.elapsedMilliseconds < 120) {
        if (getCancelFlag(cancelFlagAddress) != 0) {
          engine.prefixHash = null;
          engine.pinnedPrefix = '';
          engine.nKeep = 0;
          return const TallyPrefixStats(
            promptTokens: 0,
            cacheHit: false,
            prefillMs: 0.0,
            cancelled: true,
          );
        }
      }
    }

    // Mirror C++ invalidation-before-prefill so overflow leaves KV empty.
    engine.prefixHash = null;
    engine.pinnedPrefix = '';
    engine.nKeep = 0;

    if (systemPrefix.contains('OVERFLOW')) {
      throw const TallyNativeException(
        TallyErrorCode.contextOverflow,
        'System prefix exceeds context window',
      );
    }

    if (getCancelFlag(cancelFlagAddress) != 0) {
      return const TallyPrefixStats(
        promptTokens: 0,
        cacheHit: false,
        prefillMs: 0.0,
        cancelled: true,
      );
    }

    engine.prefixHash = prefixHash;
    engine.pinnedPrefix = systemPrefix;
    engine.nKeep = systemPrefix.length ~/ 4 + 1;
    return TallyPrefixStats(
      promptTokens: engine.nKeep,
      cacheHit: false,
      prefillMs: 14.5,
    );
  }

  @override
  TallyGenerationResult generate({
    required int handle,
    required String userSuffix,
    String? gbnfGrammar,
    required int maxTokens,
    required int cancelFlagAddress,
    void Function(String chunk)? onToken,
  }) {
    final engine = _engines[handle]!;

    if (mode == 'delayed_ignore_cancel') {
      // Simulates a blocked native call that ignores cancel briefly (longer
      // than a short test disposeTimeout) and reads cancelFlagAddress at the
      // very end to prove the main isolate did NOT free it prematurely.
      final sw = Stopwatch()..start();
      while (sw.elapsedMilliseconds < 250) {}
      final flagAtEnd = getCancelFlag(cancelFlagAddress);
      return TallyGenerationResult(
        text: 'flag=$flagAtEnd',
        backendName: 'metal',
        ttftMs: 1.0,
        prefillMs: 1.0,
        decodeMs: 250.0,
        promptTokens: 8,
        cachedPrefixTokens: engine.nKeep,
        generatedTokens: 1,
        cancelled: flagAtEnd != 0,
        peakRssBytes: 128 * 1024 * 1024,
        stopReason: flagAtEnd != 0
            ? TallyStopReason.cancelled
            : TallyStopReason.eog,
      );
    }

    if (mode == 'echo_prefix') {
      final text = 'PREFIX=${engine.pinnedPrefix}|SUFFIX=$userSuffix';
      onToken?.call(text);
      return TallyGenerationResult(
        text: text,
        backendName: 'metal',
        ttftMs: 10.0,
        prefillMs: 10.0,
        decodeMs: 5.0,
        promptTokens: engine.nKeep + userSuffix.length ~/ 4,
        cachedPrefixTokens: engine.nKeep,
        generatedTokens: 4,
        cancelled: false,
        peakRssBytes: 256 * 1024 * 1024,
        stopReason: TallyStopReason.eog,
      );
    }

    if (mode == 'crash_on_trigger' && userSuffix.contains('CRASH_WORKER')) {
      // Simulate unexpected native/isolate termination mid-session.
      Isolate.current.kill(priority: Isolate.immediate);
      while (true) {}
    }

    if (mode == 'context_full') {
      return const TallyGenerationResult(
        text: '{"date":"2026-',
        backendName: 'metal',
        ttftMs: 10.0,
        prefillMs: 10.0,
        decodeMs: 5.0,
        promptTokens: 2047,
        cachedPrefixTokens: 0,
        generatedTokens: 1,
        cancelled: false,
        peakRssBytes: 256 * 1024 * 1024,
        stopReason: TallyStopReason.contextFull,
      );
    }

    final chunks = mode == 'slow_cancel'
        ? List<String>.generate(200, (i) => 'tok$i ')
        : const <String>['{"date":"2026-12-26",', '"payee":"星巴克"}'];

    final out = StringBuffer();
    var generated = 0;
    var cancelled = false;

    for (final chunk in chunks) {
      if (getCancelFlag(cancelFlagAddress) != 0) {
        cancelled = true;
        break;
      }
      if (mode == 'slow_cancel') {
        final sw = Stopwatch()..start();
        while (sw.elapsedMilliseconds < 10) {
          if (getCancelFlag(cancelFlagAddress) != 0) {
            cancelled = true;
            break;
          }
        }
        if (cancelled) break;
      }
      out.write(chunk);
      generated++;
      onToken?.call(chunk);
    }

    return TallyGenerationResult(
      text: out.toString(),
      backendName: 'metal',
      ttftMs: 42.0,
      prefillMs: 38.0,
      decodeMs: 112.0,
      promptTokens: engine.nKeep + userSuffix.length ~/ 4,
      cachedPrefixTokens: engine.nKeep,
      generatedTokens: generated,
      cancelled: cancelled,
      peakRssBytes: 512 * 1024 * 1024,
      stopReason: cancelled ? TallyStopReason.cancelled : TallyStopReason.eog,
    );
  }

  @override
  void clearKv(int handle) {
    final engine = _engines[handle];
    if (engine != null) {
      engine.prefixHash = null;
      engine.pinnedPrefix = '';
      engine.nKeep = 0;
    }
  }

  @override
  void destroyEngine(int handle) {
    if (mode == 'slow_unload') {
      final sw = Stopwatch()..start();
      while (sw.elapsedMilliseconds < 120) {}
    }
    _engines.remove(handle);
  }

  @override
  void bindOwnerEpoch(int handle, int ownerEpoch) {
    _engines[handle]?.ownerEpoch = ownerEpoch;
  }

  @override
  int destroyEnginesForEpoch(int ownerEpoch) {
    if (ownerEpoch == 0) return 0;
    final toRemove = [
      for (final entry in _engines.entries)
        if (entry.value.ownerEpoch == ownerEpoch) entry.key,
    ];
    for (final h in toRemove) {
      _engines.remove(h);
    }
    return toRemove.length;
  }

  @override
  int activeEngineCount() => _engines.length;
}

class _FakeEngineState {
  int ownerEpoch = 0;
  String? prefixHash;
  String pinnedPrefix = '';
  int nKeep = 0;
}

class _FakeBackgroundTaskBridge implements TallyBackgroundTaskBridge {
  _FakeBackgroundTaskBridge({this.grant = true, this.remainingTime});

  bool grant;
  Duration? remainingTime;
  int beginCount = 0;
  int endCount = 0;
  final List<int> begunTokens = [];
  final List<int> endedTokens = [];
  final Map<int, void Function(int)> _expiryCallbacks = {};
  final List<Completer<TallyBackgroundTaskGrant>> _deferredBeginQueue = [];

  void deferNextBegin(Completer<TallyBackgroundTaskGrant> completer) {
    _deferredBeginQueue.add(completer);
  }

  bool hasActiveCallback(int token) => _expiryCallbacks.containsKey(token);

  void triggerExpiration([int? token]) {
    final target =
        token ??
        (_expiryCallbacks.keys.isNotEmpty ? _expiryCallbacks.keys.last : null);
    if (target == null) return;
    final cb = _expiryCallbacks.remove(target);
    cb?.call(target);
  }

  @override
  Future<TallyBackgroundTaskGrant> beginBackgroundTask({
    required int token,
    required void Function(int expiredToken) onExpired,
  }) async {
    beginCount++;
    begunTokens.add(token);
    _expiryCallbacks[token] = onExpired;

    if (_deferredBeginQueue.isNotEmpty) {
      final deferred = _deferredBeginQueue.removeAt(0);
      final result = await deferred.future;
      if (!result.granted) {
        _expiryCallbacks.remove(token);
      }
      return result;
    }

    if (!grant) {
      _expiryCallbacks.remove(token);
      return TallyBackgroundTaskGrant(granted: false, token: token);
    }
    return TallyBackgroundTaskGrant(
      granted: true,
      token: token,
      remainingTime: remainingTime,
    );
  }

  @override
  Future<void> endBackgroundTask(int token) async {
    endCount++;
    endedTokens.add(token);
    _expiryCallbacks.remove(token);
  }
}

/// Deterministic in-process executor for `FakeAsync` timer and lifecycle tests.
class _SyncTimerExecutor implements TallyRuntimeExecutor {
  _SyncTimerExecutor({
    this.failWarmUp = false,
    this.warmUpCompleter,
    this.failRuntimeInfo = false,
    this.inferResultText = '{"date":"2026-12-26","payee":"Coffee"}',
  });

  bool failWarmUp;
  Completer<TallyPrefixStats>? warmUpCompleter;
  bool failRuntimeInfo;
  String inferResultText;

  /// Optional scripted load hook for testing slow/failing/superseded loads.
  Future<void> Function(int loadCallIndex, TallyEngineConfig config)? onLoad;
  Future<TallyGenerationResult> Function()? onInfer;

  int loadCount = 0;
  int warmUpCount = 0;
  int inferCount = 0;
  int unloadCount = 0;
  int cancelCount = 0;

  @override
  void Function()? onWorkerExited;

  void simulateWorkerExit() {
    onWorkerExited?.call();
  }

  @override
  Future<TallyMemoryQueryResult> queryAvailableMemory() async =>
      const TallyMemoryQueryResult(known: true, bytes: 2 * 1024 * 1024 * 1024);

  @override
  Future<TallyRuntimeInfo> runtimeInfo() async {
    if (failRuntimeInfo) {
      throw const TallyNativeException(
        TallyErrorCode.internal,
        'tally_runtime_info returned null',
      );
    }
    return const TallyRuntimeInfo(
      abiVersion: kTallyExpectedAbiVersion,
      backendName: 'metal',
      archAbi: 'arm64-v8a',
      metalSupported: true,
      flashAttnSupported: true,
      kvQ8Supported: true,
      isSimulator: false,
      availableMemoryBytes: 2 * 1024 * 1024 * 1024,
      recommendedThreads: 2,
      recommendedThreadsBatch: 4,
      recommendedGpuLayers: 99,
      llamaCppTag: 'b13718',
    );
  }

  @override
  Future<int> availableMemoryBytes() async => 2 * 1024 * 1024 * 1024;

  @override
  Future<void> load(TallyEngineConfig config) async {
    final idx = ++loadCount;
    if (onLoad != null) {
      await onLoad!(idx, config);
    }
  }

  @override
  Future<TallyPrefixStats> setPrefix(
    String systemPrefix,
    String prefixHash,
  ) async {
    warmUpCount++;
    if (warmUpCompleter != null) {
      return warmUpCompleter!.future;
    }
    if (failWarmUp) {
      throw const TallyNativeException(
        TallyErrorCode.contextOverflow,
        'Prefix too long',
      );
    }
    return const TallyPrefixStats(
      promptTokens: 32,
      cacheHit: false,
      prefillMs: 5.0,
    );
  }

  @override
  Future<TallyGenerationResult> infer({
    required String systemPrefix,
    required String prefixHash,
    required String userSuffix,
    String? gbnfGrammar,
    required int maxTokens,
    void Function(String token)? onToken,
  }) async {
    inferCount++;
    if (onInfer != null) {
      return onInfer!();
    }
    return TallyGenerationResult(
      text: inferResultText,
      backendName: 'metal',
      ttftMs: 1.0,
      prefillMs: 1.0,
      decodeMs: 1.0,
      promptTokens: 10,
      cachedPrefixTokens: 0,
      generatedTokens: inferResultText.isEmpty ? 0 : 4,
      cancelled: inferResultText.isEmpty,
      peakRssBytes: 0,
      stopReason: inferResultText.isEmpty
          ? TallyStopReason.cancelled
          : TallyStopReason.eog,
    );
  }

  @override
  Future<void> cancel() async {
    cancelCount++;
  }

  @override
  Future<void> clearKv() async {}

  @override
  Future<void> unload() async {
    unloadCount++;
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  TallyInferenceRequest buildRequest(String systemPrompt, String userPrompt) =>
      TallyInferenceRequest(
        prompt: buildTallyChatMlPrompt(
          systemPrompt: systemPrompt,
          userPrompt: userPrompt,
        ),
        gbnfGrammar: 'root ::= "{" [^}]* "}"',
        maxTokens: 128,
      );

  /// Helper enforcing teardown order: unload backend first, then dispose
  /// injected worker and assert clean exit with zero leaked cancel flags.
  (IsolateTallyWorkerClient, NativeTallyBackend) createManagedWorkerBackend({
    required String mode,
    TallyEngineConfig Function()? configProvider,
    TallyCircuitBreakerStore? store,
    Duration disposeTimeout = const Duration(seconds: 5),
  }) {
    final worker = IsolateTallyWorkerClient(
      libraryPath: mode,
      apiFactory: _createIsolateFakeApi,
      cancelFlagWriter: _testFakeCancelFlagWriter,
      epochReclaimer: _testNoOpEpochReclaimer,
      ownerEpochAllocator: _testOwnerEpochAllocator,
      disposeTimeout: disposeTimeout,
    );
    final backend = NativeTallyBackend(
      configProvider:
          configProvider ??
          () => const TallyEngineConfig(modelPath: '/tmp/tally.gguf'),
      executor: worker,
      circuitBreakerStore: store,
    );
    addTearDown(() async {
      await backend.unload();
      await backend.dispose();
      await worker.dispose();
      expect(worker.hasExited, isTrue);
      expect(worker.ownedCancelFlagCount, 0);
    });
    return (worker, backend);
  }

  group('NativeTallyBackend with real background Worker Isolate', () {
    test(
      'warmUp pins prefix idempotently, infer streams tokens with telemetry, '
      'clearKvCache evicts prefix, and unload releases engine',
      () async {
        final (_, backend) = createManagedWorkerBackend(mode: 'normal');

        expect(backend.status, TallyBackendStatus.unloaded);

        final info = await backend.probeRuntimeInfo();
        expect(info.backendName, 'metal');
        expect(info.metalSupported, isTrue);
        expect(info.recommendedGpuLayers, 99);
        expect(backend.capabilities.backendName, 'metal');

        final w1 = await backend.warmUp(
          '<|im_start|>system\nLedger A<|im_end|>\n',
        );
        expect(backend.status, TallyBackendStatus.ready);
        expect(w1.cacheHit, isFalse);
        expect(w1.cancelled, isFalse);
        expect(w1.promptTokens, greaterThan(0));

        final w2 = await backend.warmUp(
          '<|im_start|>system\nLedger A<|im_end|>\n',
        );
        expect(w2.cacheHit, isTrue);
        expect(w2.latencyMs, 0.0);

        final streamed = <String>[];
        final req = buildRequest('Ledger A', 'Coffee 32 CNY');
        final res = await backend.infer(req, onToken: streamed.add);
        expect(res.cancelled, isFalse);
        expect(res.rawOutput, '{"date":"2026-12-26","payee":"星巴克"}');
        expect(streamed.join(), res.rawOutput);
        expect(res.prefixCacheHit, isTrue);
        expect(res.ttftMs, 42.0);
        expect(res.latencyMs, 150.0);
        expect(backend.lastTelemetry?.peakRssBytes, 512 * 1024 * 1024);
        expect(backend.status, TallyBackendStatus.ready);

        await backend.clearKvCache();
        expect(backend.lastTelemetry, isNull);
        final w3 = await backend.warmUp(
          '<|im_start|>system\nLedger A<|im_end|>\n',
        );
        expect(w3.cacheHit, isFalse);

        await backend.unload();
        expect(backend.status, TallyBackendStatus.unloaded);
        final res2 = await backend.infer(req);
        expect(res2.cancelled, isFalse);
        expect(backend.status, TallyBackendStatus.ready);
      },
    );

    test('A -> overflow B -> A re-prefills A and concurrent warmUp(B) + '
        'infer(A) always runs A against A prefix, empty prefix clears KV', () async {
      final (_, backend) = createManagedWorkerBackend(mode: 'echo_prefix');

      final reqA = buildRequest('LEDGER_A', 'coffee 10');
      final wA = await backend.warmUp(
        reqA.prompt.systemPrefix,
        prefixHash: reqA.prompt.systemPrefixHash,
      );
      expect(wA.cacheHit, isFalse);

      // Overflowing prefix B clears KV in native engine.
      await expectLater(
        backend.warmUp('OVERFLOW_LEDGER_B', prefixHash: 'hash-overflow'),
        throwsA(
          isA<TallyNativeException>().having(
            (e) => e.code,
            'code',
            TallyErrorCode.contextOverflow,
          ),
        ),
      );

      // Next infer(A) must re-prefill LEDGER_A rather than hitting stale cache.
      final resAfterOverflow = await backend.infer(reqA);
      expect(resAfterOverflow.cancelled, isFalse);
      expect(
        resAfterOverflow.rawOutput,
        contains('PREFIX=${reqA.prompt.systemPrefix}'),
      );

      // Concurrent warmUp(B) queued right before infer(A) must NEVER feed B's
      // prefix to infer(A).
      final reqB = buildRequest('LEDGER_B', 'lunch 25');
      final warmBFuture = backend.warmUp(
        reqB.prompt.systemPrefix,
        prefixHash: reqB.prompt.systemPrefixHash,
      );
      final inferAFuture = backend.infer(reqA);
      await warmBFuture;
      final resA = await inferAFuture;
      expect(resA.cancelled, isFalse);
      expect(resA.rawOutput, contains('PREFIX=${reqA.prompt.systemPrefix}'));
      expect(resA.rawOutput, isNot(contains('LEDGER_B')));

      // Empty systemPrefix explicitly clears KV so LEDGER_A is not reused.
      final emptyPrefixReq = TallyInferenceRequest(
        prompt: const TallyChatMlPrompt(
          systemPrompt: '',
          userPrompt: 'bare suffix',
          systemPrefix: '',
          systemPrefixHash: '',
          userSuffix: 'bare suffix',
        ),
        maxTokens: 32,
      );
      final resEmpty = await backend.infer(emptyPrefixReq);
      expect(resEmpty.rawOutput, 'PREFIX=|SUFFIX=bare suffix');
    });

    test(
      'cancellation during load, profile switch during warmUp, and '
      'interleaved unload never leak stale output or report ready prematurely',
      () async {
        // 1. Cancel during load aborts warmUp cleanly.
        final (_, loadBackend) = createManagedWorkerBackend(mode: 'slow_load');
        final warmFuture = loadBackend.warmUp('Ledger A');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await loadBackend.cancel();
        final warmCancelled = await warmFuture;
        expect(warmCancelled.cancelled, isTrue);

        // 2. Switching ledger during warmUp inside runTallyContractPipeline
        //    cancels warmUp and NEVER proceeds to infer().
        final (_, warmBackend) = createManagedWorkerBackend(
          mode: 'slow_warmup',
        );
        await warmBackend.ensureLoaded();
        final accounts = [
          Account(
            name: 'Expenses:Food',
            status: AccountStatus.open,
            amount: CalculatedAmount(
              calculated: Amount(Decimal.zero, 'CNY'),
              detail: {'CNY': Decimal.zero},
            ),
          ),
          Account(
            name: 'Assets:Cash',
            status: AccountStatus.open,
            amount: CalculatedAmount(
              calculated: Amount(Decimal.zero, 'CNY'),
              detail: {'CNY': Decimal.zero},
            ),
          ),
        ];
        final pipeFuture = runTallyContractPipeline(
          backend: warmBackend,
          rawText: 'coffee 10',
          accounts: accounts,
          today: DateTime(2026, 12, 26),
          intent: CreateIntent(),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await warmBackend.clearKvCache();
        final outcome = await pipeFuture;
        expect(outcome.isCancelled, isTrue);
        expect(outcome.mapping, isNull);
        expect(warmBackend.lastTelemetry, isNull);

        // 3. Unload in progress immediately reports unloaded and queues next
        //    infer cleanly after teardown.
        final (_, unloadBackend) = createManagedWorkerBackend(
          mode: 'slow_unload',
        );
        await unloadBackend.ensureLoaded();
        expect(unloadBackend.status, TallyBackendStatus.ready);
        final unloadFuture = unloadBackend.unload();
        expect(unloadBackend.status, TallyBackendStatus.unloaded);
        final req = buildRequest('Ledger A', 'tea 8');
        final inferAfterUnload = unloadBackend.infer(req);
        await unloadFuture;
        final res = await inferAfterUnload;
        expect(res.cancelled, isFalse);
        expect(unloadBackend.status, TallyBackendStatus.ready);
      },
    );

    test('worker dispose timeout defers cancel-flag free until blocked native '
        'call returns and worker isolate exits cleanly without UAF', () async {
      final worker = IsolateTallyWorkerClient(
        libraryPath: 'delayed_ignore_cancel',
        apiFactory: _createIsolateFakeApi,
        cancelFlagWriter: _testFakeCancelFlagWriter,
        epochReclaimer: _testNoOpEpochReclaimer,
        ownerEpochAllocator: _testOwnerEpochAllocator,
        disposeTimeout: const Duration(milliseconds: 40),
      );
      await worker.load(const TallyEngineConfig(modelPath: '/tmp/tally.gguf'));

      final inferFuture = worker.infer(
        systemPrefix: 'sys',
        prefixHash: 'h1',
        userSuffix: 'usr',
        maxTokens: 16,
      );
      final expectInferErr = expectLater(
        inferFuture,
        throwsA(isA<TallyNativeException>()),
      );
      // Let the worker enter the 250ms blocked native call.
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // dispose() times out after 40ms without killing the isolate or
      // prematurely freeing the cancel flag while C++ is still reading it.
      await worker.dispose();
      await expectInferErr;
      expect(worker.hasExited, isFalse);
      expect(worker.ownedCancelFlagCount, greaterThan(0));

      // Wait for the 250ms native call to return and worker to exit cleanly.
      final sw = Stopwatch()..start();
      while (!worker.hasExited && sw.elapsedMilliseconds < 3000) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(worker.hasExited, isTrue);
      expect(worker.ownedCancelFlagCount, 0);
    });

    test('disposing worker while Isolate.spawn is still starting cleanly '
        'terminates the late isolate with zero leaks', () async {
      final worker = IsolateTallyWorkerClient(
        libraryPath: 'normal',
        apiFactory: _createIsolateFakeApi,
        cancelFlagWriter: _testFakeCancelFlagWriter,
        epochReclaimer: _testNoOpEpochReclaimer,
        ownerEpochAllocator: _testOwnerEpochAllocator,
      );
      final infoFuture = worker.runtimeInfo();
      final expectInfoErr = expectLater(
        infoFuture,
        throwsA(isA<TallyNativeException>()),
      );
      // Immediately dispose before spawn handshake finishes.
      await worker.dispose();
      await expectInfoErr;

      final sw = Stopwatch()..start();
      while (!worker.hasExited && sw.elapsedMilliseconds < 3000) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(worker.hasExited, isTrue);
      expect(worker.ownedCancelFlagCount, 0);
    });

    test(
      'cancel interrupts in-flight generation inside background Worker Isolate '
      'via atomic cancel flag',
      () async {
        final (_, backend) = createManagedWorkerBackend(mode: 'slow_cancel');

        final received = <String>[];
        final req = buildRequest('Ledger A', 'Slow receipt');

        final future = backend.infer(
          req,
          onToken: (chunk) {
            received.add(chunk);
            if (received.length == 2) {
              unawaited(backend.cancel());
            }
          },
        );

        final res = await future.timeout(const Duration(seconds: 5));
        expect(res.cancelled, isTrue);
        expect(received.length, greaterThanOrEqualTo(2));
        expect(received.length, lessThan(200));
        expect(backend.status, TallyBackendStatus.ready);
      },
    );

    test(
      'context-full stop reason surfaces explicit contextOverflow error',
      () async {
        final (_, backend) = createManagedWorkerBackend(mode: 'context_full');
        await expectLater(
          backend.infer(buildRequest('Ledger A', 'long receipt')),
          throwsA(
            isA<TallyNativeException>().having(
              (e) => e.code,
              'code',
              TallyErrorCode.contextOverflow,
            ),
          ),
        );
        expect(backend.status, TallyBackendStatus.ready);
      },
    );

    test('unsupported platform trips persistent circuit breaker and recovers '
        'only after resetCircuitBreaker()', () async {
      final store = InMemoryTallyCircuitBreakerStore();
      final (_, backend) = createManagedWorkerBackend(
        mode: 'unsupported',
        store: store,
      );

      await expectLater(
        backend.ensureLoaded(),
        throwsA(
          isA<TallyNativeException>().having(
            (e) => e.code,
            'code',
            TallyErrorCode.unsupportedPlatform,
          ),
        ),
      );
      expect(backend.isCircuitBroken, isTrue);
      expect(backend.status, TallyBackendStatus.error);
      expect(store.readReason(), isNotNull);

      await expectLater(
        backend.ensureLoaded(),
        throwsA(
          isA<TallyNativeException>().having(
            (e) => e.code,
            'code',
            TallyErrorCode.circuitBroken,
          ),
        ),
      );

      await backend.resetCircuitBreaker();
      expect(backend.isCircuitBroken, isFalse);
      expect(backend.status, TallyBackendStatus.unloaded);
      expect(store.readReason(), isNull);
    });

    test(
      'memory guard enforces 0, 449 MiB, unknown (reject) vs 450 MiB and '
      'disabled threshold 0 (allow) without tripping circuit breaker',
      () async {
        for (final rejectMode in const ['mem_zero', 'mem_449', 'mem_unknown']) {
          final (_, backend) = createManagedWorkerBackend(mode: rejectMode);
          await expectLater(
            backend.ensureLoaded(),
            throwsA(
              isA<TallyNativeException>().having(
                (e) => e.code,
                'code',
                TallyErrorCode.insufficientMemory,
              ),
            ),
            reason: '$rejectMode must reject under 450 MiB threshold',
          );
          expect(backend.isCircuitBroken, isFalse);
          expect(backend.status, TallyBackendStatus.unloaded);
        }

        // Exactly 450 MiB passes the memory guard.
        final (_, ok450) = createManagedWorkerBackend(mode: 'mem_450');
        await ok450.ensureLoaded();
        expect(ok450.status, TallyBackendStatus.ready);

        // Explicitly disabling threshold (0) allows load even when avail == 0.
        final (_, okDisabled) = createManagedWorkerBackend(
          mode: 'mem_zero',
          configProvider: () => const TallyEngineConfig(
            modelPath: '/tmp/tally.gguf',
            minAvailableMemoryBytes: 0,
          ),
        );
        await okDisabled.ensureLoaded();
        expect(okDisabled.status, TallyBackendStatus.ready);
      },
    );
  });

  group('TallyLifecycleController', () {
    test('unloads 15s after entering paused/detached when bg task granted', () {
      fakeAsync((async) {
        final fake = FakeTallyBackend();
        fake.warmUp('sys');
        async.flushMicrotasks();
        final bg = _FakeBackgroundTaskBridge(grant: true);

        final controller = TallyLifecycleController(
          backend: fake,
          backgroundTaskBridge: bg,
          clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
        );
        controller.didChangeAppLifecycleState(AppLifecycleState.paused);
        async.flushMicrotasks();
        expect(bg.beginCount, 1);
        expect(controller.hasPendingBackgroundUnload, isTrue);

        async.elapse(const Duration(seconds: 14));
        expect(fake.unloadCount, 0);

        async.elapse(const Duration(seconds: 1));
        expect(fake.unloadCount, 1);
        expect(fake.status, TallyBackendStatus.unloaded);
        expect(bg.endCount, greaterThanOrEqualTo(1));

        controller.dispose();
      });
    });

    test(
      'unloads immediately when OS denies background task or expires early',
      () {
        // 1. OS refuses background task -> immediate unload.
        fakeAsync((async) {
          final fake = FakeTallyBackend();
          fake.warmUp('sys');
          async.flushMicrotasks();
          final bg = _FakeBackgroundTaskBridge(grant: false);

          final controller = TallyLifecycleController(
            backend: fake,
            backgroundTaskBridge: bg,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
          );
          controller.didChangeAppLifecycleState(AppLifecycleState.paused);
          async.flushMicrotasks();
          expect(fake.unloadCount, 1);
          expect(fake.status, TallyBackendStatus.unloaded);
          controller.dispose();
        });

        // 2. OS fires expirationHandler at t=3s -> immediate unload before 15s.
        fakeAsync((async) {
          final fake = FakeTallyBackend();
          fake.warmUp('sys');
          async.flushMicrotasks();
          final bg = _FakeBackgroundTaskBridge(grant: true);

          final controller = TallyLifecycleController(
            backend: fake,
            backgroundTaskBridge: bg,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
          );
          controller.didChangeAppLifecycleState(AppLifecycleState.paused);
          async.elapse(const Duration(seconds: 3));
          expect(fake.unloadCount, 0);

          bg.triggerExpiration();
          async.flushMicrotasks();
          expect(fake.unloadCount, 1);
          expect(fake.status, TallyBackendStatus.unloaded);
          controller.dispose();
        });
      },
    );

    test('resumed after wall-clock 15s suspension deadline still unloads', () {
      fakeAsync((async) {
        var wallNow = DateTime(2026, 12, 26, 12, 0, 0);
        final fake = FakeTallyBackend();
        fake.warmUp('sys');
        async.flushMicrotasks();
        final bg = _FakeBackgroundTaskBridge(grant: true);

        final controller = TallyLifecycleController(
          backend: fake,
          backgroundTaskBridge: bg,
          clock: () => wallNow,
        );
        controller.didChangeAppLifecycleState(AppLifecycleState.paused);
        async.flushMicrotasks();

        // Simulate OS suspension where Dart timer did NOT advance, yet 25s of
        // real wall-clock time elapsed before resuming.
        wallNow = wallNow.add(const Duration(seconds: 25));
        controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
        async.flushMicrotasks();

        expect(fake.unloadCount, 1);
        expect(fake.status, TallyBackendStatus.unloaded);
        controller.dispose();
      });
    });

    test(
      'cancels 15s background unload timer when resumed before deadline',
      () {
        fakeAsync((async) {
          final fake = FakeTallyBackend();
          fake.warmUp('sys');
          async.flushMicrotasks();
          final bg = _FakeBackgroundTaskBridge(grant: true);

          final controller = TallyLifecycleController(
            backend: fake,
            backgroundTaskBridge: bg,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
          );
          controller.didChangeAppLifecycleState(AppLifecycleState.paused);
          async.elapse(const Duration(seconds: 10));
          expect(fake.unloadCount, 0);

          controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
          expect(controller.hasPendingBackgroundUnload, isFalse);

          async.elapse(const Duration(seconds: 30));
          expect(fake.unloadCount, 0);
          expect(fake.status, TallyBackendStatus.ready);

          controller.dispose();
        });
      },
    );

    test('unloads immediately on didHaveMemoryPressure', () {
      fakeAsync((async) {
        final fake = FakeTallyBackend();
        fake.warmUp('sys');
        async.flushMicrotasks();

        final controller = TallyLifecycleController(
          backend: fake,
          backgroundTaskBridge: _FakeBackgroundTaskBridge(),
        );
        controller.didHaveMemoryPressure();
        async.flushMicrotasks();

        expect(fake.unloadCount, 1);
        expect(fake.status, TallyBackendStatus.unloaded);
        controller.dispose();
      });
    });

    test('failed warmUp, cancelled infer, long warmUp across 90s, and '
        'controller dispose callback unbinding all behave deterministically', () {
      // 1. Failed first warmUp still arms 90s idle timer and unloads at 90s.
      fakeAsync((async) {
        final exec = _SyncTimerExecutor(failWarmUp: true);
        final backend = NativeTallyBackend(
          configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
          executor: exec,
        );
        final controller = TallyLifecycleController(
          backend: backend,
          backgroundTaskBridge: _FakeBackgroundTaskBridge(),
        )..bindToBackend();

        expect(
          backend.warmUp('OVERFLOW'),
          throwsA(isA<TallyNativeException>()),
        );
        async.flushMicrotasks();
        expect(backend.status, TallyBackendStatus.ready);

        async.elapse(const Duration(seconds: 89));
        expect(exec.unloadCount, 0);
        async.elapse(const Duration(seconds: 1));
        expect(exec.unloadCount, 1);
        expect(backend.status, TallyBackendStatus.unloaded);

        controller.dispose();
        expect(backend.onActivity, isNull);
      });

      // 2. Cancelled first infer still arms 90s idle timer and unloads at 90s.
      fakeAsync((async) {
        final exec = _SyncTimerExecutor(inferResultText: '');
        final backend = NativeTallyBackend(
          configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
          executor: exec,
        );
        final controller = TallyLifecycleController(
          backend: backend,
          backgroundTaskBridge: _FakeBackgroundTaskBridge(),
        )..bindToBackend();

        backend.infer(buildRequest('sys', 'usr'));
        async.flushMicrotasks();
        expect(backend.status, TallyBackendStatus.ready);

        async.elapse(const Duration(seconds: 90));
        expect(exec.unloadCount, 1);
        expect(backend.status, TallyBackendStatus.unloaded);

        controller.dispose();
      });

      // 3. Long warmUp crossing 90s stays busy and is NOT interrupted.
      fakeAsync((async) {
        final warmCompleter = Completer<TallyPrefixStats>();
        final exec = _SyncTimerExecutor(warmUpCompleter: warmCompleter);
        final backend = NativeTallyBackend(
          configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
          executor: exec,
        );
        final controller = TallyLifecycleController(
          backend: backend,
          backgroundTaskBridge: _FakeBackgroundTaskBridge(),
        )..bindToBackend();

        backend.ensureLoaded();
        async.flushMicrotasks();
        expect(backend.status, TallyBackendStatus.ready);

        // Start a slow warmUp at t=80s that crosses the t=90s idle deadline.
        async.elapse(const Duration(seconds: 80));
        backend.warmUp('slow prefix');
        async.flushMicrotasks();
        expect(backend.status, TallyBackendStatus.busy);

        async.elapse(const Duration(seconds: 20));
        expect(exec.unloadCount, 0);
        expect(backend.status, TallyBackendStatus.busy);

        // Finish warmUp -> returns to ready and unloads 90s later.
        warmCompleter.complete(
          const TallyPrefixStats(
            promptTokens: 32,
            cacheHit: false,
            prefillMs: 100.0,
          ),
        );
        async.flushMicrotasks();
        expect(backend.status, TallyBackendStatus.ready);

        async.elapse(const Duration(seconds: 90));
        expect(exec.unloadCount, 1);
        expect(backend.status, TallyBackendStatus.unloaded);

        controller.dispose();
        expect(backend.onActivity, isNull);
      });
    });

    test('clears KV cache immediately on ledger profile switch', () async {
      final fake = FakeTallyBackend();
      await fake.warmUp('Ledger A system prompt');
      expect(fake.lastWarmedPrefix, isNotNull);

      final controller = TallyLifecycleController(
        backend: fake,
        backgroundTaskBridge: _FakeBackgroundTaskBridge(),
      );
      await controller.onLedgerProfileChanged();

      expect(fake.clearKvCacheCount, 1);
      expect(fake.lastWarmedPrefix, isNull);
      controller.dispose();
    });

    test(
      'schedules early unload from OS remainingTime minus safetyMargin '
      'and blocks new loads while backgrounded (even when unloaded)',
      () {
        fakeAsync((async) {
          final exec = _SyncTimerExecutor();
          final backend = NativeTallyBackend(
            configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
            executor: exec,
          );
          final bg = _FakeBackgroundTaskBridge(
            grant: true,
            remainingTime: const Duration(seconds: 8),
          );
          final controller = TallyLifecycleController(
            backend: backend,
            backgroundUnloadDelay: const Duration(seconds: 15),
            backgroundSafetyMargin: const Duration(seconds: 3),
            backgroundTaskBridge: bg,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
          )..bindToBackend();

          // 1. Even when initially unloaded, entering background blocks new
          //    warmUp/infer/ensureLoaded attempts so nothing loads in background.
          controller.didChangeAppLifecycleState(AppLifecycleState.paused);
          async.flushMicrotasks();
          expect(backend.isBackgroundSuspended, isTrue);

          TallyWarmUpResult? blockedWarm;
          backend.warmUp('sys').then((r) => blockedWarm = r);
          TallyInferenceResponse? blockedInfer;
          backend.infer(buildRequest('sys', 'usr')).then((r) => blockedInfer = r);
          async.flushMicrotasks();
          expect(blockedWarm?.cancelled, isTrue);
          expect(blockedInfer?.cancelled, isTrue);
          expect(exec.loadCount, 0);

          // 2. Resume restores foreground requests and loads cleanly.
          controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
          async.flushMicrotasks();
          expect(backend.isBackgroundSuspended, isFalse);

          backend.ensureLoaded();
          async.flushMicrotasks();
          expect(backend.status, TallyBackendStatus.ready);
          expect(exec.loadCount, 1);

          // 3. Pause with OS remainingTime=8s and safetyMargin=3s -> unloads at
          //    t=5s (well before 15s) and ends the matching token after unload.
          controller.didChangeAppLifecycleState(AppLifecycleState.paused);
          async.flushMicrotasks();
          expect(bg.begunTokens, hasLength(1));
          final pausedToken = bg.begunTokens.single;

          async.elapse(const Duration(seconds: 4));
          expect(exec.unloadCount, 0);

          async.elapse(const Duration(seconds: 1));
          expect(exec.unloadCount, 1);
          expect(backend.status, TallyBackendStatus.unloaded);
          expect(bg.endedTokens, [pausedToken]);

          // 4. After unloading in background, new infer is still blocked until
          //    resumed.
          TallyInferenceResponse? postUnloadBlocked;
          backend
              .infer(buildRequest('sys', 'usr'))
              .then((r) => postUnloadBlocked = r);
          async.flushMicrotasks();
          expect(postUnloadBlocked?.cancelled, isTrue);
          expect(exec.loadCount, 1);

          controller.dispose();
        });
      },
    );

    test(
      'delayed begin reply for pause A after pause B is granted ends only '
      'token A and leaves B able to expire and unload',
      () {
        fakeAsync((async) {
          final fake = FakeTallyBackend();
          fake.warmUp('sys');
          async.flushMicrotasks();

          final bg = _FakeBackgroundTaskBridge(grant: true);
          final deferredA = Completer<TallyBackgroundTaskGrant>();
          bg.deferNextBegin(deferredA);

          final controller = TallyLifecycleController(
            backend: fake,
            backgroundTaskBridge: bg,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
          );

          // Pause A -> tokenA pending.
          controller.didChangeAppLifecycleState(AppLifecycleState.paused);
          async.flushMicrotasks();
          expect(bg.begunTokens, hasLength(1));
          final tokenA = bg.begunTokens[0];

          // Resume -> ends tokenA, then pause B -> tokenB granted immediately.
          controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
          controller.didChangeAppLifecycleState(AppLifecycleState.paused);
          async.flushMicrotasks();
          expect(bg.begunTokens, hasLength(2));
          final tokenB = bg.begunTokens[1];
          expect(tokenB, greaterThan(tokenA));
          expect(bg.hasActiveCallback(tokenB), isTrue);

          // Now A's delayed begin reply arrives with granted=true: MUST end
          // ONLY tokenA and keep tokenB's callback intact!
          deferredA.complete(
            TallyBackgroundTaskGrant(granted: true, token: tokenA),
          );
          async.flushMicrotasks();
          expect(bg.endedTokens, everyElement(equals(tokenA)));
          expect(bg.hasActiveCallback(tokenB), isTrue);
          expect(fake.unloadCount, 0);

          // Token B expires -> unloads cleanly and ends tokenB.
          bg.triggerExpiration(tokenB);
          async.flushMicrotasks();
          expect(fake.unloadCount, 1);
          expect(fake.status, TallyBackendStatus.unloaded);
          expect(bg.endedTokens, contains(tokenB));

          controller.dispose();
        });
      },
    );

    test(
      'controller attached after app is already paused syncs background gate, '
      'and disposing a superseded controller never lifts suspension',
      () {
        TestWidgetsFlutterBinding.ensureInitialized();
        fakeAsync((async) {
          var currentLifecycle = AppLifecycleState.paused;
          final exec = _SyncTimerExecutor();
          final backend = NativeTallyBackend(
            configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
            executor: exec,
          );
          final bg = _FakeBackgroundTaskBridge(grant: true);

          // Load model first before attaching any controller.
          backend.ensureLoaded();
          async.flushMicrotasks();
          expect(backend.status, TallyBackendStatus.ready);
          expect(backend.isBackgroundSuspended, isFalse);

          // Controller A is created and attached AFTER app is already paused.
          final controllerA = TallyLifecycleController(
            backend: backend,
            backgroundTaskBridge: bg,
            lifecycleStateProvider: () => currentLifecycle,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
            autoAttach: true,
          );
          async.flushMicrotasks();
          expect(controllerA.isAttached, isTrue);
          expect(backend.isBackgroundSuspended, isTrue);
          expect(controllerA.hasPendingBackgroundUnload, isTrue);

          // Controller B is created and attached while still paused, taking
          // over lifecycle ownership before Controller A is disposed.
          final controllerB = TallyLifecycleController(
            backend: backend,
            backgroundTaskBridge: bg,
            lifecycleStateProvider: () => currentLifecycle,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
            autoAttach: true,
          );
          async.flushMicrotasks();

          // Disposing superseded Controller A must NOT lift suspension or
          // clobber Controller B's activity hook.
          controllerA.dispose();
          expect(backend.isBackgroundSuspended, isTrue);
          expect(backend.onActivity, isNotNull);

          // Unload fires after 15s grace under Controller B.
          async.elapse(const Duration(seconds: 15));
          expect(exec.unloadCount, 1);
          expect(backend.status, TallyBackendStatus.unloaded);

          // Still suspended in background: new infer is blocked.
          TallyInferenceResponse? blocked;
          backend.infer(buildRequest('sys', 'usr')).then((r) => blocked = r);
          async.flushMicrotasks();
          expect(blocked?.cancelled, isTrue);
          expect(exec.loadCount, 1);

          // Even disposing Controller B while still paused must NOT impersonate
          // a foreground resume; only a controller attaching/resuming in
          // foreground restores loads.
          controllerB.dispose();
          expect(backend.isBackgroundSuspended, isTrue);

          currentLifecycle = AppLifecycleState.resumed;
          final controllerC = TallyLifecycleController(
            backend: backend,
            backgroundTaskBridge: bg,
            lifecycleStateProvider: () => currentLifecycle,
            autoAttach: true,
          );
          expect(backend.isBackgroundSuspended, isFalse);
          controllerC.dispose();
        });
      },
    );

    test(
      'constructing an unattached controller B does not steal ownership or '
      'onActivity from attached controller A across pause and resume',
      () {
        TestWidgetsFlutterBinding.ensureInitialized();
        fakeAsync((async) {
          final exec = _SyncTimerExecutor();
          final backend = NativeTallyBackend(
            configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
            executor: exec,
          );
          final bg = _FakeBackgroundTaskBridge(grant: true);

          final controllerA = TallyLifecycleController(
            backend: backend,
            backgroundTaskBridge: bg,
            lifecycleStateProvider: () => AppLifecycleState.resumed,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
            autoAttach: true,
          );
          final hookA = backend.onActivity;
          expect(hookA, isNotNull);

          // Construct controller B with autoAttach: false (not attached yet).
          final controllerB = TallyLifecycleController(
            backend: backend,
            backgroundTaskBridge: bg,
            lifecycleStateProvider: () => AppLifecycleState.resumed,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
            autoAttach: false,
          );
          expect(controllerB.isAttached, isFalse);
          // B MUST NOT have stolen onActivity or lifecycle ownership from A.
          expect(identical(backend.onActivity, hookA), isTrue);

          // Pause arrives on A (the attached observer): MUST suspend backend
          // and block new loads even though backend started unloaded.
          controllerA.didChangeAppLifecycleState(AppLifecycleState.paused);
          async.flushMicrotasks();
          expect(backend.isBackgroundSuspended, isTrue);

          TallyInferenceResponse? blocked;
          backend.infer(buildRequest('sys', 'usr')).then((r) => blocked = r);
          async.flushMicrotasks();
          expect(blocked?.cancelled, isTrue);
          expect(exec.loadCount, 0);

          // Resume arrives on A: MUST lift suspension and allow infer cleanly.
          controllerA.didChangeAppLifecycleState(AppLifecycleState.resumed);
          async.flushMicrotasks();
          expect(backend.isBackgroundSuspended, isFalse);

          TallyInferenceResponse? resumedRes;
          backend.infer(buildRequest('sys', 'usr')).then((r) => resumedRes = r);
          async.flushMicrotasks();
          expect(resumedRes?.cancelled, isFalse);
          expect(exec.loadCount, 1);

          // Detaching A while paused preserves suspension and unbinds A cleanly.
          controllerA.didChangeAppLifecycleState(AppLifecycleState.paused);
          controllerA.detach();
          expect(backend.isBackgroundSuspended, isTrue);
          expect(backend.onActivity, isNull);

          controllerB.dispose();
          controllerA.dispose();
        });
      },
    );

    test(
      'manual bindToBackend syncs initial paused state and detach releases '
      'ownership even when not attached as WidgetsBinding observer',
      () {
        TestWidgetsFlutterBinding.ensureInitialized();
        fakeAsync((async) {
          // Part 1: manual bindToBackend() with initial paused state immediately
          // closes the background suspension gate and blocks new loads.
          final exec1 = _SyncTimerExecutor();
          final backend1 = NativeTallyBackend(
            configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
            executor: exec1,
          );
          final pausedController = TallyLifecycleController(
            backend: backend1,
            backgroundTaskBridge: _FakeBackgroundTaskBridge(grant: true),
            lifecycleStateProvider: () => AppLifecycleState.paused,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
          );
          expect(backend1.isBackgroundSuspended, isFalse);

          pausedController.bindToBackend();
          async.flushMicrotasks();
          expect(pausedController.isBoundToBackend, isTrue);
          expect(pausedController.isAttached, isFalse);
          expect(backend1.isBackgroundSuspended, isTrue);

          TallyInferenceResponse? blockedRes;
          backend1
              .infer(buildRequest('sys', 'usr'))
              .then((r) => blockedRes = r);
          async.flushMicrotasks();
          expect(blockedRes?.cancelled, isTrue);
          expect(exec1.loadCount, 0);

          pausedController.detach();
          expect(pausedController.isBoundToBackend, isFalse);
          expect(backend1.isBackgroundSuspended, isTrue);
          expect(backend1.onActivity, isNull);
          pausedController.dispose();

          // Part 2: A is attached in foreground; B manually calls bindToBackend
          // then detach() (without attach); A MUST still control pause & resume.
          final exec2 = _SyncTimerExecutor();
          final backend2 = NativeTallyBackend(
            configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
            executor: exec2,
          );
          final bg = _FakeBackgroundTaskBridge(grant: true);

          final controllerA = TallyLifecycleController(
            backend: backend2,
            backgroundTaskBridge: bg,
            lifecycleStateProvider: () => AppLifecycleState.resumed,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
            autoAttach: true,
          );
          final controllerB = TallyLifecycleController(
            backend: backend2,
            backgroundTaskBridge: bg,
            lifecycleStateProvider: () => AppLifecycleState.resumed,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
          );

          controllerB.bindToBackend();
          expect(controllerB.isAttached, isFalse);
          expect(controllerB.isBoundToBackend, isTrue);
          controllerB.detach();
          expect(controllerB.isBoundToBackend, isFalse);

          // A now receives pause -> MUST suspend backend and block new loads.
          controllerA.didChangeAppLifecycleState(AppLifecycleState.paused);
          async.flushMicrotasks();
          expect(backend2.isBackgroundSuspended, isTrue);

          TallyInferenceResponse? blockedAfterBDetach;
          backend2
              .infer(buildRequest('sys', 'usr'))
              .then((r) => blockedAfterBDetach = r);
          async.flushMicrotasks();
          expect(blockedAfterBDetach?.cancelled, isTrue);
          expect(exec2.loadCount, 0);

          // A now receives resume -> MUST lift suspension and allow infer.
          controllerA.didChangeAppLifecycleState(AppLifecycleState.resumed);
          async.flushMicrotasks();
          expect(backend2.isBackgroundSuspended, isFalse);

          TallyInferenceResponse? okAfterResume;
          backend2
              .infer(buildRequest('sys', 'usr'))
              .then((r) => okAfterResume = r);
          async.flushMicrotasks();
          expect(okAfterResume?.cancelled, isFalse);
          expect(exec2.loadCount, 1);

          controllerB.dispose();
          controllerA.dispose();
        });
      },
    );

    test(
      'recreated controllers share monotonic tokens and native task table so '
      'delayed begin reply from disposed controller A never ends controller B',
      () {
        fakeAsync((async) {
          final fake = FakeTallyBackend();
          fake.warmUp('sys');
          async.flushMicrotasks();

          final sharedBridge = _FakeBackgroundTaskBridge(grant: true);
          final deferredA = Completer<TallyBackgroundTaskGrant>();
          sharedBridge.deferNextBegin(deferredA);

          final controllerA = TallyLifecycleController(
            backend: fake,
            backgroundTaskBridge: sharedBridge,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
          );

          // Controller A pauses -> tokenA in flight, then A is disposed before
          // native begin reply returns.
          controllerA.didChangeAppLifecycleState(AppLifecycleState.paused);
          async.flushMicrotasks();
          final tokenA = sharedBridge.begunTokens.single;
          controllerA.dispose();

          // Recreated Controller B pauses -> gets strictly greater tokenB and
          // is granted immediately in the same native task table.
          final controllerB = TallyLifecycleController(
            backend: fake,
            backgroundTaskBridge: sharedBridge,
            clock: () => async.getClock(DateTime(2026, 12, 26, 12)).now(),
          );
          controllerB.didChangeAppLifecycleState(AppLifecycleState.paused);
          async.flushMicrotasks();
          expect(sharedBridge.begunTokens, hasLength(2));
          final tokenB = sharedBridge.begunTokens[1];
          expect(tokenB, greaterThan(tokenA));
          expect(sharedBridge.hasActiveCallback(tokenB), isTrue);

          // Controller A's delayed begin reply now resolves: MUST end ONLY
          // tokenA and leave Controller B's tokenB intact!
          deferredA.complete(
            TallyBackgroundTaskGrant(granted: true, token: tokenA),
          );
          async.flushMicrotasks();
          expect(sharedBridge.endedTokens, everyElement(equals(tokenA)));
          expect(sharedBridge.hasActiveCallback(tokenB), isTrue);
          expect(fake.unloadCount, 0);

          // Controller B's token expires -> unloads cleanly.
          sharedBridge.triggerExpiration(tokenB);
          async.flushMicrotasks();
          expect(fake.unloadCount, 1);
          expect(fake.status, TallyBackendStatus.unloaded);
          expect(sharedBridge.endedTokens, contains(tokenB));

          controllerB.dispose();
        });
      },
    );
  });

  group('NativeTallyBackend load rollback, generation, and crash recovery', () {
    test(
      'rolls back worker engine handle when runtimeInfo fails after load '
      'and preserves the original error',
      () async {
        final exec = _SyncTimerExecutor(failRuntimeInfo: true);
        final backend = NativeTallyBackend(
          configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
          executor: exec,
        );

        await expectLater(
          backend.ensureLoaded(),
          throwsA(
            isA<TallyNativeException>()
                .having((e) => e.code, 'code', TallyErrorCode.internal)
                .having(
                  (e) => e.message,
                  'message',
                  contains('tally_runtime_info returned null'),
                ),
          ),
        );
        // Must have unloaded the already-created native handle immediately.
        expect(exec.loadCount, 1);
        expect(exec.unloadCount, 1);
        expect(backend.isCircuitBroken, isTrue);

        // Once runtimeInfo recovers and circuit breaker is reset, retry loads
        // cleanly.
        exec.failRuntimeInfo = false;
        await backend.resetCircuitBreaker();
        await backend.ensureLoaded();
        expect(exec.loadCount, 2);
        expect(backend.status, TallyBackendStatus.ready);
      },
    );

    test(
      'cancelling slow load A and immediately starting B lets B reload '
      'without inheriting A cancel or A contextInit circuit breaker',
      () async {
        final loadACompleter = Completer<void>();
        final exec = _SyncTimerExecutor();
        exec.onLoad = (int idx, TallyEngineConfig _) async {
          if (idx == 1) {
            await loadACompleter.future;
            // Even if superseded load A fails with contextInit, it must NOT
            // trip circuit breaker for newer generation B.
            throw const TallyNativeException(
              TallyErrorCode.contextInit,
              'Stale generation A failure',
            );
          }
        };

        final backend = NativeTallyBackend(
          configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
          executor: exec,
        );

        // Start slow load A via warmUp, then cancel A and immediately start B.
        final futureA = backend.warmUp('Ledger A');
        await Future<void>.delayed(Duration.zero);
        await backend.cancel();

        final futureB = backend.infer(buildRequest('Ledger B', 'lunch 25'));
        await Future<void>.delayed(Duration.zero);

        // Now let stale load A unwind with contextInit error.
        loadACompleter.complete();

        final resA = await futureA;
        final resB = await futureB;

        expect(resA.cancelled, isTrue);
        expect(backend.isCircuitBroken, isFalse);
        expect(resB.cancelled, isFalse);
        expect(resB.rawOutput, '{"date":"2026-12-26","payee":"Coffee"}');
        expect(exec.loadCount, 2);
        expect(backend.status, TallyBackendStatus.ready);
      },
    );

    test(
      'ledger switch triggered via onActivity during warmUp finally aborts '
      'runTallyContractPipeline before infer',
      () async {
        final exec = _SyncTimerExecutor();
        final backend = NativeTallyBackend(
          configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
          executor: exec,
        );
        await backend.ensureLoaded();

        // Simulate a ledger switch happening right when warmUp returns to idle
        // inside its finally block (before runTallyContractPipeline invokes infer).
        var switched = false;
        backend.onActivity = () {
          if (!switched) {
            switched = true;
            unawaited(backend.clearKvCache());
          }
        };

        final accounts = [
          Account(
            name: 'Expenses:Food',
            status: AccountStatus.open,
            amount: CalculatedAmount(
              calculated: Amount(Decimal.zero, 'CNY'),
              detail: {'CNY': Decimal.zero},
            ),
          ),
          Account(
            name: 'Assets:Cash',
            status: AccountStatus.open,
            amount: CalculatedAmount(
              calculated: Amount(Decimal.zero, 'CNY'),
              detail: {'CNY': Decimal.zero},
            ),
          ),
        ];

        final outcome = await runTallyContractPipeline(
          backend: backend,
          rawText: 'coffee 10',
          accounts: accounts,
          today: DateTime(2026, 12, 26),
          intent: CreateIntent(),
        );

        expect(switched, isTrue);
        expect(outcome.isCancelled, isTrue);
        expect(outcome.mapping, isNull);
        expect(exec.inferCount, 0);
      },
    );

    test(
      'plain cancel() triggered via onActivity during warmUp finally aborts '
      'runTallyContractPipeline before infer',
      () async {
        final exec = _SyncTimerExecutor();
        final backend = NativeTallyBackend(
          configProvider: () => const TallyEngineConfig(modelPath: '/m.gguf'),
          executor: exec,
        );
        await backend.ensureLoaded();

        var cancelled = false;
        backend.onActivity = () {
          if (!cancelled) {
            cancelled = true;
            unawaited(backend.cancel());
          }
        };

        final accounts = [
          Account(
            name: 'Expenses:Food',
            status: AccountStatus.open,
            amount: CalculatedAmount(
              calculated: Amount(Decimal.zero, 'CNY'),
              detail: {'CNY': Decimal.zero},
            ),
          ),
          Account(
            name: 'Assets:Cash',
            status: AccountStatus.open,
            amount: CalculatedAmount(
              calculated: Amount(Decimal.zero, 'CNY'),
              detail: {'CNY': Decimal.zero},
            ),
          ),
        ];

        final outcome = await runTallyContractPipeline(
          backend: backend,
          rawText: 'coffee 10',
          accounts: accounts,
          today: DateTime(2026, 12, 26),
          intent: CreateIntent(),
        );

        expect(cancelled, isTrue);
        expect(outcome.isCancelled, isTrue);
        expect(outcome.mapping, isNull);
        expect(exec.inferCount, 0);
      },
    );

    test(
      'unexpected Worker Isolate exit immediately drops ready state so the '
      'next request cleanly reloads and succeeds',
      () async {
        final (worker, backend) = createManagedWorkerBackend(
          mode: 'crash_on_trigger',
        );

        await backend.ensureLoaded();
        expect(backend.status, TallyBackendStatus.ready);
        final epochBeforeCrash = worker.workerEpoch;

        // Trigger unexpected isolate kill during infer.
        final crashRes = await backend.infer(
          buildRequest('Ledger A', 'CRASH_WORKER'),
        );
        expect(crashRes.cancelled, isTrue);
        expect(worker.workerEpoch, greaterThan(epochBeforeCrash));
        expect(backend.status, TallyBackendStatus.unloaded);

        // Next request must NOT skip load or fail with "Engine is not loaded";
        // it restarts a fresh worker isolate, loads weights, and succeeds!
        final recovered = await backend.infer(
          buildRequest('Ledger A', 'Coffee 20'),
        );
        expect(recovered.cancelled, isFalse);
        expect(recovered.rawOutput, '{"date":"2026-12-26","payee":"星巴克"}');
        expect(backend.status, TallyBackendStatus.ready);
      },
    );

    test(
      'direct IsolateTallyWorkerClient setPrefix/infer cancelled in the '
      'same event-loop turn never executes on the worker',
      () async {
        final worker = IsolateTallyWorkerClient(
          libraryPath: 'echo_prefix',
          apiFactory: _createIsolateFakeApi,
          cancelFlagWriter: _testFakeCancelFlagWriter,
          epochReclaimer: _testNoOpEpochReclaimer,
          ownerEpochAllocator: _testOwnerEpochAllocator,
        );
        addTearDown(() async {
          await worker.unload();
          await worker.dispose();
          expect(worker.hasExited, isTrue);
          expect(worker.ownedCancelFlagCount, 0);
        });

        await worker.load(
          const TallyEngineConfig(modelPath: '/tmp/tally.gguf'),
        );

        // Same-turn cancel with ZERO delay after setPrefix.
        final prefixFuture = worker.setPrefix('SHOULD_NOT_PIN', 'h-cancel');
        unawaited(worker.cancel());
        final pStats = await prefixFuture;
        expect(pStats.cancelled, isTrue);

        // Same-turn cancel with ZERO delay after infer.
        var streamed = false;
        final inferFuture = worker.infer(
          systemPrefix: 'SHOULD_NOT_PIN',
          prefixHash: 'h-cancel',
          userSuffix: 'hello',
          maxTokens: 16,
          onToken: (_) => streamed = true,
        );
        unawaited(worker.cancel());
        final gRes = await inferFuture;
        expect(gRes.cancelled, isTrue);
        expect(gRes.stopReason, TallyStopReason.cancelled);
        expect(streamed, isFalse);
        expect(worker.ownedCancelFlagCount, 0);

        // Confirm neither cancelled call pinned SHOULD_NOT_PIN in the worker.
        final verifyRes = await worker.infer(
          systemPrefix: '',
          prefixHash: '',
          userSuffix: 'check',
          maxTokens: 16,
        );
        expect(verifyRes.text, 'PREFIX=|SUFFIX=check');
      },
    );
  });
}
