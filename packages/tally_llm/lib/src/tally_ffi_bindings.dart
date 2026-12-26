import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'tally_native_types.dart';

/// Expected C-ABI version (`TALLY_BRIDGE_ABI_VERSION` in `tally_bridge.h`).
const int kTallyExpectedAbiVersion = 1;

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

  @Double()
  external double prefillMs;
}

final class TallyGenerateResultStruct extends Struct {
  external Pointer<Utf8> text;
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

  @Uint64()
  external int peakRssBytes;
}

typedef _TallyAbiVersionNative = Int32 Function();
typedef _TallyAbiVersionDart = int Function();

typedef _TallyLastErrorCodeNative = Int32 Function();
typedef _TallyLastErrorCodeDart = int Function();

typedef _TallyConfigDefaultNative = TallyConfigStruct Function();
typedef _TallyConfigDefaultDart = TallyConfigStruct Function();

typedef _TallyEngineCreateNative = Pointer<TallyEngineOpaque> Function(
  Pointer<TallyConfigStruct> cfg,
  Pointer<Pointer<Utf8>> errOut,
);
typedef _TallyEngineCreateDart = Pointer<TallyEngineOpaque> Function(
  Pointer<TallyConfigStruct> cfg,
  Pointer<Pointer<Utf8>> errOut,
);

typedef _TallyEngineSetPrefixNative = Int32 Function(
  Pointer<TallyEngineOpaque> handle,
  Pointer<Utf8> systemPrefixUtf8,
  Pointer<Utf8> prefixHashUtf8,
  Pointer<TallyPrefixStatsStruct> statsOut,
  Pointer<Pointer<Utf8>> errOut,
);
typedef _TallyEngineSetPrefixDart = int Function(
  Pointer<TallyEngineOpaque> handle,
  Pointer<Utf8> systemPrefixUtf8,
  Pointer<Utf8> prefixHashUtf8,
  Pointer<TallyPrefixStatsStruct> statsOut,
  Pointer<Pointer<Utf8>> errOut,
);

typedef TallyTokenCallbackNative = Void Function(
  Pointer<Utf8> tokenUtf8,
  Pointer<Void> userData,
);

typedef _TallyEngineGenerateNative = Int32 Function(
  Pointer<TallyEngineOpaque> handle,
  Pointer<Utf8> userSuffixUtf8,
  Pointer<Utf8> gbnfGrammarUtf8,
  Int32 maxTokens,
  Pointer<Int32> cancelFlagPtr,
  Pointer<NativeFunction<TallyTokenCallbackNative>> tokenCb,
  Pointer<Void> userData,
  Pointer<TallyGenerateResultStruct> resultOut,
  Pointer<Pointer<Utf8>> errOut,
);
typedef _TallyEngineGenerateDart = int Function(
  Pointer<TallyEngineOpaque> handle,
  Pointer<Utf8> userSuffixUtf8,
  Pointer<Utf8> gbnfGrammarUtf8,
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
  int availableMemoryBytes();
  TallyRuntimeInfo runtimeInfo();
  TallyEngineConfig defaultConfig();
  int createEngine(TallyEngineConfig config);
  TallyPrefixStats setPrefix(
    int handle,
    String systemPrefix,
    String prefixHash,
  );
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

/// Real `dart:ffi` implementation bound to `libtally_llm.so` /
/// `tally_llm_native.framework`.
class DynamicLibraryTallyNativeApi implements TallyNativeApi {
  DynamicLibraryTallyNativeApi(DynamicLibrary library)
    : _abiVersion = library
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
      _engineCreate = library
          .lookupFunction<_TallyEngineCreateNative, _TallyEngineCreateDart>(
            'tally_engine_create',
          ),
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

  factory DynamicLibraryTallyNativeApi.open({String? libraryPath}) =>
      DynamicLibraryTallyNativeApi(
        openTallyDynamicLibrary(overridePath: libraryPath),
      );

  final _TallyAbiVersionDart _abiVersion;
  final _TallyLastErrorCodeDart _lastErrorCode;
  final _TallyConfigDefaultDart _configDefault;
  final _TallyEngineCreateDart _engineCreate;
  final _TallyEngineSetPrefixDart _engineSetPrefix;
  final _TallyEngineGenerateDart _engineGenerate;
  final _TallyEngineClearKvDart _engineClearKv;
  final _TallyEngineDestroyDart _engineDestroy;
  final _TallyAvailableMemoryBytesDart _availableMemoryBytes;
  final _TallyRuntimeInfoDart _runtimeInfo;
  final _TallyFreeStringDart _freeString;
  final _TallyResultFreeDart _resultFree;

  String _consumeError(Pointer<Pointer<Utf8>> errOut, String fallback) {
    final ptr = errOut.value;
    if (ptr == nullptr) return fallback;
    try {
      return ptr.toDartString();
    } finally {
      _freeString(ptr);
      errOut.value = nullptr;
    }
  }

  @override
  int abiVersion() => _abiVersion();

  @override
  int lastErrorCode() => _lastErrorCode();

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
  int createEngine(TallyEngineConfig config) {
    final cfgPtr = calloc<TallyConfigStruct>();
    final pathPtr = config.modelPath.toNativeUtf8();
    final errOut = calloc<Pointer<Utf8>>();
    try {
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

      final handle = _engineCreate(cfgPtr, errOut);
      if (handle == nullptr) {
        final code = TallyErrorCode.fromCode(_lastErrorCode());
        final msg = _consumeError(errOut, 'tally_engine_create failed');
        throw TallyNativeException(code, msg);
      }
      _consumeError(errOut, '');
      return handle.address;
    } finally {
      calloc.free(pathPtr);
      calloc.free(cfgPtr);
      calloc.free(errOut);
    }
  }

  @override
  TallyPrefixStats setPrefix(
    int handle,
    String systemPrefix,
    String prefixHash,
  ) {
    final prefixPtr = systemPrefix.toNativeUtf8();
    final hashPtr = prefixHash.toNativeUtf8();
    final statsPtr = calloc<TallyPrefixStatsStruct>();
    final errOut = calloc<Pointer<Utf8>>();
    try {
      final rc = _engineSetPrefix(
        Pointer<TallyEngineOpaque>.fromAddress(handle),
        prefixPtr,
        hashPtr,
        statsPtr,
        errOut,
      );
      if (rc != TallyErrorCode.ok.code) {
        final msg = _consumeError(errOut, 'tally_engine_set_prefix failed');
        throw TallyNativeException(TallyErrorCode.fromCode(rc), msg);
      }
      _consumeError(errOut, '');
      return TallyPrefixStats(
        promptTokens: statsPtr.ref.promptTokens,
        cacheHit: statsPtr.ref.cacheHit != 0,
        prefillMs: statsPtr.ref.prefillMs,
      );
    } finally {
      calloc.free(prefixPtr);
      calloc.free(hashPtr);
      calloc.free(statsPtr);
      calloc.free(errOut);
    }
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
    final suffixPtr = userSuffix.toNativeUtf8();
    final grammarPtr = (gbnfGrammar != null && gbnfGrammar.isNotEmpty)
        ? gbnfGrammar.toNativeUtf8()
        : nullptr;
    final resultPtr = calloc<TallyGenerateResultStruct>();
    final errOut = calloc<Pointer<Utf8>>();
    NativeCallable<TallyTokenCallbackNative>? callable;
    try {
      Pointer<NativeFunction<TallyTokenCallbackNative>> cbPtr = nullptr;
      if (onToken != null) {
        callable = NativeCallable<TallyTokenCallbackNative>.isolateLocal((
          Pointer<Utf8> chunkPtr,
          Pointer<Void> _,
        ) {
          if (chunkPtr != nullptr) {
            onToken(chunkPtr.toDartString());
          }
        });
        cbPtr = callable.nativeFunction;
      }

      final cancelPtr = cancelFlagAddress != 0
          ? Pointer<Int32>.fromAddress(cancelFlagAddress)
          : nullptr;

      final rc = _engineGenerate(
        Pointer<TallyEngineOpaque>.fromAddress(handle),
        suffixPtr,
        grammarPtr,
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

      final text = resultPtr.ref.text != nullptr
          ? resultPtr.ref.text.toDartString()
          : '';
      final backendName = resultPtr.ref.backendName != nullptr
          ? resultPtr.ref.backendName.toDartString()
          : 'cpu';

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
      );
    } finally {
      callable?.close();
      _resultFree(resultPtr);
      calloc.free(resultPtr);
      calloc.free(suffixPtr);
      if (grammarPtr != nullptr) {
        calloc.free(grammarPtr);
      }
      calloc.free(errOut);
    }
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
}
