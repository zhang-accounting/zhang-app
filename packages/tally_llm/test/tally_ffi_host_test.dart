import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tally_llm/tally_llm.dart';

/// Top-level custom factory wrapping the real `DynamicLibraryTallyNativeApi`
/// to verify wrapped factories still bind atomic `tally_cancel_flag_set`
/// without silently falling back to non-atomic writes.
TallyNativeApi _wrappedRealNativeApiFactory(String? libraryPath) =>
    DynamicLibraryTallyNativeApi.open(libraryPath: libraryPath);

/// Top-level real native wrapper that kills the worker isolate on a sentinel
/// suffix so we can verify process-level engine reclamation across two real
/// GGUF crash/reload cycles.
TallyNativeApi _crashingRealNativeApiFactory(String? libraryPath) =>
    _CrashingRealNativeApi(
      DynamicLibraryTallyNativeApi.open(libraryPath: libraryPath),
    );

/// Top-level real native wrapper that kills the worker isolate immediately
/// after `tally_engine_create_with_owner` returns, before Dart can confirm or
/// send any reply to the parent isolate.
TallyNativeApi _crashAfterCreateRealNativeApiFactory(String? libraryPath) =>
    _CrashingRealNativeApi(
      DynamicLibraryTallyNativeApi.open(libraryPath: libraryPath),
      crashImmediatelyAfterCreate: true,
    );

/// Runs an independent parent isolate client that queries runtimeInfo and
/// disposes cleanly while another parent isolate holds a live engine.
Future<void> _runSecondParentIsolateClient(String libraryPath) async {
  final clientA = IsolateTallyWorkerClient(libraryPath: libraryPath);
  try {
    final info = await clientA.runtimeInfo();
    if (info.abiVersion != kTallyExpectedAbiVersion) {
      throw StateError('Unexpected ABI version: ${info.abiVersion}');
    }
  } finally {
    await clientA.dispose();
  }
}

/// Top-level launcher so the closure passed to [Isolate.run] captures ONLY
/// [libraryPath] and never captures sibling test locals like `clientB`.
Future<void> _spawnSecondParentIsolateClient(String libraryPath) =>
    Isolate.run<void>(() => _runSecondParentIsolateClient(libraryPath));

/// Runs an independent parent isolate client that passes ONLY an explicit real
/// `epochReclaimer` (omitting `ownerEpochAllocator`) to verify it still draws
/// globally unique epochs from `tally_alloc_owner_epoch()`.
Future<void> _runSecondParentIsolateClientWithReclaimer(
  String libraryPath,
) async {
  final clientA = IsolateTallyWorkerClient(
    libraryPath: libraryPath,
    epochReclaimer: lookupNativeEpochReclaimer(libraryPath: libraryPath),
  );
  try {
    final info = await clientA.runtimeInfo();
    if (info.abiVersion != kTallyExpectedAbiVersion) {
      throw StateError('Unexpected ABI version: ${info.abiVersion}');
    }
  } finally {
    await clientA.dispose();
  }
}

Future<void> _spawnSecondParentIsolateClientWithReclaimer(String libraryPath) =>
    Isolate.run<void>(
      () => _runSecondParentIsolateClientWithReclaimer(libraryPath),
    );

class _CrashingRealNativeApi implements TallyNativeApi {
  _CrashingRealNativeApi(
    this._inner, {
    this.crashImmediatelyAfterCreate = false,
  });

  final DynamicLibraryTallyNativeApi _inner;
  final bool crashImmediatelyAfterCreate;

  @override
  int abiVersion() => _inner.abiVersion();
  @override
  int lastErrorCode() => _inner.lastErrorCode();
  @override
  void setCancelFlag(int address, int value) =>
      _inner.setCancelFlag(address, value);
  @override
  int getCancelFlag(int address) => _inner.getCancelFlag(address);
  @override
  TallyMemoryQueryResult queryAvailableMemory() =>
      _inner.queryAvailableMemory();
  @override
  int availableMemoryBytes() => _inner.availableMemoryBytes();
  @override
  TallyRuntimeInfo runtimeInfo() => _inner.runtimeInfo();
  @override
  TallyEngineConfig defaultConfig() => _inner.defaultConfig();
  @override
  int allocOwnerEpoch() => _inner.allocOwnerEpoch();
  @override
  int createEngine(TallyEngineConfig config, {int ownerEpoch = 0}) {
    final handle = _inner.createEngine(config, ownerEpoch: ownerEpoch);
    if (crashImmediatelyAfterCreate) {
      Isolate.current.kill(priority: Isolate.immediate);
      while (true) {}
    }
    return handle;
  }
  @override
  TallyPrefixStats setPrefix(
    int handle,
    String systemPrefix,
    String prefixHash, {
    int cancelFlagAddress = 0,
  }) => _inner.setPrefix(
    handle,
    systemPrefix,
    prefixHash,
    cancelFlagAddress: cancelFlagAddress,
  );
  @override
  TallyGenerationResult generate({
    required int handle,
    required String userSuffix,
    String? gbnfGrammar,
    required int maxTokens,
    required int cancelFlagAddress,
    void Function(String chunk)? onToken,
  }) {
    if (userSuffix == 'CRASH_REAL_WORKER') {
      Isolate.current.kill(priority: Isolate.immediate);
      while (true) {}
    }
    return _inner.generate(
      handle: handle,
      userSuffix: userSuffix,
      gbnfGrammar: gbnfGrammar,
      maxTokens: maxTokens,
      cancelFlagAddress: cancelFlagAddress,
      onToken: onToken,
    );
  }

  @override
  void clearKv(int handle) => _inner.clearKv(handle);
  @override
  void destroyEngine(int handle) => _inner.destroyEngine(handle);
  @override
  void bindOwnerEpoch(int handle, int ownerEpoch) =>
      _inner.bindOwnerEpoch(handle, ownerEpoch);
  @override
  int destroyEnginesForEpoch(int ownerEpoch) =>
      _inner.destroyEnginesForEpoch(ownerEpoch);
  @override
  int activeEngineCount() => _inner.activeEngineCount();
}

/// Counting allocator that optionally fills every allocated byte with `0xAA`
/// (simulating unzeroed `malloc`) and throws on the Nth allocation to verify
/// zero leaked buffers and zero uninitialized-pointer frees on failure.
class _FailingCountingAllocator implements Allocator {
  _FailingCountingAllocator({
    this.failOnAllocation,
    this.poisonUnzeroed = false,
  });

  final int? failOnAllocation;
  final bool poisonUnzeroed;
  int totalAllocations = 0;
  final Set<int> _liveAddresses = {};

  int get liveAllocationCount => _liveAddresses.length;

  @override
  Pointer<T> allocate<T extends NativeType>(int byteCount, {int? alignment}) {
    totalAllocations++;
    if (failOnAllocation != null && totalAllocations == failOnAllocation) {
      throw StateError('Injected OOM on allocation #$totalAllocations');
    }
    final ptr = malloc.allocate<T>(byteCount, alignment: alignment);
    if (poisonUnzeroed && byteCount > 0) {
      ptr.cast<Uint8>().asTypedList(byteCount).fillRange(0, byteCount, 0xAA);
    } else if (byteCount > 0) {
      ptr.cast<Uint8>().asTypedList(byteCount).fillRange(0, byteCount, 0);
    }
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
    malloc.free(pointer);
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

          // Poisoned unzeroed allocator (0xAA fill) throwing on allocation #4
          // (errOut, AFTER resultPtr has been allocated and BEFORE C runs):
          // must neither crash nor free garbage pointers, and leak 0 buffers.
          final poisonedAlloc = _FailingCountingAllocator(
            failOnAllocation: 4,
            poisonUnzeroed: true,
          );
          final apiPoisoned = DynamicLibraryTallyNativeApi.open(
            libraryPath: nativeLibPath,
            allocator: poisonedAlloc,
          );
          expect(
            () => apiPoisoned.generate(
              handle: 0,
              userSuffix: 'U:1',
              gbnfGrammar: 'root ::= "a"',
              maxTokens: 8,
              cancelFlagAddress: 0,
            ),
            throwsA(isA<StateError>()),
          );
          expect(poisonedAlloc.liveAllocationCount, 0);

          api.clearKv(0);
          api.destroyEngine(0);
          expect(api.destroyEnginesForEpoch(0), -1);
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

      test(
        'unexpected Worker Isolate crash reclaims real GGUF native engine '
        'across two consecutive crash-and-reload rounds with active count '
        'returning to baseline 0',
        () async {
          if (requireRealGguf) {
            expect(testGgufPath, isNotNull);
            expect(File(testGgufPath!).existsSync(), isTrue);
          }
          if (testGgufPath == null || testGgufPath.isEmpty) return;

          final probeApi = DynamicLibraryTallyNativeApi.open(
            libraryPath: nativeLibPath,
          );
          expect(probeApi.activeEngineCount(), 0);

          final worker = IsolateTallyWorkerClient(
            libraryPath: nativeLibPath,
            apiFactory: _crashingRealNativeApiFactory,
          );
          addTearDown(() async {
            await worker.unload();
            await worker.dispose();
            expect(worker.hasExited, isTrue);
            expect(worker.ownedCancelFlagCount, 0);
            expect(probeApi.activeEngineCount(), 0);
          });

          final cfg = TallyEngineConfig(
            modelPath: testGgufPath,
            nCtx: 256,
            nBatch: 64,
            nUbatch: 32,
            nGpuLayers: 0,
            minAvailableMemoryBytes: 0,
          );

          await worker.load(cfg);
          expect(probeApi.activeEngineCount(), 1);

          for (var round = 1; round <= 2; round++) {
            await expectLater(
              worker.infer(
                systemPrefix: '',
                prefixHash: '',
                userSuffix: 'CRASH_REAL_WORKER',
                maxTokens: 8,
              ),
              throwsA(isA<TallyNativeException>()),
              reason: 'round $round crash must fail pending request',
            );

            // Next load MUST wait for background epoch reclamation first so we
            // never hold two live engines simultaneously.
            await worker.load(cfg);
            expect(
              probeApi.activeEngineCount(),
              1,
              reason: 'round $round reload must have exactly 1 live engine',
            );

            final res = await worker.infer(
              systemPrefix: '',
              prefixHash: '',
              userSuffix: 'U:1',
              gbnfGrammar: 'root ::= "{\\"a\\":1}"',
              maxTokens: 32,
            );
            expect(res.cancelled, isFalse);
            expect(res.text, '{"a":1}');
          }

          await worker.unload();
          expect(probeApi.activeEngineCount(), 0);
        },
      );

      test(
        'two independent parent isolates allocate unique native owner epochs '
        'so disposing client A never destroys client B live engine',
        () async {
          if (requireRealGguf) {
            expect(testGgufPath, isNotNull);
            expect(File(testGgufPath!).existsSync(), isTrue);
          }
          if (testGgufPath == null || testGgufPath.isEmpty) return;

          final libPath = nativeLibPath!;
          final probeApi = DynamicLibraryTallyNativeApi.open(
            libraryPath: libPath,
          );
          expect(probeApi.activeEngineCount(), 0);

          final clientB = IsolateTallyWorkerClient(libraryPath: libPath);
          addTearDown(() async {
            await clientB.unload();
            await clientB.dispose();
            expect(clientB.hasExited, isTrue);
            expect(probeApi.activeEngineCount(), 0);
          });

          await clientB.load(
            TallyEngineConfig(
              modelPath: testGgufPath,
              nCtx: 256,
              nBatch: 64,
              nUbatch: 32,
              nGpuLayers: 0,
              minAvailableMemoryBytes: 0,
            ),
          );
          expect(probeApi.activeEngineCount(), 1);

          // Spawn an independent second parent isolate (separate Dart static
          // globals, same shared native dynamic library) that starts a client,
          // queries runtimeInfo, and disposes cleanly.
          await _spawnSecondParentIsolateClient(libPath);

          // Client B's engine MUST still be alive and functional.
          expect(probeApi.activeEngineCount(), 1);
          final res = await clientB.infer(
            systemPrefix: '',
            prefixHash: '',
            userSuffix: 'U:1',
            gbnfGrammar: 'root ::= "{\\"a\\":1}"',
            maxTokens: 32,
          );
          expect(res.cancelled, isFalse);
          expect(res.text, '{"a":1}');

          await clientB.unload();
          expect(probeApi.activeEngineCount(), 0);
        },
      );

      test(
        'two independent parent isolates passing only real epochReclaimer '
        'still allocate unique native epochs and never collide',
        () async {
          if (requireRealGguf) {
            expect(testGgufPath, isNotNull);
            expect(File(testGgufPath!).existsSync(), isTrue);
          }
          if (testGgufPath == null || testGgufPath.isEmpty) return;

          final libPath = nativeLibPath!;
          final probeApi = DynamicLibraryTallyNativeApi.open(
            libraryPath: libPath,
          );
          expect(probeApi.activeEngineCount(), 0);

          final clientB = IsolateTallyWorkerClient(
            libraryPath: libPath,
            epochReclaimer: lookupNativeEpochReclaimer(libraryPath: libPath),
          );
          addTearDown(() async {
            await clientB.unload();
            await clientB.dispose();
            expect(clientB.hasExited, isTrue);
            expect(probeApi.activeEngineCount(), 0);
          });

          await clientB.load(
            TallyEngineConfig(
              modelPath: testGgufPath,
              nCtx: 256,
              nBatch: 64,
              nUbatch: 32,
              nGpuLayers: 0,
              minAvailableMemoryBytes: 0,
            ),
          );
          expect(probeApi.activeEngineCount(), 1);

          await _spawnSecondParentIsolateClientWithReclaimer(libPath);

          expect(probeApi.activeEngineCount(), 1);
          final res = await clientB.infer(
            systemPrefix: '',
            prefixHash: '',
            userSuffix: 'U:1',
            gbnfGrammar: 'root ::= "{\\"a\\":1}"',
            maxTokens: 32,
          );
          expect(res.cancelled, isFalse);
          expect(res.text, '{"a":1}');

          await clientB.unload();
          expect(probeApi.activeEngineCount(), 0);
        },
      );

      test(
        'crash immediately after tally_engine_create_with_owner returns still '
        'reclaims engine cleanly back to baseline 0',
        () async {
          if (requireRealGguf) {
            expect(testGgufPath, isNotNull);
            expect(File(testGgufPath!).existsSync(), isTrue);
          }
          if (testGgufPath == null || testGgufPath.isEmpty) return;

          final libPath = nativeLibPath!;
          final probeApi = DynamicLibraryTallyNativeApi.open(
            libraryPath: libPath,
          );
          expect(probeApi.activeEngineCount(), 0);

          final worker = IsolateTallyWorkerClient(
            libraryPath: libPath,
            apiFactory: _crashAfterCreateRealNativeApiFactory,
          );
          addTearDown(() async {
            await worker.dispose();
            expect(worker.hasExited, isTrue);
            expect(probeApi.activeEngineCount(), 0);
          });

          await expectLater(
            worker.load(
              TallyEngineConfig(
                modelPath: testGgufPath,
                nCtx: 256,
                nBatch: 64,
                nUbatch: 32,
                nGpuLayers: 0,
                minAvailableMemoryBytes: 0,
              ),
            ),
            throwsA(isA<TallyNativeException>()),
          );

          // Wait for background epoch reclamation to finish cleanly.
          await worker.runtimeInfo();
          expect(worker.pendingReclaimCount, 0);
          expect(probeApi.activeEngineCount(), 0);
        },
      );

      test(
        'explicit real cancelFlagWriter still reclaims crashed engine, and '
        'failed reclamation refuses reload until retry succeeds',
        () async {
          if (requireRealGguf) {
            expect(testGgufPath, isNotNull);
            expect(File(testGgufPath!).existsSync(), isTrue);
          }
          if (testGgufPath == null || testGgufPath.isEmpty) return;

          final libPath = nativeLibPath!;
          final probeApi = DynamicLibraryTallyNativeApi.open(
            libraryPath: libPath,
          );
          expect(probeApi.activeEngineCount(), 0);

          final cfg = TallyEngineConfig(
            modelPath: testGgufPath,
            nCtx: 256,
            nBatch: 64,
            nUbatch: 32,
            nGpuLayers: 0,
            minAvailableMemoryBytes: 0,
          );

          // Part 1: Explicit real atomic cancelFlagWriter without custom
          // epochReclaimer MUST still reclaim on crash.
          final realWriterWorker = IsolateTallyWorkerClient(
            libraryPath: libPath,
            apiFactory: _crashingRealNativeApiFactory,
            cancelFlagWriter: lookupNativeCancelFlagSetter(
              libraryPath: libPath,
            ),
          );
          addTearDown(() async {
            await realWriterWorker.unload();
            await realWriterWorker.dispose();
            expect(realWriterWorker.hasExited, isTrue);
          });

          await realWriterWorker.load(cfg);
          expect(probeApi.activeEngineCount(), 1);
          await expectLater(
            realWriterWorker.infer(
              systemPrefix: '',
              prefixHash: '',
              userSuffix: 'CRASH_REAL_WORKER',
              maxTokens: 8,
            ),
            throwsA(isA<TallyNativeException>()),
          );
          await realWriterWorker.load(cfg);
          expect(probeApi.activeEngineCount(), 1);
          await realWriterWorker.unload();
          expect(probeApi.activeEngineCount(), 0);

          // Part 2: Inject failing reclaimer -> reload MUST be refused until
          // retry succeeds.
          var allowReclaim = false;
          final realReclaimer = lookupNativeEpochReclaimer(
            libraryPath: libPath,
          );
          final realEpochAlloc = lookupNativeOwnerEpochAllocator(
            libraryPath: libPath,
          );
          final gatedWorker = IsolateTallyWorkerClient(
            libraryPath: libPath,
            apiFactory: _crashingRealNativeApiFactory,
            ownerEpochAllocator: realEpochAlloc,
            epochReclaimer: (int epoch) {
              if (!allowReclaim) {
                return -1;
              }
              return realReclaimer(epoch);
            },
          );
          addTearDown(() async {
            allowReclaim = true;
            await gatedWorker.unload();
            await gatedWorker.dispose();
            expect(gatedWorker.hasExited, isTrue);
            expect(probeApi.activeEngineCount(), 0);
          });

          await gatedWorker.load(cfg);
          expect(probeApi.activeEngineCount(), 1);

          await expectLater(
            gatedWorker.infer(
              systemPrefix: '',
              prefixHash: '',
              userSuffix: 'CRASH_REAL_WORKER',
              maxTokens: 8,
            ),
            throwsA(isA<TallyNativeException>()),
          );

          // Wait briefly for the failed exit drain attempt to settle.
          final sw = Stopwatch()..start();
          while (!gatedWorker.hasExited && sw.elapsedMilliseconds < 2000) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(gatedWorker.pendingReclaimCount, 1);
          expect(probeApi.activeEngineCount(), 1);

          // Reload MUST fail while reclamation keeps failing (never 2 engines).
          await expectLater(
            gatedWorker.load(cfg),
            throwsA(
              isA<TallyNativeException>().having(
                (e) => e.code,
                'code',
                TallyErrorCode.internal,
              ),
            ),
          );
          expect(gatedWorker.pendingReclaimCount, 1);
          expect(probeApi.activeEngineCount(), 1);

          // Once reclamation succeeds on retry, reload proceeds cleanly with 1
          // live engine.
          allowReclaim = true;
          await gatedWorker.load(cfg);
          expect(gatedWorker.pendingReclaimCount, 0);
          expect(probeApi.activeEngineCount(), 1);

          await gatedWorker.unload();
          expect(probeApi.activeEngineCount(), 0);
        },
      );
    },
  );
}
