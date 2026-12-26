import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tally_llm/tally_llm.dart';

/// Top-level custom factory wrapping the real `DynamicLibraryTallyNativeApi`
/// to verify wrapped factories still bind atomic `tally_cancel_flag_set`
/// without silently falling back to non-atomic writes.
TallyNativeApi _wrappedRealNativeApiFactory(String? libraryPath) =>
    DynamicLibraryTallyNativeApi.open(libraryPath: libraryPath);

/// Counting allocator that optionally throws on the Nth allocation to verify
/// zero leaked native buffers on partial allocation failure.
class _FailingCountingAllocator implements Allocator {
  _FailingCountingAllocator({this.failOnAllocation});

  final int? failOnAllocation;
  int totalAllocations = 0;
  final Set<int> _liveAddresses = {};

  int get liveAllocationCount => _liveAddresses.length;

  @override
  Pointer<T> allocate<T extends NativeType>(int byteCount, {int? alignment}) {
    totalAllocations++;
    if (failOnAllocation != null && totalAllocations == failOnAllocation) {
      throw StateError('Injected OOM on allocation #$totalAllocations');
    }
    final ptr = calloc.allocate<T>(byteCount, alignment: alignment);
    _liveAddresses.add(ptr.address);
    return ptr;
  }

  @override
  void free(Pointer<NativeType> pointer) {
    if (pointer == nullptr) return;
    final removed = _liveAddresses.remove(pointer.address);
    if (!removed) {
      throw StateError('Double free or foreign pointer: ${pointer.address}');
    }
    calloc.free(pointer);
  }
}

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

    test(
      'IsolateTallyWorkerClient refuses non-atomic fallback on real path when '
      'native library is unavailable',
      () async {
        final worker = IsolateTallyWorkerClient(
          libraryPath: '/nonexistent/libtally_llm_missing.so',
          apiFactory: _wrappedRealNativeApiFactory,
        );
        addTearDown(() async {
          await worker.dispose();
          expect(worker.hasExited, isTrue);
          expect(worker.ownedCancelFlagCount, 0);
        });

        await expectLater(
          worker.setPrefix('sys', 'h1'),
          throwsA(
            isA<TallyNativeException>().having(
              (e) => e.code,
              'code',
              TallyErrorCode.unsupportedPlatform,
            ),
          ),
        );
        expect(worker.ownedCancelFlagCount, 0);
      },
    );
  });

  final nativeLibPath = Platform.environment['TALLY_LLM_LIBRARY_PATH'];
  final testGgufPath = Platform.environment['TALLY_TEST_GGUF_PATH'];
  final requireRealGguf =
      Platform.environment['TALLY_REQUIRE_REAL_GGUF'] == '1';

  group(
    'tally_llm real native FFI host integration',
    skip: !requireRealGguf && (nativeLibPath == null || nativeLibPath.isEmpty)
        ? 'Set TALLY_LLM_LIBRARY_PATH to run real native FFI tests'
        : false,
    () {
      test(
        'binds all C-ABI v2 symbols, atomic cancel flag, UTF-8 boundary '
        'modelLoad errors, and leak-free Arena allocations',
        () {
          expect(nativeLibPath, isNotNull);
          expect(File(nativeLibPath!).existsSync(), isTrue);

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

          // 179 ASCII bytes + Chinese '账' + Japanese '円' must preserve
          // TallyErrorCode.modelLoad without UTF-8 truncation FormatException.
          final cjkBoundaryPath = '${'a' * 179}账円.gguf';
          expect(
            () => api.createEngine(
              TallyEngineConfig(
                modelPath: cjkBoundaryPath,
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

          // Inject allocation failure at 2nd/3rd allocation in createEngine,
          // setPrefix, and generate; assert ZERO leaked buffers.
          for (final failAt in const [2, 3]) {
            final allocCreate = _FailingCountingAllocator(
              failOnAllocation: failAt,
            );
            final apiCreate = DynamicLibraryTallyNativeApi.open(
              libraryPath: nativeLibPath,
              allocator: allocCreate,
            );
            expect(
              () => apiCreate.createEngine(
                const TallyEngineConfig(
                  modelPath: '/nonexistent/tally.gguf',
                  minAvailableMemoryBytes: 0,
                ),
              ),
              throwsA(isA<StateError>()),
            );
            expect(allocCreate.liveAllocationCount, 0);

            final allocPrefix = _FailingCountingAllocator(
              failOnAllocation: failAt,
            );
            final apiPrefix = DynamicLibraryTallyNativeApi.open(
              libraryPath: nativeLibPath,
              allocator: allocPrefix,
            );
            expect(
              () => apiPrefix.setPrefix(0, 'SYS:A', 'hash-a'),
              throwsA(isA<StateError>()),
            );
            expect(allocPrefix.liveAllocationCount, 0);

            final allocGen = _FailingCountingAllocator(
              failOnAllocation: failAt,
            );
            final apiGen = DynamicLibraryTallyNativeApi.open(
              libraryPath: nativeLibPath,
              allocator: allocGen,
            );
            expect(
              () => apiGen.generate(
                handle: 0,
                userSuffix: 'U:1',
                gbnfGrammar: 'root ::= "a"',
                maxTokens: 8,
                cancelFlagAddress: 0,
              ),
              throwsA(isA<StateError>()),
            );
            expect(allocGen.liveAllocationCount, 0);
          }

          api.clearKv(0);
          api.destroyEngine(0);
        },
      );

      test(
        'IsolateTallyWorkerClient executes real GGUF prefix, GBNF streaming, '
        'same-turn cancel, wrapped real factory, and clean teardown',
        () async {
          if (requireRealGguf) {
            expect(
              testGgufPath,
              isNotNull,
              reason:
                  'TALLY_REQUIRE_REAL_GGUF=1 requires TALLY_TEST_GGUF_PATH',
            );
            expect(
              File(testGgufPath!).existsSync(),
              isTrue,
              reason: 'TALLY_TEST_GGUF_PATH file must exist',
            );
          }

          // Use custom factory wrapping real DynamicLibraryTallyNativeApi
          // without cancelFlagWriter to verify atomic setter resolution.
          final worker = IsolateTallyWorkerClient(
            libraryPath: nativeLibPath,
            apiFactory: _wrappedRealNativeApiFactory,
          );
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

            // Same-turn immediate cancel without delay aborts setPrefix &
            // infer before dispatching to worker.
            final cancelPrefixFuture = worker.setPrefix('SYS:CANCEL ', 'h-c');
            unawaited(worker.cancel());
            final cancelledPrefix = await cancelPrefixFuture;
            expect(cancelledPrefix.cancelled, isTrue);

            final cancelInferFuture = worker.infer(
              systemPrefix: 'SYS:A ',
              prefixHash: 'hash-a',
              userSuffix: 'U:1',
              gbnfGrammar: 'root ::= "{\\"a\\":1}"',
              maxTokens: 32,
            );
            unawaited(worker.cancel());
            final cancelledInfer = await cancelInferFuture;
            expect(cancelledInfer.cancelled, isTrue);
            expect(cancelledInfer.stopReason, TallyStopReason.cancelled);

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
