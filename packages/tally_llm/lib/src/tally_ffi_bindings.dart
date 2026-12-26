import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'tally_native_types.dart';

/// Expected C-ABI version (`TALLY_BRIDGE_ABI_VERSION` in `tally_bridge.h`).
const int kTallyExpectedAbiVersion = 2;

final class TallyEngineOpaque extends Opaque {}

final class TallyConfigStruct extends Struct {
  external Pointer<Utf8> modelPath;

  @Uint32()
  external int nCtx;

  @Uint32()
  external int nBatch;

  @Uint32()
  external int nUbatch;

  @Int32()
  external int nThreads;

  @Int32()
  external int nThreadsBatch;

  @Int32()
  external int nGpuLayers;

  @Int32()
  external int kvCacheQ8;

  @Int32()
  external int flashAttn;

  @Int32()
  external int useMmap;

  @Int32()
  external int reserved0;

  @Uint64()
  external int minAvailableMemoryBytes;
}

final class TallyPrefixStatsStruct extends Struct {
  @Int32()
  external int promptTokens;

  @Int32()
  external int cacheHit;

  @Int32()
  external int cancelled;

  @Int32()
  external int reserved0;

  @Double()
  external double prefillMs;
}

final class TallyGenerateResultStruct extends Struct {
  external Pointer<Utf8> text;

  @Uint64()
  external int textLen;

  external Pointer<Utf8> backendName;

  @Double()
  external double ttftMs;

  @Double()
  external double prefillMs;

  @Double()
  external double decodeMs;

  @Int32()
  external int promptTokens;

  @Int32()
  external int cachedPrefixTokens;

  @Int32()
  external int generatedTokens;

  @Int32()
  external int cancelled;

  @Int32()
  external int stopReason;

  @Int32()
  external int reserved0;

  @Uint64()
  external int peakRssBytes;
}

typedef _TallyAbiVersionNative = Int32 Function();
typedef _TallyAbiVersionDart = int Function();

typedef _TallyLastErrorCodeNative = Int32 Function();
typedef _TallyLastErrorCodeDart = int Function();

typedef _TallyConfigDefaultNative = TallyConfigStruct Function();
typedef _TallyConfigDefaultDart = TallyConfigStruct Function();

typedef _TallyCancelFlagSetNative = Void Function(
  Pointer<Int32> flag,
  Int32 value,
);
typedef _TallyCancelFlagSetDart = void Function(Pointer<Int32> flag, int value);

typedef _TallyCancelFlagGetNative = Int32 Function(Pointer<Int32> flag);
typedef _TallyCancelFlagGetDart = int Function(Pointer<Int32> flag);

typedef _TallyQueryAvailableMemoryNative = Int32 Function(
  Pointer<Uint64> bytesOut,
);
typedef _TallyQueryAvailableMemoryDart = int Function(Pointer<Uint64> bytesOut);

typedef _TallyAllocOwnerEpochNative = Uint64 Function();
typedef _TallyAllocOwnerEpochDart = int Function();

typedef _TallyEngineCreateNative = Pointer<TallyEngineOpaque> Function(
  Pointer<TallyConfigStruct> cfg,
  Pointer<Pointer<Utf8>> errOut,
);
typedef _TallyEngineCreateDart = Pointer<TallyEngineOpaque> Function(
  Pointer<TallyConfigStruct> cfg,
  Pointer<Pointer<Utf8>> errOut,
);

typedef _TallyEngineCreateWithOwnerNative = Pointer<TallyEngineOpaque> Function(
  Pointer<TallyConfigStruct> cfg,
  Uint64 ownerEpoch,
  Pointer<Pointer<Utf8>> errOut,
);
typedef _TallyEngineCreateWithOwnerDart = Pointer<TallyEngineOpaque> Function(
  Pointer<TallyConfigStruct> cfg,
  int ownerEpoch,
  Pointer<Pointer<Utf8>> errOut,
);

typedef _TallyEngineSetPrefixNative = Int32 Function(
  Pointer<TallyEngineOpaque> handle,
  Pointer<Uint8> systemPrefixUtf8,
  Size systemPrefixLen,
  Pointer<Uint8> prefixHashUtf8,
  Size prefixHashLen,
  Pointer<Int32> cancelFlagPtr,
  Pointer<TallyPrefixStatsStruct> statsOut,
  Pointer<Pointer<Utf8>> errOut,
);
typedef _TallyEngineSetPrefixDart = int Function(
  Pointer<TallyEngineOpaque> handle,
  Pointer<Uint8> systemPrefixUtf8,
  int systemPrefixLen,
  Pointer<Uint8> prefixHashUtf8,
  int prefixHashLen,
  Pointer<Int32> cancelFlagPtr,
  Pointer<TallyPrefixStatsStruct> statsOut,
  Pointer<Pointer<Utf8>> errOut,
);

typedef TallyTokenCallbackNative = Void Function(
  Pointer<Uint8> tokenUtf8,
  Size tokenLen,
  Pointer<Void> user,
);

typedef _TallyEngineGenerateNative = Int32 Function(
  Pointer<TallyEngineOpaque> handle,
  Pointer<Uint8> userSuffixUtf8,
  Size userSuffixLen,
  Pointer<Uint8> gbnfGrammarUtf8,
  Size gbnfGrammarLen,
  Int32 maxTokens,
  Pointer<Int32> cancelFlagPtr,
  Pointer<NativeFunction<TallyTokenCallbackNative>> tokenCb,
  Pointer<Void> userData,
  Pointer<TallyGenerateResultStruct> resultOut,
  Pointer<Pointer<Utf8>> errOut,
);
typedef _TallyEngineGenerateDart = int Function(
  Pointer<TallyEngineOpaque> handle,
  Pointer<Uint8> userSuffixUtf8,
  int userSuffixLen,
  Pointer<Uint8> gbnfGrammarUtf8,
  int gbnfGrammarLen,
  int maxTokens,
  Pointer<Int32> cancelFlagPtr,
  Pointer<NativeFunction<TallyTokenCallbackNative>> tokenCb,
  Pointer<Void> userData,
  Pointer<TallyGenerateResultStruct> resultOut,
  Pointer<Pointer<Utf8>> errOut,
);

typedef _TallyEngineClearKvNative = Void Function(
  Pointer<TallyEngineOpaque> handle,
);
typedef _TallyEngineClearKvDart = void Function(
  Pointer<TallyEngineOpaque> handle,
);

typedef _TallyEngineDestroyNative = Void Function(
  Pointer<TallyEngineOpaque> handle,
);
typedef _TallyEngineDestroyDart = void Function(
  Pointer<TallyEngineOpaque> handle,
);

typedef _TallyEngineBindOwnerEpochNative = Void Function(
  Pointer<TallyEngineOpaque> handle,
  Uint64 ownerEpoch,
);
typedef _TallyEngineBindOwnerEpochDart = void Function(
  Pointer<TallyEngineOpaque> handle,
  int ownerEpoch,
);

typedef _TallyEngineDestroyForEpochNative = Int32 Function(Uint64 ownerEpoch);
typedef _TallyEngineDestroyForEpochDart = int Function(int ownerEpoch);

typedef _TallyActiveEngineCountNative = Int32 Function();
typedef _TallyActiveEngineCountDart = int Function();

typedef _TallyAvailableMemoryBytesNative = Uint64 Function();
typedef _TallyAvailableMemoryBytesDart = int Function();

typedef _TallyRuntimeInfoNative = Pointer<Utf8> Function();
typedef _TallyRuntimeInfoDart = Pointer<Utf8> Function();

typedef _TallyFreeStringNative = Void Function(Pointer<Utf8> str);
typedef _TallyFreeStringDart = void Function(Pointer<Utf8> str);

typedef _TallyResultFreeNative = Void Function(
  Pointer<TallyGenerateResultStruct> result,
);
typedef _TallyResultFreeDart = void Function(
  Pointer<TallyGenerateResultStruct> result,
);

/// High-level abstraction over the native C-ABI bridge, enabling both real
/// `dart:ffi` execution and deterministic pure-Dart fake injection in tests.
abstract interface class TallyNativeApi {
  int abiVersion();
  int lastErrorCode();
  void setCancelFlag(int address, int value);
  int getCancelFlag(int address);
  TallyMemoryQueryResult queryAvailableMemory();
  int availableMemoryBytes();
  TallyRuntimeInfo runtimeInfo();
  TallyEngineConfig defaultConfig();
  int allocOwnerEpoch();
  int createEngine(TallyEngineConfig config, {int ownerEpoch = 0});
  TallyPrefixStats setPrefix(
    int handle,
    String systemPrefix,
    String prefixHash, {
    int cancelFlagAddress = 0,
  });
  TallyGenerationResult generate({
    required int handle,
    required String userSuffix,
    String? gbnfGrammar,
    required int maxTokens,
    required int cancelFlagAddress,
    void Function(String chunk)? onToken,
  });
  void clearKv(int handle);
  void destroyEngine(int handle);
  void bindOwnerEpoch(int handle, int ownerEpoch);
  int destroyEnginesForEpoch(int ownerEpoch);
  int activeEngineCount();
}

/// Opens the platform-specific `tally_llm` dynamic library.
///
/// On unsupported architectures (such as 32-bit `armeabi-v7a` Android where
/// `libtally_llm.so` is intentionally omitted), throws a [TallyNativeException]
/// with [TallyErrorCode.unsupportedPlatform] so callers can gracefully degrade.
DynamicLibrary openTallyDynamicLibrary({String? overridePath}) {
  try {
    if (overridePath != null && overridePath.isNotEmpty) {
      return DynamicLibrary.open(overridePath);
    }
    final envPath = Platform.environment['TALLY_LLM_LIBRARY_PATH'];
    if (envPath != null && envPath.isNotEmpty) {
      return DynamicLibrary.open(envPath);
    }
    if (Platform.isIOS) {
      try {
        return DynamicLibrary.open(
          'tally_llm_native.framework/tally_llm_native',
        );
      } on ArgumentError {
        return DynamicLibrary.process();
      }
    }
    if (Platform.isAndroid) {
      return DynamicLibrary.open('libtally_llm.so');
    }
    if (Platform.isLinux) {
      return DynamicLibrary.open('libtally_llm.so');
    }
    if (Platform.isMacOS) {
      return DynamicLibrary.open('libtally_llm.dylib');
    }
  } on ArgumentError catch (e) {
    throw TallyNativeException(
      TallyErrorCode.unsupportedPlatform,
      'Failed to load native Tally library: $e',
    );
  }
  throw TallyNativeException(
    TallyErrorCode.unsupportedPlatform,
    'Unsupported platform: ${Platform.operatingSystem}',
  );
}

/// Binds only `tally_cancel_flag_set` so the UI isolate can issue an atomic
/// C11 release store to a shared cancellation flag without loading full engine
/// state or writing non-atomically via `Pointer.value`.
void Function(Pointer<Int32>, int) lookupNativeCancelFlagSetter({
  String? libraryPath,
}) {
  final lib = openTallyDynamicLibrary(overridePath: libraryPath);
  try {
    return lib.lookupFunction<_TallyCancelFlagSetNative, _TallyCancelFlagSetDart>(
      'tally_cancel_flag_set',
    );
  } on ArgumentError catch (e) {
    throw TallyNativeException(
      TallyErrorCode.unsupportedPlatform,
      'Missing atomic tally_cancel_flag_set symbol: $e',
    );
  }
}

/// Binds `tally_alloc_owner_epoch` so every parent isolate allocates a
/// process-wide unique non-zero owner epoch from the shared dynamic library.
int Function() lookupNativeOwnerEpochAllocator({String? libraryPath}) {
  final lib = openTallyDynamicLibrary(overridePath: libraryPath);
  try {
    return lib.lookupFunction<
      _TallyAllocOwnerEpochNative,
      _TallyAllocOwnerEpochDart
    >('tally_alloc_owner_epoch');
  } on ArgumentError catch (e) {
    throw TallyNativeException(
      TallyErrorCode.unsupportedPlatform,
      'Missing tally_alloc_owner_epoch symbol: $e',
    );
  }
}

/// Binds `tally_engine_destroy_for_epoch` so the main isolate or a short-lived
/// cleanup isolate can reclaim any native engine + GPU buffers owned by a
/// worker isolate that exited unexpectedly.
int Function(int ownerEpoch) lookupNativeEpochReclaimer({
  String? libraryPath,
}) {
  final lib = openTallyDynamicLibrary(overridePath: libraryPath);
  try {
    return lib.lookupFunction<
      _TallyEngineDestroyForEpochNative,
      _TallyEngineDestroyForEpochDart
    >('tally_engine_destroy_for_epoch');
  } on ArgumentError catch (e) {
    throw TallyNativeException(
      TallyErrorCode.unsupportedPlatform,
      'Missing tally_engine_destroy_for_epoch symbol: $e',
    );
  }
}

/// Real `dart:ffi` implementation bound to `libtally_llm.so` /
/// `tally_llm_native.framework`.
class DynamicLibraryTallyNativeApi implements TallyNativeApi {
  DynamicLibraryTallyNativeApi(
    DynamicLibrary library, {
    this.allocator = calloc,
  }) : _abiVersion = library
          .lookupFunction<_TallyAbiVersionNative, _TallyAbiVersionDart>(
            'tally_abi_version',
          ),
      _lastErrorCode = library
          .lookupFunction<_TallyLastErrorCodeNative, _TallyLastErrorCodeDart>(
            'tally_last_error_code',
          ),
      _configDefault = library
          .lookupFunction<_TallyConfigDefaultNative, _TallyConfigDefaultDart>(
            'tally_config_default',
          ),
      _cancelFlagSet = library
          .lookupFunction<_TallyCancelFlagSetNative, _TallyCancelFlagSetDart>(
            'tally_cancel_flag_set',
          ),
      _cancelFlagGet = library
          .lookupFunction<_TallyCancelFlagGetNative, _TallyCancelFlagGetDart>(
            'tally_cancel_flag_get',
          ),
      _queryAvailableMemory = library
          .lookupFunction<
            _TallyQueryAvailableMemoryNative,
            _TallyQueryAvailableMemoryDart
          >('tally_query_available_memory'),
      _allocOwnerEpoch = library
          .lookupFunction<
            _TallyAllocOwnerEpochNative,
            _TallyAllocOwnerEpochDart
          >('tally_alloc_owner_epoch'),
      _engineCreate = library
          .lookupFunction<_TallyEngineCreateNative, _TallyEngineCreateDart>(
            'tally_engine_create',
          ),
      _engineCreateWithOwner = library
          .lookupFunction<
            _TallyEngineCreateWithOwnerNative,
            _TallyEngineCreateWithOwnerDart
          >('tally_engine_create_with_owner'),
      _engineSetPrefix = library
          .lookupFunction<
            _TallyEngineSetPrefixNative,
            _TallyEngineSetPrefixDart
          >('tally_engine_set_prefix'),
      _engineGenerate = library
          .lookupFunction<_TallyEngineGenerateNative, _TallyEngineGenerateDart>(
            'tally_engine_generate',
          ),
      _engineClearKv = library
          .lookupFunction<_TallyEngineClearKvNative, _TallyEngineClearKvDart>(
            'tally_engine_clear_kv',
          ),
      _engineDestroy = library
          .lookupFunction<_TallyEngineDestroyNative, _TallyEngineDestroyDart>(
            'tally_engine_destroy',
          ),
      _engineBindOwnerEpoch = library
          .lookupFunction<
            _TallyEngineBindOwnerEpochNative,
            _TallyEngineBindOwnerEpochDart
          >('tally_engine_bind_owner_epoch'),
      _engineDestroyForEpoch = library
          .lookupFunction<
            _TallyEngineDestroyForEpochNative,
            _TallyEngineDestroyForEpochDart
          >('tally_engine_destroy_for_epoch'),
      _activeEngineCount = library
          .lookupFunction<
            _TallyActiveEngineCountNative,
            _TallyActiveEngineCountDart
          >('tally_active_engine_count'),
      _availableMemoryBytes = library
          .lookupFunction<
            _TallyAvailableMemoryBytesNative,
            _TallyAvailableMemoryBytesDart
          >('tally_available_memory_bytes'),
      _runtimeInfo = library
          .lookupFunction<_TallyRuntimeInfoNative, _TallyRuntimeInfoDart>(
            'tally_runtime_info',
          ),
      _freeString = library
          .lookupFunction<_TallyFreeStringNative, _TallyFreeStringDart>(
            'tally_free_string',
          ),
      _resultFree = library
          .lookupFunction<_TallyResultFreeNative, _TallyResultFreeDart>(
            'tally_result_free',
          ) {
    final version = _abiVersion();
    if (version != kTallyExpectedAbiVersion) {
      throw TallyNativeException(
        TallyErrorCode.unsupportedPlatform,
        'Incompatible native ABI version: got $version, expected '
        '$kTallyExpectedAbiVersion',
      );
    }
  }

  factory DynamicLibraryTallyNativeApi.open({
    String? libraryPath,
    Allocator allocator = calloc,
  }) => DynamicLibraryTallyNativeApi(
    openTallyDynamicLibrary(overridePath: libraryPath),
    allocator: allocator,
  );

  final Allocator allocator;
  final _TallyAbiVersionDart _abiVersion;
  final _TallyLastErrorCodeDart _lastErrorCode;
  final _TallyConfigDefaultDart _configDefault;
  final _TallyCancelFlagSetDart _cancelFlagSet;
  final _TallyCancelFlagGetDart _cancelFlagGet;
  final _TallyQueryAvailableMemoryDart _queryAvailableMemory;
  final _TallyAllocOwnerEpochDart _allocOwnerEpoch;
  final _TallyEngineCreateDart _engineCreate;
  final _TallyEngineCreateWithOwnerDart _engineCreateWithOwner;
  final _TallyEngineSetPrefixDart _engineSetPrefix;
  final _TallyEngineGenerateDart _engineGenerate;
  final _TallyEngineClearKvDart _engineClearKv;
  final _TallyEngineDestroyDart _engineDestroy;
  final _TallyEngineBindOwnerEpochDart _engineBindOwnerEpoch;
  final _TallyEngineDestroyForEpochDart _engineDestroyForEpoch;
  final _TallyActiveEngineCountDart _activeEngineCount;
  final _TallyAvailableMemoryBytesDart _availableMemoryBytes;
  final _TallyRuntimeInfoDart _runtimeInfo;
  final _TallyFreeStringDart _freeString;
  final _TallyResultFreeDart _resultFree;

  String _consumeError(Pointer<Pointer<Utf8>> errOut, String fallback) {
    final ptr = errOut.value;
    if (ptr == nullptr) return fallback;
    try {
      return ptr.toDartString();
    } on FormatException {
      // Never allow malformed UTF-8 in a diagnostic message to mask the true
      // C error code (e.g. turning retryable modelLoad into internal).
      return fallback;
    } finally {
      _freeString(ptr);
      errOut.value = nullptr;
    }
  }

  (Pointer<Uint8>, int) _allocUtf8Bytes(
    String input,
    String fieldName,
    Arena arena,
  ) {
    if (input.codeUnits.contains(0)) {
      throw TallyNativeException(
        TallyErrorCode.invalidArg,
        '$fieldName must not contain embedded NUL characters',
      );
    }
    final bytes = utf8.encode(input);
    if (bytes.isEmpty) return (nullptr, 0);
    final ptr = arena<Uint8>(bytes.length);
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    return (ptr, bytes.length);
  }

  @override
  int abiVersion() => _abiVersion();

  @override
  int lastErrorCode() => _lastErrorCode();

  @override
  void setCancelFlag(int address, int value) {
    if (address == 0) return;
    _cancelFlagSet(Pointer<Int32>.fromAddress(address), value);
  }

  @override
  int getCancelFlag(int address) {
    if (address == 0) return 0;
    return _cancelFlagGet(Pointer<Int32>.fromAddress(address));
  }

  @override
  TallyMemoryQueryResult queryAvailableMemory() {
    return using((Arena arena) {
      final outPtr = arena<Uint64>();
      outPtr.value = 0;
      final known = _queryAvailableMemory(outPtr) != 0;
      return TallyMemoryQueryResult(known: known, bytes: outPtr.value);
    }, allocator);
  }

  @override
  int availableMemoryBytes() => _availableMemoryBytes();

  @override
  TallyRuntimeInfo runtimeInfo() {
    final ptr = _runtimeInfo();
    if (ptr == nullptr) {
      throw const TallyNativeException(
        TallyErrorCode.internal,
        'tally_runtime_info returned null',
      );
    }
    try {
      return TallyRuntimeInfo.fromJson(ptr.toDartString());
    } on FormatException catch (e) {
      throw TallyNativeException(
        TallyErrorCode.internal,
        'Failed to decode tally_runtime_info JSON: $e',
      );
    } finally {
      _freeString(ptr);
    }
  }

  @override
  TallyEngineConfig defaultConfig() {
    final raw = _configDefault();
    return TallyEngineConfig(
      modelPath: '',
      nCtx: raw.nCtx,
      nBatch: raw.nBatch,
      nUbatch: raw.nUbatch,
      nThreads: raw.nThreads,
      nThreadsBatch: raw.nThreadsBatch,
      nGpuLayers: raw.nGpuLayers,
      kvCacheQ8: raw.kvCacheQ8 != 0,
      flashAttn: raw.flashAttn != 0,
      useMmap: raw.useMmap != 0,
      minAvailableMemoryBytes: raw.minAvailableMemoryBytes,
    );
  }

  @override
  int allocOwnerEpoch() => _allocOwnerEpoch();

  @override
  int createEngine(TallyEngineConfig config, {int ownerEpoch = 0}) {
    if (config.modelPath.codeUnits.contains(0)) {
      throw const TallyNativeException(
        TallyErrorCode.invalidArg,
        'modelPath must not contain embedded NUL characters',
      );
    }
    return using((Arena arena) {
      final cfgPtr = arena<TallyConfigStruct>();
      final pathPtr = config.modelPath.toNativeUtf8(allocator: arena);
      final errOut = arena<Pointer<Utf8>>();
      errOut.value = nullptr;
      cfgPtr.ref
        ..modelPath = pathPtr
        ..nCtx = config.nCtx
        ..nBatch = config.nBatch
        ..nUbatch = config.nUbatch
        ..nThreads = config.nThreads
        ..nThreadsBatch = config.nThreadsBatch
        ..nGpuLayers = config.nGpuLayers
        ..kvCacheQ8 = config.kvCacheQ8 ? 1 : 0
        ..flashAttn = config.flashAttn ? 1 : 0
        ..useMmap = config.useMmap ? 1 : 0
        ..reserved0 = 0
        ..minAvailableMemoryBytes = config.minAvailableMemoryBytes;

      final handle = ownerEpoch != 0
          ? _engineCreateWithOwner(cfgPtr, ownerEpoch, errOut)
          : _engineCreate(cfgPtr, errOut);
      if (handle == nullptr) {
        final code = TallyErrorCode.fromCode(_lastErrorCode());
        final msg = _consumeError(errOut, 'tally_engine_create failed');
        throw TallyNativeException(code, msg);
      }
      _consumeError(errOut, '');
      return handle.address;
    }, allocator);
  }

  @override
  TallyPrefixStats setPrefix(
    int handle,
    String systemPrefix,
    String prefixHash, {
    int cancelFlagAddress = 0,
  }) {
    return using((Arena arena) {
      final (prefixPtr, prefixLen) = _allocUtf8Bytes(
        systemPrefix,
        'systemPrefix',
        arena,
      );
      final (hashPtr, hashLen) = _allocUtf8Bytes(
        prefixHash,
        'prefixHash',
        arena,
      );
      final statsPtr = arena<TallyPrefixStatsStruct>();
      statsPtr.ref
        ..promptTokens = 0
        ..cacheHit = 0
        ..cancelled = 0
        ..reserved0 = 0
        ..prefillMs = 0.0;
      final errOut = arena<Pointer<Utf8>>();
      errOut.value = nullptr;

      final cancelPtr = cancelFlagAddress != 0
          ? Pointer<Int32>.fromAddress(cancelFlagAddress)
          : nullptr;

      final rc = _engineSetPrefix(
        Pointer<TallyEngineOpaque>.fromAddress(handle),
        prefixPtr,
        prefixLen,
        hashPtr,
        hashLen,
        cancelPtr,
        statsPtr,
        errOut,
      );
      if (rc == TallyErrorCode.cancelled.code) {
        _consumeError(errOut, '');
        return TallyPrefixStats(
          promptTokens: statsPtr.ref.promptTokens,
          cacheHit: false,
          prefillMs: statsPtr.ref.prefillMs,
          cancelled: true,
        );
      }
      if (rc != TallyErrorCode.ok.code) {
        final msg = _consumeError(errOut, 'tally_engine_set_prefix failed');
        throw TallyNativeException(TallyErrorCode.fromCode(rc), msg);
      }
      _consumeError(errOut, '');
      return TallyPrefixStats(
        promptTokens: statsPtr.ref.promptTokens,
        cacheHit: statsPtr.ref.cacheHit != 0,
        prefillMs: statsPtr.ref.prefillMs,
        cancelled: statsPtr.ref.cancelled != 0,
      );
    }, allocator);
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
    return using((Arena arena) {
      final (suffixPtr, suffixLen) = _allocUtf8Bytes(
        userSuffix,
        'userSuffix',
        arena,
      );
      Pointer<Uint8> grammarPtr = nullptr;
      var grammarLen = 0;
      if (gbnfGrammar != null && gbnfGrammar.isNotEmpty) {
        final grammarAlloc = _allocUtf8Bytes(gbnfGrammar, 'gbnfGrammar', arena);
        grammarPtr = grammarAlloc.$1;
        grammarLen = grammarAlloc.$2;
      }
      final resultPtr = arena<TallyGenerateResultStruct>();
      // Explicitly null out heap-owned string pointers immediately so even an
      // unzeroed custom allocator (e.g. malloc) can never leave garbage
      // addresses if a subsequent preparation step throws before native call.
      resultPtr.ref
        ..text = nullptr
        ..textLen = 0
        ..backendName = nullptr;
      final errOut = arena<Pointer<Utf8>>();
      errOut.value = nullptr;
      NativeCallable<TallyTokenCallbackNative>? callable;
      var nativeCalled = false;
      try {
        Pointer<NativeFunction<TallyTokenCallbackNative>> cbPtr = nullptr;
        if (onToken != null) {
          callable = NativeCallable<TallyTokenCallbackNative>.isolateLocal((
            Pointer<Uint8> chunkPtr,
            int chunkLen,
            Pointer<Void> _,
          ) {
            if (chunkPtr != nullptr && chunkLen > 0) {
              final text = utf8.decode(
                chunkPtr.asTypedList(chunkLen),
                allowMalformed: true,
              );
              onToken(text);
            }
          });
          cbPtr = callable.nativeFunction;
        }

        final cancelPtr = cancelFlagAddress != 0
            ? Pointer<Int32>.fromAddress(cancelFlagAddress)
            : nullptr;

        nativeCalled = true;
        final rc = _engineGenerate(
          Pointer<TallyEngineOpaque>.fromAddress(handle),
          suffixPtr,
          suffixLen,
          grammarPtr,
          grammarLen,
          maxTokens,
          cancelPtr,
          cbPtr,
          nullptr,
          resultPtr,
          errOut,
        );
        if (rc != TallyErrorCode.ok.code) {
          final msg = _consumeError(errOut, 'tally_engine_generate failed');
          throw TallyNativeException(TallyErrorCode.fromCode(rc), msg);
        }
        _consumeError(errOut, '');

        final textLen = resultPtr.ref.textLen;
        final text = (resultPtr.ref.text != nullptr && textLen > 0)
            ? utf8.decode(
                resultPtr.ref.text.cast<Uint8>().asTypedList(textLen),
                allowMalformed: true,
              )
            : '';
        String backendName = 'cpu';
        if (resultPtr.ref.backendName != nullptr) {
          try {
            backendName = resultPtr.ref.backendName.toDartString();
          } on FormatException {
            backendName = 'cpu';
          }
        }

        return TallyGenerationResult(
          text: text,
          backendName: backendName,
          ttftMs: resultPtr.ref.ttftMs,
          prefillMs: resultPtr.ref.prefillMs,
          decodeMs: resultPtr.ref.decodeMs,
          promptTokens: resultPtr.ref.promptTokens,
          cachedPrefixTokens: resultPtr.ref.cachedPrefixTokens,
          generatedTokens: resultPtr.ref.generatedTokens,
          cancelled: resultPtr.ref.cancelled != 0,
          peakRssBytes: resultPtr.ref.peakRssBytes,
          stopReason: TallyStopReason.fromCode(resultPtr.ref.stopReason),
        );
      } finally {
        callable?.close();
        if (nativeCalled) {
          _resultFree(resultPtr);
        }
      }
    }, allocator);
  }

  @override
  void clearKv(int handle) {
    if (handle == 0) return;
    _engineClearKv(Pointer<TallyEngineOpaque>.fromAddress(handle));
  }

  @override
  void destroyEngine(int handle) {
    if (handle == 0) return;
    _engineDestroy(Pointer<TallyEngineOpaque>.fromAddress(handle));
  }

  @override
  void bindOwnerEpoch(int handle, int ownerEpoch) {
    if (handle == 0) return;
    _engineBindOwnerEpoch(
      Pointer<TallyEngineOpaque>.fromAddress(handle),
      ownerEpoch,
    );
  }

  @override
  int destroyEnginesForEpoch(int ownerEpoch) {
    if (ownerEpoch == 0) return 0;
    return _engineDestroyForEpoch(ownerEpoch);
  }

  @override
  int activeEngineCount() => _activeEngineCount();
}
