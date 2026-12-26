import 'dart:async';
import 'dart:ffi';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tally_llm/tally_llm.dart';
import 'package:zhang_app/features/tally/tally.dart';

/// Top-level fake native API factory that runs inside a real background
/// `Isolate` to exercise `IsolateTallyWorkerClient`, native `Pointer<Int32>`
/// atomic cancellation flags, streaming token ports, and lifecycle isolation.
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
  int availableMemoryBytes() =>
      mode == 'low_mem' ? 200 * 1024 * 1024 : 2 * 1024 * 1024 * 1024;

  @override
  TallyRuntimeInfo runtimeInfo() {
    if (mode == 'unsupported') {
      throw const TallyNativeException(
        TallyErrorCode.unsupportedPlatform,
        'libtally_llm.so unavailable on armeabi-v7a',
      );
    }
    return TallyRuntimeInfo(
      abiVersion: kTallyExpectedAbiVersion,
      backendName: 'metal',
      archAbi: 'arm64-v8a',
      metalSupported: true,
      flashAttnSupported: true,
      kvQ8Supported: true,
      isSimulator: false,
      availableMemoryBytes: availableMemoryBytes(),
      recommendedThreads: 2,
      recommendedThreadsBatch: 4,
      recommendedGpuLayers: 99,
      llamaCppTag: 'b13718',
    );
  }

  @override
  TallyEngineConfig defaultConfig() => const TallyEngineConfig(modelPath: '');

  @override
  int createEngine(TallyEngineConfig config) {
    if (mode == 'unsupported') {
      throw const TallyNativeException(
        TallyErrorCode.unsupportedPlatform,
        'Unsupported ABI',
      );
    }
    if (config.minAvailableMemoryBytes > availableMemoryBytes()) {
      throw const TallyNativeException(
        TallyErrorCode.insufficientMemory,
        'Insufficient available memory',
      );
    }
    final handle = _nextHandle++;
    _engines[handle] = _FakeEngineState();
    return handle;
  }

  @override
  TallyPrefixStats setPrefix(
    int handle,
    String systemPrefix,
    String prefixHash,
  ) {
    final engine = _engines[handle]!;
    if (engine.prefixHash == prefixHash && engine.nKeep > 0) {
      return TallyPrefixStats(
        promptTokens: engine.nKeep,
        cacheHit: true,
        prefillMs: 0.0,
      );
    }
    engine.prefixHash = prefixHash;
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
    final cancelPtr = cancelFlagAddress != 0
        ? Pointer<Int32>.fromAddress(cancelFlagAddress)
        : null;

    final chunks = mode == 'slow_cancel'
        ? List<String>.generate(200, (i) => 'tok$i ')
        : const <String>['{"date":"2026-12-26",', '"payee":"星巴克"}'];

    final out = StringBuffer();
    var generated = 0;
    var cancelled = false;

    for (final chunk in chunks) {
      if (cancelPtr != null && cancelPtr.value != 0) {
        cancelled = true;
        break;
      }
      if (mode == 'slow_cancel') {
        // Busy-wait briefly (~10ms) inside the background isolate while
        // polling the shared native atomic cancel flag.
        final sw = Stopwatch()..start();
        while (sw.elapsedMilliseconds < 10) {
          if (cancelPtr != null && cancelPtr.value != 0) {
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
    );
  }

  @override
  void clearKv(int handle) {
    final engine = _engines[handle];
    if (engine != null) {
      engine.prefixHash = null;
      engine.nKeep = 0;
    }
  }

  @override
  void destroyEngine(int handle) {
    _engines.remove(handle);
  }
}

class _FakeEngineState {
  String? prefixHash;
  int nKeep = 0;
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

  group('NativeTallyBackend with real background Worker Isolate', () {
    test(
      'warmUp pins prefix idempotently, infer streams tokens with telemetry, '
      'clearKvCache evicts prefix, and unload releases engine',
      () async {
        final backend = NativeTallyBackend(
          configProvider: () =>
              const TallyEngineConfig(modelPath: '/tmp/tally.gguf'),
          executor: IsolateTallyWorkerClient(
            libraryPath: 'normal',
            apiFactory: _createIsolateFakeApi,
          ),
        );
        addTearDown(backend.dispose);

        expect(backend.status, TallyBackendStatus.unloaded);

        final info = await backend.probeRuntimeInfo();
        expect(info.backendName, 'metal');
        expect(info.metalSupported, isTrue);
        expect(info.recommendedGpuLayers, 99);
        expect(backend.capabilities.backendName, 'metal');

        // First warmUp prefills system prompt.
        final w1 = await backend.warmUp(
          '<|im_start|>system\nLedger A<|im_end|>\n',
        );
        expect(backend.status, TallyBackendStatus.ready);
        expect(w1.cacheHit, isFalse);
        expect(w1.promptTokens, greaterThan(0));

        // Second warmUp with identical prefix hits cache with zero latency.
        final w2 = await backend.warmUp(
          '<|im_start|>system\nLedger A<|im_end|>\n',
        );
        expect(w2.cacheHit, isTrue);
        expect(w2.latencyMs, 0.0);

        // Infer streams tokens and reports prefix cache hit + telemetry.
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

        // Switching ledger profiles clears KV cache so next warmUp re-prefills.
        await backend.clearKvCache();
        expect(backend.pinnedPrefixHash, isNull);
        final w3 = await backend.warmUp(
          '<|im_start|>system\nLedger A<|im_end|>\n',
        );
        expect(w3.cacheHit, isFalse);

        // Unload releases engine and transitions to unloaded; reload works.
        await backend.unload();
        expect(backend.status, TallyBackendStatus.unloaded);
        final res2 = await backend.infer(req);
        expect(res2.cancelled, isFalse);
        expect(backend.status, TallyBackendStatus.ready);
      },
    );

    test(
      'cancel interrupts in-flight generation inside background Worker Isolate '
      'via native atomic cancel flag',
      () async {
        final backend = NativeTallyBackend(
          configProvider: () =>
              const TallyEngineConfig(modelPath: '/tmp/tally.gguf'),
          executor: IsolateTallyWorkerClient(
            libraryPath: 'slow_cancel',
            apiFactory: _createIsolateFakeApi,
          ),
        );
        addTearDown(backend.dispose);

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

    test('unsupported platform trips persistent circuit breaker and recovers '
        'only after resetCircuitBreaker()', () async {
      final store = InMemoryTallyCircuitBreakerStore();
      final backend = NativeTallyBackend(
        configProvider: () =>
            const TallyEngineConfig(modelPath: '/tmp/tally.gguf'),
        executor: IsolateTallyWorkerClient(
          libraryPath: 'unsupported',
          apiFactory: _createIsolateFakeApi,
        ),
        circuitBreakerStore: store,
      );
      addTearDown(backend.dispose);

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

      // Subsequent calls fail fast with circuitBroken without hitting FFI.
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

    test('insufficient available memory (< 450 MiB) rejects load gracefully '
        'without permanently tripping circuit breaker', () async {
      final backend = NativeTallyBackend(
        configProvider: () =>
            const TallyEngineConfig(modelPath: '/tmp/tally.gguf'),
        executor: IsolateTallyWorkerClient(
          libraryPath: 'low_mem',
          apiFactory: _createIsolateFakeApi,
        ),
      );
      addTearDown(backend.dispose);

      await expectLater(
        backend.ensureLoaded(),
        throwsA(
          isA<TallyNativeException>().having(
            (e) => e.code,
            'code',
            TallyErrorCode.insufficientMemory,
          ),
        ),
      );
      expect(backend.isCircuitBroken, isFalse);
      expect(backend.status, TallyBackendStatus.unloaded);
    });
  });

  group('TallyLifecycleController', () {
    test('unloads 15s after entering paused/detached background state', () {
      fakeAsync((async) {
        final fake = FakeTallyBackend();
        fake.warmUp('sys');
        async.flushMicrotasks();
        expect(fake.status, TallyBackendStatus.ready);

        final controller = TallyLifecycleController(backend: fake);
        controller.didChangeAppLifecycleState(AppLifecycleState.paused);
        expect(controller.hasPendingBackgroundUnload, isTrue);

        async.elapse(const Duration(seconds: 14));
        expect(fake.unloadCount, 0);
        expect(fake.status, TallyBackendStatus.ready);

        async.elapse(const Duration(seconds: 1));
        expect(fake.unloadCount, 1);
        expect(fake.status, TallyBackendStatus.unloaded);

        controller.dispose();
      });
    });

    test('cancels 15s background unload timer when resumed in time', () {
      fakeAsync((async) {
        final fake = FakeTallyBackend();
        fake.warmUp('sys');
        async.flushMicrotasks();

        final controller = TallyLifecycleController(backend: fake);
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
    });

    test('unloads immediately on didHaveMemoryPressure', () {
      fakeAsync((async) {
        final fake = FakeTallyBackend();
        fake.warmUp('sys');
        async.flushMicrotasks();

        final controller = TallyLifecycleController(backend: fake);
        controller.didHaveMemoryPressure();
        async.flushMicrotasks();

        expect(fake.unloadCount, 1);
        expect(fake.status, TallyBackendStatus.unloaded);
        controller.dispose();
      });
    });

    test('unloads after 90s idle and resets timer on new activity', () {
      fakeAsync((async) {
        final fake = FakeTallyBackend();
        fake.warmUp('sys');
        async.flushMicrotasks();

        final controller = TallyLifecycleController(backend: fake);
        controller.recordActivity();

        async.elapse(const Duration(seconds: 60));
        expect(fake.unloadCount, 0);

        // Activity at t=60s pushes idle deadline to t=150s.
        controller.recordActivity();
        async.elapse(const Duration(seconds: 89));
        expect(fake.unloadCount, 0);

        async.elapse(const Duration(seconds: 1));
        expect(fake.unloadCount, 1);
        expect(fake.status, TallyBackendStatus.unloaded);

        controller.dispose();
      });
    });

    test('clears KV cache immediately on ledger profile switch', () async {
      final fake = FakeTallyBackend();
      await fake.warmUp('Ledger A system prompt');
      expect(fake.lastWarmedPrefix, isNotNull);

      final controller = TallyLifecycleController(backend: fake);
      await controller.onLedgerProfileChanged();

      expect(fake.clearKvCacheCount, 1);
      expect(fake.lastWarmedPrefix, isNull);
      controller.dispose();
    });
  });
}
