import 'dart:ffi';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tally_llm/tally_llm.dart';

class _ColdInferFakeNativeApi implements TallyNativeApi {
  int _nextEpoch = 1;
  String? _pinnedHash;

  @override
  int abiVersion() => kTallyExpectedAbiVersion;

  @override
  int lastErrorCode() => 0;

  @override
  void setCancelFlag(int address, int value) {}

  @override
  int getCancelFlag(int address) => 0;

  @override
  TallyMemoryQueryResult queryAvailableMemory() =>
      const TallyMemoryQueryResult(known: true, bytes: 1024 * 1024 * 1024);

  @override
  int availableMemoryBytes() => 1024 * 1024 * 1024;

  @override
  TallyRuntimeInfo runtimeInfo() => const TallyRuntimeInfo(
    abiVersion: kTallyExpectedAbiVersion,
    backendName: 'cpu',
    archAbi: 'arm64',
    metalSupported: false,
    flashAttnSupported: true,
    kvQ8Supported: true,
    isSimulator: false,
    availableMemoryBytes: 1024 * 1024 * 1024,
    recommendedThreads: 2,
    recommendedThreadsBatch: 4,
    recommendedGpuLayers: 0,
    llamaCppTag: 'b13718',
  );

  @override
  TallyEngineConfig defaultConfig() =>
      const TallyEngineConfig(modelPath: '/tmp/fake.gguf');

  @override
  int allocOwnerEpoch() => _nextEpoch++;

  @override
  int createEngine(TallyEngineConfig config, {int ownerEpoch = 0}) => 1;

  @override
  TallyPrefixStats setPrefix(
    int handle,
    String systemPrefix,
    String prefixHash, {
    int cancelFlagAddress = 0,
  }) {
    if (_pinnedHash == prefixHash) {
      return const TallyPrefixStats(
        promptTokens: 80,
        cacheHit: true,
        prefillMs: 0.0,
      );
    }
    _pinnedHash = prefixHash;
    return const TallyPrefixStats(
      promptTokens: 80,
      cacheHit: false,
      prefillMs: 45.0,
    );
  }

  @override
  TallyGenerationResult generate({
    required int handle,
    required String userSuffix,
    String? gbnfGrammar,
    required int maxTokens,
    int cancelFlagAddress = 0,
    void Function(String token)? onToken,
  }) {
    onToken?.call('{}');
    return const TallyGenerationResult(
      text: '{}',
      backendName: 'cpu',
      ttftMs: 12.0,
      prefillMs: 10.0,
      decodeMs: 25.0,
      promptTokens: 100,
      cachedPrefixTokens: 80,
      generatedTokens: 2,
      cancelled: false,
      peakRssBytes: 1024,
    );
  }

  @override
  void clearKv(int handle) {
    _pinnedHash = null;
  }

  @override
  void destroyEngine(int handle) {
    _pinnedHash = null;
  }

  @override
  void bindOwnerEpoch(int handle, int ownerEpoch) {}

  @override
  int destroyEnginesForEpoch(int ownerEpoch) => 0;

  @override
  int activeEngineCount() => 0;
}

TallyNativeApi _coldInferApiFactory(String? _) => _ColdInferFakeNativeApi();
void _noopCancelWriter(Pointer<Int32> _, int _) {}
int _stubEpochAllocator() => 1;
int _stubEpochReclaimer(int _) => 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MethodChannelTallyStorageBridge', () {
    const channel = MethodChannel('com.zhangaccounting.tally_llm/storage_test');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('picks local GGUF file metadata and handles cancellation', () async {
      var callCount = 0;
      int? observedMaxBytes;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
            expect(call.method, 'pickLocalGgufFile');
            callCount++;
            final args = call.arguments as Map<Object?, Object?>?;
            observedMaxBytes = args?['maxBytes'] as int?;
            if (callCount == 1) {
              return <String, Object?>{
                'path': '/tmp/tally_import.gguf',
                'displayName': 'tally.gguf',
                'isTemporaryCopy': true,
              };
            }
            return null;
          });

      final bridge = MethodChannelTallyStorageBridge(channel: channel);
      final picked = await bridge.pickLocalGgufFile(maxBytes: 284642208);
      expect(observedMaxBytes, 284642208);
      expect(picked, isNotNull);
      expect(picked!.path, '/tmp/tally_import.gguf');
      expect(picked.displayName, 'tally.gguf');
      expect(picked.isTemporaryCopy, isTrue);

      final cancelled = await bridge.pickLocalGgufFile();
      expect(cancelled, isNull);
    });

    test(
      'maps FILE_TOO_LARGE platform errors to TallyStorageException',
      () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
              throw PlatformException(
                code: 'FILE_TOO_LARGE',
                message: 'Selected file exceeds expected size limit',
              );
            });

        final bridge = MethodChannelTallyStorageBridge(channel: channel);
        await expectLater(
          () => bridge.pickLocalGgufFile(maxBytes: 1024),
          throwsA(
            isA<TallyStorageException>().having(
              (e) => e.isFileTooLarge,
              'isFileTooLarge',
              isTrue,
            ),
          ),
        );
      },
    );
  });

  group('IsolateTallyWorkerClient cold infer prefix telemetry merge', () {
    test('merges cold setPrefix prefillMs and clears cachedPrefixTokens on cold infer, preserves hit on warm infer', () async {
      final client = IsolateTallyWorkerClient(
        apiFactory: _coldInferApiFactory,
        cancelFlagWriter: _noopCancelWriter,
        ownerEpochAllocator: _stubEpochAllocator,
        epochReclaimer: _stubEpochReclaimer,
      );
      addTearDown(client.dispose);

      await client.load(const TallyEngineConfig(modelPath: '/tmp/fake.gguf'));

      // Cold infer (skipping warmUp): internal setPrefix misses cache (45ms).
      final cold = await client.infer(
        systemPrefix: 'system prompt',
        prefixHash: 'hash-a',
        userSuffix: 'coffee 16',
        maxTokens: 32,
      );
      expect(cold.cachedPrefixTokens, 0);
      expect(cold.prefillMs, 55.0);
      expect(cold.ttftMs, 57.0);

      // Subsequent infer with same prefix hash hits cache (0ms prefix prefill).
      final warm = await client.infer(
        systemPrefix: 'system prompt',
        prefixHash: 'hash-a',
        userSuffix: 'tea 12',
        maxTokens: 32,
      );
      expect(warm.cachedPrefixTokens, 80);
      expect(warm.prefillMs, 10.0);
      expect(warm.ttftMs, 12.0);
    });
  });
}
