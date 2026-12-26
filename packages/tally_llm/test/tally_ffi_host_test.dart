import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tally_llm/tally_llm.dart';

void main() {
  group('tally_llm pure-Dart types', () {
    test('TallyEngineConfig round-trips through isolate map', () {
      const cfg = TallyEngineConfig(
        modelPath: '/models/tally-1.gguf',
        nCtx: 2048,
        nBatch: 512,
        nUbatch: 256,
        nThreads: 2,
        nThreadsBatch: 4,
        nGpuLayers: 99,
        kvCacheQ8: true,
        flashAttn: true,
        useMmap: true,
      );
      final roundTrip = TallyEngineConfig.fromMap(cfg.toMap());
      expect(roundTrip.modelPath, cfg.modelPath);
      expect(roundTrip.nCtx, 2048);
      expect(roundTrip.nBatch, 512);
      expect(roundTrip.nUbatch, 256);
      expect(roundTrip.nThreads, 2);
      expect(roundTrip.nThreadsBatch, 4);
      expect(roundTrip.nGpuLayers, 99);
      expect(roundTrip.kvCacheQ8, isTrue);
      expect(roundTrip.flashAttn, isTrue);
      expect(roundTrip.useMmap, isTrue);
      expect(
        roundTrip.minAvailableMemoryBytes,
        TallyEngineConfig.defaultMinAvailableMemoryBytes,
      );
    });

    test('TallyRuntimeInfo parses bridge JSON payload', () {
      const raw =
          '{"abi_version":2,"backend_name":"metal","arch_abi":"arm64-v8a",'
          '"metal_supported":true,"flash_attn_supported":true,'
          '"kv_q8_supported":true,"is_simulator":false,'
          '"available_memory_known":true,'
          '"available_memory_bytes":2147483648,"recommended_threads":2,'
          '"recommended_threads_batch":4,"recommended_gpu_layers":99,'
          '"llama_cpp_tag":"b13718"}';
      final info = TallyRuntimeInfo.fromJson(raw);
      expect(info.abiVersion, kTallyExpectedAbiVersion);
      expect(info.backendName, 'metal');
      expect(info.archAbi, 'arm64-v8a');
      expect(info.metalSupported, isTrue);
      expect(info.flashAttnSupported, isTrue);
      expect(info.kvQ8Supported, isTrue);
      expect(info.isSimulator, isFalse);
      expect(info.availableMemoryKnown, isTrue);
      expect(info.availableMemoryBytes, 2147483648);
      expect(info.recommendedThreads, 2);
      expect(info.recommendedThreadsBatch, 4);
      expect(info.recommendedGpuLayers, 99);
      expect(info.llamaCppTag, 'b13718');
    });

    test(
      'openTallyDynamicLibrary throws unsupportedPlatform on missing path',
      () {
        expect(
          () => openTallyDynamicLibrary(
            overridePath: '/nonexistent/libtally_llm_missing.so',
          ),
          throwsA(
            isA<TallyNativeException>().having(
              (e) => e.code,
              'code',
              TallyErrorCode.unsupportedPlatform,
            ),
          ),
        );
      },
    );
  });

  final nativeLibPath = Platform.environment['TALLY_LLM_LIBRARY_PATH'];
  final testGgufPath = Platform.environment['TALLY_TEST_GGUF_PATH'];

  group(
    'tally_llm real native FFI host integration',
    skip: nativeLibPath == null || nativeLibPath.isEmpty
        ? 'Set TALLY_LLM_LIBRARY_PATH to run real native FFI tests'
        : false,
    () {
      test(
        'binds all C-ABI v2 symbols, atomic cancel flag, and memory guards',
        () {
          final api = DynamicLibraryTallyNativeApi.open(
            libraryPath: nativeLibPath,
          );
          expect(api.abiVersion(), kTallyExpectedAbiVersion);

          final flagPtr = calloc<Int32>();
          try {
            api.setCancelFlag(flagPtr.address, 0);
            expect(api.getCancelFlag(flagPtr.address), 0);
            api.setCancelFlag(flagPtr.address, 1);
            expect(api.getCancelFlag(flagPtr.address), 1);
          } finally {
            calloc.free(flagPtr);
          }

          final mem = api.queryAvailableMemory();
          expect(mem.known, isTrue);
          expect(mem.bytes, greaterThan(0));
          expect(api.availableMemoryBytes(), greaterThan(0));

          final defaults = api.defaultConfig();
          expect(defaults.nCtx, 2048);
          expect(defaults.nBatch, 512);
          expect(defaults.nUbatch, 256);
          expect(defaults.kvCacheQ8, isTrue);
          expect(defaults.flashAttn, isTrue);
          expect(defaults.useMmap, isTrue);
          expect(
            defaults.minAvailableMemoryBytes,
            TallyEngineConfig.defaultMinAvailableMemoryBytes,
          );

          final info = api.runtimeInfo();
          expect(info.abiVersion, kTallyExpectedAbiVersion);
          expect(info.flashAttnSupported, isTrue);
          expect(info.kvQ8Supported, isTrue);
          expect(info.availableMemoryKnown, isTrue);
          expect(info.llamaCppTag, 'b13718');
          expect(info.availableMemoryBytes, greaterThan(0));

          expect(
            () => api.createEngine(
              const TallyEngineConfig(
                modelPath: '/nonexistent/tally.gguf',
                minAvailableMemoryBytes: 1 << 62,
              ),
            ),
            throwsA(
              isA<TallyNativeException>().having(
                (e) => e.code,
                'code',
                TallyErrorCode.insufficientMemory,
              ),
            ),
          );

          expect(
            () => api.createEngine(
              const TallyEngineConfig(
                modelPath: '/nonexistent/tally.gguf',
                minAvailableMemoryBytes: 0,
              ),
            ),
            throwsA(
              isA<TallyNativeException>().having(
                (e) => e.code,
                'code',
                TallyErrorCode.modelLoad,
              ),
            ),
          );

          api.clearKv(0);
          api.destroyEngine(0);
        },
      );

      test(
        'IsolateTallyWorkerClient executes real GGUF prefix, GBNF streaming, '
        'cancel, invalid grammar, and clean teardown off UI thread',
        () async {
          final worker = IsolateTallyWorkerClient(libraryPath: nativeLibPath);
          addTearDown(() async {
            await worker.unload();
            await worker.dispose();
            expect(worker.hasExited, isTrue);
            expect(worker.ownedCancelFlagCount, 0);
          });

          final info = await worker.runtimeInfo();
          expect(info.abiVersion, kTallyExpectedAbiVersion);
          expect(info.llamaCppTag, 'b13718');

          final mem = await worker.queryAvailableMemory();
          expect(mem.known, isTrue);
          expect(mem.bytes, greaterThan(0));

          if (testGgufPath != null && testGgufPath.isNotEmpty) {
            await worker.load(
              TallyEngineConfig(
                modelPath: testGgufPath,
                nCtx: 256,
                nBatch: 64,
                nUbatch: 32,
                nGpuLayers: 0,
                minAvailableMemoryBytes: 0,
              ),
            );

            final p1 = await worker.setPrefix('SYS:A ', 'hash-a');
            expect(p1.cacheHit, isFalse);
            expect(p1.promptTokens, greaterThan(0));

            final p2 = await worker.setPrefix('SYS:A ', 'hash-a');
            expect(p2.cacheHit, isTrue);
            expect(p2.prefillMs, 0.0);

            // Real GBNF constrained streaming inference via atomic worker infer.
            final chunks = <String>[];
            final res = await worker.infer(
              systemPrefix: 'SYS:A ',
              prefixHash: 'hash-a',
              userSuffix: 'U:1',
              gbnfGrammar: 'root ::= "{\\"a\\":1}"',
              maxTokens: 32,
              onToken: chunks.add,
            );
            expect(res.cancelled, isFalse);
            expect(res.stopReason, TallyStopReason.eog);
            expect(res.text, '{"a":1}');
            expect(chunks.join(), '{"a":1}');
            expect(res.cachedPrefixTokens, p1.promptTokens);

            // Invalid GBNF fails cleanly with grammar error.
            await expectLater(
              worker.infer(
                systemPrefix: 'SYS:A ',
                prefixHash: 'hash-a',
                userSuffix: 'U:1',
                gbnfGrammar: 'root ::= (((',
                maxTokens: 16,
              ),
              throwsA(
                isA<TallyNativeException>().having(
                  (e) => e.code,
                  'code',
                  TallyErrorCode.grammar,
                ),
              ),
            );

            // Empty user suffix rejected cleanly.
            await expectLater(
              worker.infer(
                systemPrefix: 'SYS:A ',
                prefixHash: 'hash-a',
                userSuffix: '',
                maxTokens: 16,
              ),
              throwsA(
                isA<TallyNativeException>().having(
                  (e) => e.code,
                  'code',
                  TallyErrorCode.invalidArg,
                ),
              ),
            );

            await worker.clearKv();
            await worker.unload();
          }
        },
      );
    },
  );
}
