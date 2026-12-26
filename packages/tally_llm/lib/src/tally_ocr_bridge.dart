import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Outcome status returned by a native offline receipt OCR scan.
enum TallyOcrStatus {
  /// At least one line of text was recognized.
  ok,

  /// User cancelled capture/selection or Dart cancelled the active scan.
  cancelled,

  /// Image decoded cleanly but contained no recognizable text.
  noText,
}

/// Structured error categories emitted by [TallyReceiptOcrBridge].
enum TallyOcrErrorCode {
  /// Device lacks camera hardware or no camera app can handle capture.
  cameraUnavailable,

  /// Camera permission was denied or restricted by the OS.
  permissionDenied,

  /// Another receipt scan is already in progress.
  alreadyActive,

  /// No active foreground view controller / Android activity is attached.
  noHostView,

  /// Selected or captured image could not be read or decoded.
  imageLoadFailed,

  /// Native OCR engine failed while recognizing text.
  ocrFailed,

  /// Offline receipt OCR is unavailable on the current platform.
  unsupportedPlatform,

  /// Any unrecognized platform error code.
  unknown,
}

/// Typed exception thrown by [TallyReceiptOcrBridge] implementations.
class TallyOcrException implements Exception {
  const TallyOcrException({
    required this.code,
    required this.message,
    this.rawCode,
  });

  final TallyOcrErrorCode code;
  final String message;
  final String? rawCode;

  bool get isCameraUnavailable => code == TallyOcrErrorCode.cameraUnavailable;
  bool get isPermissionDenied => code == TallyOcrErrorCode.permissionDenied;
  bool get isAlreadyActive => code == TallyOcrErrorCode.alreadyActive;

  @override
  String toString() =>
      'TallyOcrException(${code.name}${rawCode != null ? '/$rawCode' : ''}): $message';
}

/// Structured output returned by an offline receipt OCR scan.
@immutable
class TallyOcrResult {
  const TallyOcrResult({
    required this.status,
    this.text = '',
    this.lineCount = 0,
    this.elapsedMs = 0,
    this.engine = '',
  });

  const TallyOcrResult.cancelled({this.elapsedMs = 0, this.engine = ''})
    : status = TallyOcrStatus.cancelled,
      text = '',
      lineCount = 0;

  const TallyOcrResult.noText({this.elapsedMs = 0, this.engine = ''})
    : status = TallyOcrStatus.noText,
      text = '',
      lineCount = 0;

  final TallyOcrStatus status;
  final String text;
  final int lineCount;
  final int elapsedMs;
  final String engine;

  bool get isSuccess => status == TallyOcrStatus.ok;
  bool get isCancelled => status == TallyOcrStatus.cancelled;
  bool get isNoText => status == TallyOcrStatus.noText;

  @override
  bool operator ==(Object other) =>
      other is TallyOcrResult &&
      other.status == status &&
      other.text == text &&
      other.lineCount == lineCount &&
      other.elapsedMs == elapsedMs &&
      other.engine == engine;

  @override
  int get hashCode => Object.hash(status, text, lineCount, elapsedMs, engine);

  @override
  String toString() =>
      'TallyOcrResult(status: ${status.name}, lines: $lineCount, elapsedMs: $elapsedMs, engine: $engine)';
}

/// Injectable platform abstraction for 100% offline on-device receipt OCR
/// (Apple Vision on iOS, bundled ML Kit on Android).
abstract interface class TallyReceiptOcrBridge {
  /// Whether offline receipt OCR is supported on this platform.
  bool get isSupported;

  /// Launches the device camera to capture a receipt and runs offline OCR.
  Future<TallyOcrResult> scanFromCamera({int maxImageDimension = 1600});

  /// Launches the system photo picker to select a receipt image and runs
  /// offline OCR.
  Future<TallyOcrResult> scanFromGallery({int maxImageDimension = 1600});

  /// Requests cooperative cancellation of any active capture or OCR job.
  Future<void> cancelActiveScan();
}

/// Default [MethodChannel]-backed implementation communicating with
/// `TallyLlmPlugin` on `com.zhangaccounting.tally_llm/ocr`.
class MethodChannelTallyReceiptOcrBridge implements TallyReceiptOcrBridge {
  MethodChannelTallyReceiptOcrBridge({
    MethodChannel? channel,
    this.supportedOverride,
  }) : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'com.zhangaccounting.tally_llm/ocr';

  final MethodChannel _channel;
  final bool? supportedOverride;

  @override
  bool get isSupported =>
      supportedOverride ?? (!kIsWeb && (Platform.isIOS || Platform.isAndroid));

  @override
  Future<TallyOcrResult> scanFromCamera({int maxImageDimension = 1600}) =>
      _invokeScan('scanFromCamera', maxImageDimension: maxImageDimension);

  @override
  Future<TallyOcrResult> scanFromGallery({int maxImageDimension = 1600}) =>
      _invokeScan('scanFromGallery', maxImageDimension: maxImageDimension);

  @override
  Future<void> cancelActiveScan() async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('cancelActiveScan');
    } on MissingPluginException {
      // Ignore on unsupported/test hosts without native plugin registration.
    } on PlatformException {
      // Cancellation is best-effort.
    }
  }

  static const int minImageDimension = 256;
  static const int maxAllowedImageDimension = 1600;

  static int clampImageDimension(int value) {
    if (value <= 0) return maxAllowedImageDimension;
    if (value < minImageDimension) return minImageDimension;
    if (value > maxAllowedImageDimension) return maxAllowedImageDimension;
    return value;
  }

  Future<TallyOcrResult> _invokeScan(
    String method, {
    required int maxImageDimension,
  }) async {
    if (!isSupported) {
      throw const TallyOcrException(
        code: TallyOcrErrorCode.unsupportedPlatform,
        rawCode: 'UNSUPPORTED_PLATFORM',
        message: 'Offline receipt OCR is only supported on iOS and Android.',
      );
    }
    try {
      final raw = await _channel.invokeMethod<Object?>(method, {
        'maxImageDimension': clampImageDimension(maxImageDimension),
      });
      return _parseResult(raw);
    } on MissingPluginException catch (e) {
      throw TallyOcrException(
        code: TallyOcrErrorCode.unsupportedPlatform,
        rawCode: 'MISSING_PLUGIN',
        message: e.message ?? 'Offline receipt OCR plugin is not available.',
      );
    } on PlatformException catch (e) {
      throw TallyOcrException(
        code: _mapErrorCode(e.code),
        rawCode: e.code,
        message: e.message ?? 'Offline receipt OCR failed.',
      );
    }
  }

  static TallyOcrResult _parseResult(Object? raw) {
    if (raw == null) {
      return const TallyOcrResult.cancelled();
    }
    if (raw is! Map<Object?, Object?>) {
      throw const TallyOcrException(
        code: TallyOcrErrorCode.ocrFailed,
        rawCode: 'INVALID_PAYLOAD',
        message: 'Unexpected receipt OCR payload from native bridge.',
      );
    }
    final statusStr = (raw['status'] as String?) ?? 'cancelled';
    final text = (raw['text'] as String?) ?? '';
    final lineCount = (raw['lineCount'] as num?)?.toInt() ?? 0;
    final elapsedMs = (raw['elapsedMs'] as num?)?.toInt() ?? 0;
    final engine = (raw['engine'] as String?) ?? '';

    final status = switch (statusStr) {
      'ok' => text.trim().isEmpty ? TallyOcrStatus.noText : TallyOcrStatus.ok,
      'no_text' => TallyOcrStatus.noText,
      'cancelled' => TallyOcrStatus.cancelled,
      _ => TallyOcrStatus.cancelled,
    };

    return TallyOcrResult(
      status: status,
      text: status == TallyOcrStatus.ok ? text : '',
      lineCount: status == TallyOcrStatus.ok ? lineCount : 0,
      elapsedMs: elapsedMs < 0 ? 0 : elapsedMs,
      engine: engine,
    );
  }

  static TallyOcrErrorCode _mapErrorCode(String code) {
    return switch (code) {
      'CAMERA_UNAVAILABLE' => TallyOcrErrorCode.cameraUnavailable,
      'PERMISSION_DENIED' => TallyOcrErrorCode.permissionDenied,
      'SCAN_ALREADY_ACTIVE' => TallyOcrErrorCode.alreadyActive,
      'NO_VIEW_CONTROLLER' || 'NO_ACTIVITY' => TallyOcrErrorCode.noHostView,
      'IMAGE_LOAD_FAILED' => TallyOcrErrorCode.imageLoadFailed,
      'OCR_FAILED' ||
      'PRESENTATION_FAILED' ||
      'LAUNCH_FAILED' => TallyOcrErrorCode.ocrFailed,
      'UNSUPPORTED_PLATFORM' ||
      'MISSING_PLUGIN' => TallyOcrErrorCode.unsupportedPlatform,
      _ => TallyOcrErrorCode.unknown,
    };
  }
}

/// Deterministic fake [TallyReceiptOcrBridge] for unit and widget tests.
class FakeTallyReceiptOcrBridge implements TallyReceiptOcrBridge {
  FakeTallyReceiptOcrBridge({
    this.supported = true,
    this.nextCameraResult = const TallyOcrResult.cancelled(engine: 'fake'),
    this.nextGalleryResult = const TallyOcrResult.cancelled(engine: 'fake'),
    this.nextError,
    this.ignoreCancel = false,
  });

  bool supported;
  TallyOcrResult nextCameraResult;
  TallyOcrResult nextGalleryResult;
  Object? nextError;

  /// When `true`, simulates a late OCR result arriving after [cancelActiveScan]
  /// so widget tests can verify UI cancellation/session guards.
  bool ignoreCancel;

  /// Optional gate allowing tests to pause camera/gallery scans mid-flight.
  Completer<TallyOcrResult>? pendingGate;

  int cameraCalls = 0;
  int galleryCalls = 0;
  int cancelCalls = 0;
  final List<String> callLog = <String>[];

  @override
  bool get isSupported => supported;

  @override
  Future<TallyOcrResult> scanFromCamera({int maxImageDimension = 1600}) async {
    cameraCalls++;
    callLog.add('camera:$maxImageDimension');
    return _runScan(nextCameraResult);
  }

  @override
  Future<TallyOcrResult> scanFromGallery({int maxImageDimension = 1600}) async {
    galleryCalls++;
    callLog.add('gallery:$maxImageDimension');
    return _runScan(nextGalleryResult);
  }

  Future<TallyOcrResult> _runScan(TallyOcrResult fallback) async {
    if (!supported) {
      throw const TallyOcrException(
        code: TallyOcrErrorCode.unsupportedPlatform,
        message: 'Receipt OCR is not supported in this test fixture.',
      );
    }
    final err = nextError;
    if (err != null) {
      throw err;
    }
    final gate = pendingGate;
    if (gate != null) {
      return gate.future;
    }
    return fallback;
  }

  @override
  Future<void> cancelActiveScan() async {
    cancelCalls++;
    callLog.add('cancel');
    if (ignoreCancel) return;
    final gate = pendingGate;
    if (gate != null && !gate.isCompleted) {
      gate.complete(const TallyOcrResult.cancelled(engine: 'fake'));
    }
  }
}
