import 'dart:convert';

import 'package:flutter/foundation.dart';

/// Error codes returned by the native C-ABI bridge and Dart FFI wrapper.
enum TallyErrorCode {
  ok(0),
  invalidArg(-1),
  insufficientMemory(-2),
  modelLoad(-3),
  contextInit(-4),
  tokenize(-5),
  decode(-6),
  grammar(-7),
  cancelled(-8),
  contextOverflow(-9),
  internal(-10),
  unsupportedPlatform(-100),
  circuitBroken(-101);

  const TallyErrorCode(this.code);

  final int code;

  static TallyErrorCode fromCode(int code) {
    for (final value in values) {
      if (value.code == code) return value;
    }
    return TallyErrorCode.internal;
  }
}

/// Termination reason reported by `tally_engine_generate()`.
enum TallyStopReason {
  none(0),
  eog(1),
  maxTokens(2),
  contextFull(3),
  cancelled(4);

  const TallyStopReason(this.code);

  final int code;

  static TallyStopReason fromCode(int code) {
    for (final value in values) {
      if (value.code == code) return value;
    }
    return TallyStopReason.none;
  }
}

/// Exception thrown by native FFI calls or worker lifecycle guards.
class TallyNativeException implements Exception {
  const TallyNativeException(this.code, this.message);

  final TallyErrorCode code;
  final String message;

  bool get isInsufficientMemory => code == TallyErrorCode.insufficientMemory;
  bool get isUnsupportedPlatform => code == TallyErrorCode.unsupportedPlatform;

  @override
  String toString() => 'TallyNativeException(${code.name}): $message';
}

/// Configuration passed to `tally_engine_create()`.
@immutable
class TallyEngineConfig {
  const TallyEngineConfig({
    required this.modelPath,
    this.nCtx = 2048,
    this.nBatch = 512,
    this.nUbatch = 256,
    this.nThreads = 0,
    this.nThreadsBatch = 0,
    this.nGpuLayers = -1,
    this.kvCacheQ8 = true,
    this.flashAttn = true,
    this.useMmap = true,
    this.minAvailableMemoryBytes = defaultMinAvailableMemoryBytes,
  });

  static const int defaultMinAvailableMemoryBytes = 450 * 1024 * 1024;

  final String modelPath;
  final int nCtx;
  final int nBatch;
  final int nUbatch;
  final int nThreads;
  final int nThreadsBatch;
  final int nGpuLayers;
  final bool kvCacheQ8;
  final bool flashAttn;
  final bool useMmap;
  final int minAvailableMemoryBytes;

  Map<String, Object?> toMap() => <String, Object?>{
    'modelPath': modelPath,
    'nCtx': nCtx,
    'nBatch': nBatch,
    'nUbatch': nUbatch,
    'nThreads': nThreads,
    'nThreadsBatch': nThreadsBatch,
    'nGpuLayers': nGpuLayers,
    'kvCacheQ8': kvCacheQ8,
    'flashAttn': flashAttn,
    'useMmap': useMmap,
    'minAvailableMemoryBytes': minAvailableMemoryBytes,
  };

  factory TallyEngineConfig.fromMap(Map<Object?, Object?> map) =>
      TallyEngineConfig(
        modelPath: map['modelPath'] as String? ?? '',
        nCtx: map['nCtx'] as int? ?? 2048,
        nBatch: map['nBatch'] as int? ?? 512,
        nUbatch: map['nUbatch'] as int? ?? 256,
        nThreads: map['nThreads'] as int? ?? 0,
        nThreadsBatch: map['nThreadsBatch'] as int? ?? 0,
        nGpuLayers: map['nGpuLayers'] as int? ?? -1,
        kvCacheQ8: map['kvCacheQ8'] as bool? ?? true,
        flashAttn: map['flashAttn'] as bool? ?? true,
        useMmap: map['useMmap'] as bool? ?? true,
        minAvailableMemoryBytes:
            map['minAvailableMemoryBytes'] as int? ??
            defaultMinAvailableMemoryBytes,
      );
}

/// Telemetry returned by `tally_engine_set_prefix()`.
@immutable
class TallyPrefixStats {
  const TallyPrefixStats({
    required this.promptTokens,
    required this.cacheHit,
    required this.prefillMs,
    this.cancelled = false,
  });

  final int promptTokens;
  final bool cacheHit;
  final double prefillMs;
  final bool cancelled;

  Map<String, Object?> toMap() => <String, Object?>{
    'promptTokens': promptTokens,
    'cacheHit': cacheHit,
    'prefillMs': prefillMs,
    'cancelled': cancelled,
  };

  factory TallyPrefixStats.fromMap(Map<Object?, Object?> map) =>
      TallyPrefixStats(
        promptTokens: map['promptTokens'] as int? ?? 0,
        cacheHit: map['cacheHit'] as bool? ?? false,
        prefillMs: (map['prefillMs'] as num?)?.toDouble() ?? 0.0,
        cancelled: map['cancelled'] as bool? ?? false,
      );
}

/// Output and detailed telemetry returned by `tally_engine_generate()`.
@immutable
class TallyGenerationResult {
  const TallyGenerationResult({
    required this.text,
    required this.backendName,
    required this.ttftMs,
    required this.prefillMs,
    required this.decodeMs,
    required this.promptTokens,
    required this.cachedPrefixTokens,
    required this.generatedTokens,
    required this.cancelled,
    required this.peakRssBytes,
    this.stopReason = TallyStopReason.eog,
  });

  final String text;
  final String backendName;
  final double ttftMs;
  final double prefillMs;
  final double decodeMs;
  final int promptTokens;
  final int cachedPrefixTokens;
  final int generatedTokens;
  final bool cancelled;
  final int peakRssBytes;
  final TallyStopReason stopReason;

  double get totalLatencyMs => prefillMs + decodeMs;

  Map<String, Object?> toMap() => <String, Object?>{
    'text': text,
    'backendName': backendName,
    'ttftMs': ttftMs,
    'prefillMs': prefillMs,
    'decodeMs': decodeMs,
    'promptTokens': promptTokens,
    'cachedPrefixTokens': cachedPrefixTokens,
    'generatedTokens': generatedTokens,
    'cancelled': cancelled,
    'peakRssBytes': peakRssBytes,
    'stopReason': stopReason.code,
  };

  factory TallyGenerationResult.fromMap(Map<Object?, Object?> map) =>
      TallyGenerationResult(
        text: map['text'] as String? ?? '',
        backendName: map['backendName'] as String? ?? 'cpu',
        ttftMs: (map['ttftMs'] as num?)?.toDouble() ?? 0.0,
        prefillMs: (map['prefillMs'] as num?)?.toDouble() ?? 0.0,
        decodeMs: (map['decodeMs'] as num?)?.toDouble() ?? 0.0,
        promptTokens: map['promptTokens'] as int? ?? 0,
        cachedPrefixTokens: map['cachedPrefixTokens'] as int? ?? 0,
        generatedTokens: map['generatedTokens'] as int? ?? 0,
        cancelled: map['cancelled'] as bool? ?? false,
        peakRssBytes: map['peakRssBytes'] as int? ?? 0,
        stopReason: TallyStopReason.fromCode(
          map['stopReason'] as int? ?? TallyStopReason.eog.code,
        ),
      );
}

/// Result of a lightweight OS available-memory probe.
@immutable
class TallyMemoryQueryResult {
  const TallyMemoryQueryResult({required this.known, required this.bytes});

  final bool known;
  final int bytes;

  Map<String, Object?> toMap() => <String, Object?>{
    'known': known,
    'bytes': bytes,
  };

  factory TallyMemoryQueryResult.fromMap(Map<Object?, Object?> map) =>
      TallyMemoryQueryResult(
        known: map['known'] as bool? ?? false,
        bytes: map['bytes'] as int? ?? 0,
      );
}

/// Runtime platform capability snapshot returned by `tally_runtime_info()`.
@immutable
class TallyRuntimeInfo {
  const TallyRuntimeInfo({
    required this.abiVersion,
    required this.backendName,
    required this.archAbi,
    required this.metalSupported,
    required this.flashAttnSupported,
    required this.kvQ8Supported,
    required this.isSimulator,
    required this.availableMemoryBytes,
    required this.recommendedThreads,
    required this.recommendedThreadsBatch,
    required this.recommendedGpuLayers,
    required this.llamaCppTag,
    this.availableMemoryKnown = true,
  });

  final int abiVersion;
  final String backendName;
  final String archAbi;
  final bool metalSupported;
  final bool flashAttnSupported;
  final bool kvQ8Supported;
  final bool isSimulator;
  final bool availableMemoryKnown;
  final int availableMemoryBytes;
  final int recommendedThreads;
  final int recommendedThreadsBatch;
  final int recommendedGpuLayers;
  final String llamaCppTag;

  factory TallyRuntimeInfo.fromJson(String rawJson) {
    final decoded = jsonDecode(rawJson) as Map<String, Object?>;
    return TallyRuntimeInfo(
      abiVersion: (decoded['abi_version'] as num?)?.toInt() ?? 0,
      backendName: decoded['backend_name'] as String? ?? 'cpu',
      archAbi: decoded['arch_abi'] as String? ?? 'unknown',
      metalSupported: decoded['metal_supported'] as bool? ?? false,
      flashAttnSupported: decoded['flash_attn_supported'] as bool? ?? false,
      kvQ8Supported: decoded['kv_q8_supported'] as bool? ?? false,
      isSimulator: decoded['is_simulator'] as bool? ?? false,
      availableMemoryKnown: decoded['available_memory_known'] as bool? ?? true,
      availableMemoryBytes:
          (decoded['available_memory_bytes'] as num?)?.toInt() ?? 0,
      recommendedThreads:
          (decoded['recommended_threads'] as num?)?.toInt() ?? 2,
      recommendedThreadsBatch:
          (decoded['recommended_threads_batch'] as num?)?.toInt() ?? 4,
      recommendedGpuLayers:
          (decoded['recommended_gpu_layers'] as num?)?.toInt() ?? 0,
      llamaCppTag: decoded['llama_cpp_tag'] as String? ?? '',
    );
  }

  Map<String, Object?> toMap() => <String, Object?>{
    'abiVersion': abiVersion,
    'backendName': backendName,
    'archAbi': archAbi,
    'metalSupported': metalSupported,
    'flashAttnSupported': flashAttnSupported,
    'kvQ8Supported': kvQ8Supported,
    'isSimulator': isSimulator,
    'availableMemoryKnown': availableMemoryKnown,
    'availableMemoryBytes': availableMemoryBytes,
    'recommendedThreads': recommendedThreads,
    'recommendedThreadsBatch': recommendedThreadsBatch,
    'recommendedGpuLayers': recommendedGpuLayers,
    'llamaCppTag': llamaCppTag,
  };

  factory TallyRuntimeInfo.fromMap(Map<Object?, Object?> map) =>
      TallyRuntimeInfo(
        abiVersion: map['abiVersion'] as int? ?? 0,
        backendName: map['backendName'] as String? ?? 'cpu',
        archAbi: map['archAbi'] as String? ?? 'unknown',
        metalSupported: map['metalSupported'] as bool? ?? false,
        flashAttnSupported: map['flashAttnSupported'] as bool? ?? false,
        kvQ8Supported: map['kvQ8Supported'] as bool? ?? false,
        isSimulator: map['isSimulator'] as bool? ?? false,
        availableMemoryKnown: map['availableMemoryKnown'] as bool? ?? true,
        availableMemoryBytes: map['availableMemoryBytes'] as int? ?? 0,
        recommendedThreads: map['recommendedThreads'] as int? ?? 2,
        recommendedThreadsBatch: map['recommendedThreadsBatch'] as int? ?? 4,
        recommendedGpuLayers: map['recommendedGpuLayers'] as int? ?? 0,
        llamaCppTag: map['llamaCppTag'] as String? ?? '',
      );
}
