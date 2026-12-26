import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tally_llm/tally_llm.dart';

import '../../data/profiles/profile_providers.dart';
import 'tally_model_registry.dart';
import 'tally_native_backend.dart';

/// Lifecycle stage of the on-device Tally model file.
enum TallyModelStage {
  notDownloaded,
  downloading,
  paused,
  verifying,
  ready,
  error,
  unsupported,
}

/// Structured failure category surfaced to the UI for localized messaging.
enum TallyModelErrorKind {
  invalidCustomUrl,
  networkError,
  httpError,
  responseTooLarge,
  invalidGgufHeader,
  sizeMismatch,
  checksumMismatch,
  storageError,
  filePickError,
  unsupportedDevice,
}

/// Parsed HTTP `Content-Range` response header (`bytes start-end/total`).
@immutable
class TallyContentRange {
  const TallyContentRange({
    required this.start,
    required this.end,
    required this.total,
  });

  final int start;
  final int end;
  final int? total;

  static final RegExp _pattern = RegExp(
    r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
    caseSensitive: false,
  );

  /// Parses [raw], returning `null` if malformed or semantically invalid.
  static TallyContentRange? parse(String? raw) {
    if (raw == null) return null;
    final match = _pattern.firstMatch(raw.trim());
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final totalRaw = match.group(3)!;
    final total = totalRaw == '*' ? null : int.tryParse(totalRaw);
    if (start == null || end == null || start > end) return null;
    if (total != null && end >= total) return null;
    return TallyContentRange(start: start, end: end, total: total);
  }
}

/// Injectable local file picker abstraction for `.gguf` import.
abstract interface class TallyFilePicker {
  /// Prompts the user to pick a local `.gguf` file. Returns `null` when the
  /// user cancels.
  Future<TallyPickedFile?> pickGgufFile({int? maxBytes});
}

/// Injectable iOS backup-exclusion hook (`NSURLIsExcludedFromBackupKey`).
abstract interface class TallyBackupExcluder {
  Future<void> excludeFromBackup(String path);
}

/// Result of checking whether the current device can run on-device Tally.
@immutable
class TallyDeviceSupportResult {
  const TallyDeviceSupportResult.supported() : supported = true, reason = null;

  const TallyDeviceSupportResult.unsupported(this.reason) : supported = false;

  final bool supported;
  final String? reason;
}

/// Injectable platform/device capability check (e.g. rejects 32-bit Android
/// or devices with a tripped native circuit breaker / memory probe error).
abstract interface class TallyDeviceSupportChecker {
  Future<TallyDeviceSupportResult> checkSupport();
}

/// Default [TallyFilePicker] backed by `packages/tally_llm`'s zero-dependency
/// native storage bridge (`UIDocumentPickerViewController` / `ACTION_OPEN_DOCUMENT`).
class PlatformTallyFilePicker implements TallyFilePicker {
  PlatformTallyFilePicker({TallyStorageBridge? bridge})
    : _bridge = bridge ?? MethodChannelTallyStorageBridge();

  final TallyStorageBridge _bridge;

  @override
  Future<TallyPickedFile?> pickGgufFile({int? maxBytes}) =>
      _bridge.pickLocalGgufFile(maxBytes: maxBytes);
}

/// Default [TallyBackupExcluder] backed by `packages/tally_llm`'s iOS SwiftPM
/// bridge (`URLResourceValues.isExcludedFromBackup = true`).
class PlatformTallyBackupExcluder implements TallyBackupExcluder {
  PlatformTallyBackupExcluder({TallyStorageBridge? bridge})
    : _bridge = bridge ?? MethodChannelTallyStorageBridge();

  final TallyStorageBridge _bridge;

  @override
  Future<void> excludeFromBackup(String path) async {
    await _bridge.excludeFromBackup(path);
  }
}

/// Default device support checker that rejects 32-bit Android ABIs and any
/// persisted native circuit-breaker failure without loading model weights.
class DefaultTallyDeviceSupportChecker implements TallyDeviceSupportChecker {
  DefaultTallyDeviceSupportChecker({
    this.circuitBreakerStore,
    Abi Function()? currentAbi,
    this.memoryQuery,
    this.minAvailableMemoryBytes = 0,
  }) : _currentAbi = currentAbi ?? Abi.current;

  final TallyCircuitBreakerStore? circuitBreakerStore;
  final Abi Function() _currentAbi;
  final Future<TallyMemoryQueryResult> Function()? memoryQuery;
  final int minAvailableMemoryBytes;

  @override
  Future<TallyDeviceSupportResult> checkSupport() async {
    if (kIsWeb) {
      return const TallyDeviceSupportResult.unsupported(
        'Web platform is not supported',
      );
    }
    try {
      final abi = _currentAbi();
      if (abi == Abi.androidArm || abi == Abi.androidIA32) {
        return TallyDeviceSupportResult.unsupported(
          '32-bit Android ($abi) is not supported',
        );
      }
    } catch (_) {
      // Fall through if ABI lookup is unavailable.
    }

    final brokenReason = circuitBreakerStore?.readReason();
    if (brokenReason != null && brokenReason.isNotEmpty) {
      return TallyDeviceSupportResult.unsupported(brokenReason);
    }

    if (memoryQuery != null && minAvailableMemoryBytes > 0) {
      try {
        final mem = await memoryQuery!();
        if (!mem.known || mem.bytes < minAvailableMemoryBytes) {
          return const TallyDeviceSupportResult.unsupported(
            'Insufficient available device memory',
          );
        }
      } catch (e) {
        return TallyDeviceSupportResult.unsupported(e.toString());
      }
    }

    return const TallyDeviceSupportResult.supported();
  }
}

/// Payload passed across [Isolate.run] for streaming GGUF + SHA-256 checks.
@immutable
class TallyGgufVerificationRequest {
  const TallyGgufVerificationRequest({
    required this.path,
    required this.expectedBytes,
    required this.expectedSha256,
    this.chunkBytes = defaultChunkBytes,
  });

  static const int defaultChunkBytes = 256 * 1024;

  final String path;
  final int expectedBytes;
  final String expectedSha256;
  final int chunkBytes;
}

/// Result returned from [verifyGgufFileSync] / [Isolate.run].
@immutable
class TallyGgufVerificationResult {
  const TallyGgufVerificationResult({
    required this.ok,
    required this.actualBytes,
    this.actualSha256,
    this.errorKind,
  });

  final bool ok;
  final int actualBytes;
  final String? actualSha256;
  final TallyModelErrorKind? errorKind;
}

/// Top-level wrapper so the closure passed to [Isolate.run] captures ONLY the
/// sendable [TallyGgufVerificationRequest] and never an enclosing instance
/// method's `this`, `Completer`, or `IOSink` locals.
Future<TallyGgufVerificationResult> verifyGgufFileInIsolate(
  TallyGgufVerificationRequest request,
) =>
    Isolate.run<TallyGgufVerificationResult>(() => verifyGgufFileSync(request));

/// Streams a GGUF file in fixed 256 KiB chunks (keeping peak memory well under
/// 2 MiB), validating the `GGUF` magic header, exact byte length, and exact
/// SHA-256 digest. Top-level so it can run inside [Isolate.run].
TallyGgufVerificationResult verifyGgufFileSync(
  TallyGgufVerificationRequest request,
) {
  final file = File(request.path);
  if (!file.existsSync()) {
    return const TallyGgufVerificationResult(
      ok: false,
      actualBytes: 0,
      errorKind: TallyModelErrorKind.storageError,
    );
  }

  final raf = file.openSync(mode: FileMode.read);
  try {
    final digestSink = _SingleDigestSink();
    final hashInput = sha256.startChunkedConversion(digestSink);
    final header = <int>[];
    var totalBytes = 0;

    while (true) {
      final chunk = raf.readSync(request.chunkBytes);
      if (chunk.isEmpty) break;

      if (header.length < 4) {
        final take = (4 - header.length).clamp(0, chunk.length);
        for (var i = 0; i < take; i++) {
          header.add(chunk[i]);
        }
        if (header.length == 4 && !_matchesGgufMagic(header)) {
          return TallyGgufVerificationResult(
            ok: false,
            actualBytes: totalBytes + chunk.length,
            errorKind: TallyModelErrorKind.invalidGgufHeader,
          );
        }
      }

      totalBytes += chunk.length;
      if (totalBytes > request.expectedBytes) {
        return TallyGgufVerificationResult(
          ok: false,
          actualBytes: totalBytes,
          errorKind: TallyModelErrorKind.sizeMismatch,
        );
      }

      hashInput.add(chunk);
    }

    hashInput.close();

    if (header.length < 4 || !_matchesGgufMagic(header)) {
      return TallyGgufVerificationResult(
        ok: false,
        actualBytes: totalBytes,
        errorKind: TallyModelErrorKind.invalidGgufHeader,
      );
    }
    if (totalBytes != request.expectedBytes) {
      return TallyGgufVerificationResult(
        ok: false,
        actualBytes: totalBytes,
        errorKind: TallyModelErrorKind.sizeMismatch,
      );
    }

    final actualSha = digestSink.digest.toString().toLowerCase();
    if (actualSha != request.expectedSha256.toLowerCase()) {
      return TallyGgufVerificationResult(
        ok: false,
        actualBytes: totalBytes,
        actualSha256: actualSha,
        errorKind: TallyModelErrorKind.checksumMismatch,
      );
    }

    return TallyGgufVerificationResult(
      ok: true,
      actualBytes: totalBytes,
      actualSha256: actualSha,
    );
  } finally {
    raf.closeSync();
  }
}

bool _matchesGgufMagic(List<int> header) {
  if (header.length < 4) return false;
  const magic = TallyModelRegistry.ggufMagicBytes;
  return header[0] == magic[0] &&
      header[1] == magic[1] &&
      header[2] == magic[2] &&
      header[3] == magic[3];
}

class _SingleDigestSink implements Sink<Digest> {
  Digest? _digest;

  Digest get digest => _digest!;

  @override
  void add(Digest data) {
    _digest = data;
  }

  @override
  void close() {}
}

/// Immutable UI/runtime snapshot of the on-device Tally model manager.
@immutable
class TallyModelState {
  TallyModelState({
    required this.spec,
    required this.stage,
    required this.preferences,
    this.downloadedBytes = 0,
    int? totalBytes,
    this.bytesPerSecond = 0.0,
    this.installedFilePath,
    this.errorKind,
    this.errorDetail,
    this.unsupportedReason,
  }) : totalBytes = totalBytes ?? spec.expectedBytes;

  final TallyModelSpec spec;
  final TallyModelStage stage;
  final TallyModelPreferences preferences;
  final int downloadedBytes;
  final int totalBytes;
  final double bytesPerSecond;
  final String? installedFilePath;
  final TallyModelErrorKind? errorKind;
  final String? errorDetail;
  final String? unsupportedReason;

  double get progress {
    if (totalBytes <= 0) return 0.0;
    return (downloadedBytes / totalBytes).clamp(0.0, 1.0);
  }

  int get progressPercent => (progress * 100).round().clamp(0, 100);

  bool get isReady =>
      stage == TallyModelStage.ready && installedFilePath != null;

  bool get isActiveForInference => isReady && preferences.enabled;

  bool get hasPartialDownload =>
      stage == TallyModelStage.paused ||
      (stage == TallyModelStage.error && downloadedBytes > 0);

  TallyModelState copyWith({
    TallyModelSpec? spec,
    TallyModelStage? stage,
    TallyModelPreferences? preferences,
    int? downloadedBytes,
    int? totalBytes,
    double? bytesPerSecond,
    Object? installedFilePath = _stateSentinel,
    Object? errorKind = _stateSentinel,
    Object? errorDetail = _stateSentinel,
    Object? unsupportedReason = _stateSentinel,
  }) {
    return TallyModelState(
      spec: spec ?? this.spec,
      stage: stage ?? this.stage,
      preferences: preferences ?? this.preferences,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      bytesPerSecond: bytesPerSecond ?? this.bytesPerSecond,
      installedFilePath: identical(installedFilePath, _stateSentinel)
          ? this.installedFilePath
          : installedFilePath as String?,
      errorKind: identical(errorKind, _stateSentinel)
          ? this.errorKind
          : errorKind as TallyModelErrorKind?,
      errorDetail: identical(errorDetail, _stateSentinel)
          ? this.errorDetail
          : errorDetail as String?,
      unsupportedReason: identical(unsupportedReason, _stateSentinel)
          ? this.unsupportedReason
          : unsupportedReason as String?,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TallyModelState &&
        other.spec == spec &&
        other.stage == stage &&
        other.preferences == preferences &&
        other.downloadedBytes == downloadedBytes &&
        other.totalBytes == totalBytes &&
        other.bytesPerSecond == bytesPerSecond &&
        other.installedFilePath == installedFilePath &&
        other.errorKind == errorKind &&
        other.errorDetail == errorDetail &&
        other.unsupportedReason == unsupportedReason;
  }

  @override
  int get hashCode => Object.hash(
    spec,
    stage,
    preferences,
    downloadedBytes,
    totalBytes,
    bytesPerSecond,
    installedFilePath,
    errorKind,
    errorDetail,
    unsupportedReason,
  );
}

const Object _stateSentinel = Object();

/// Hook invoked before deleting or replacing an installed model file so any
/// live native runtime can `unload()` its `mmap` handle first.
typedef TallyBeforeDeleteHook = Future<void> Function();

/// Manages on-demand resumable downloading, streaming Isolate SHA-256
/// verification, iOS iCloud backup exclusion, local `.gguf` import, and safe
/// deletion of the pinned Tally model.
class TallyModelManager extends ValueNotifier<TallyModelState> {
  TallyModelManager({
    required SharedPreferences prefs,
    TallyModelSpec spec = TallyModelRegistry.defaultModel,
    Dio? dio,
    Future<Directory> Function()? supportDirectoryProvider,
    TallyFilePicker? filePicker,
    TallyBackupExcluder? backupExcluder,
    TallyDeviceSupportChecker? deviceSupportChecker,
    TallyBeforeDeleteHook? onBeforeDeleteModel,
    this.progressThrottle = const Duration(milliseconds: 100),
    DateTime Function()? clock,
    bool autoInitialize = false,
  }) : _prefsStore = TallyModelPreferencesStore(prefs),
       _dio = dio ?? _createDefaultDio(),
       _ownsDio = dio == null,
       _supportDirectoryProvider =
           supportDirectoryProvider ?? getApplicationSupportDirectory,
       _filePicker = filePicker ?? PlatformTallyFilePicker(),
       _backupExcluder = backupExcluder ?? PlatformTallyBackupExcluder(),
       _deviceSupportChecker =
           deviceSupportChecker ?? DefaultTallyDeviceSupportChecker(),
       _clock = clock ?? DateTime.now,
       super(
         TallyModelState(
           spec: spec,
           stage: TallyModelStage.notDownloaded,
           preferences: TallyModelPreferencesStore(prefs).load(),
         ),
       ) {
    if (onBeforeDeleteModel != null) {
      _beforeDeleteHooks.add(onBeforeDeleteModel);
    }
    if (autoInitialize) {
      unawaited(initialize());
    }
  }

  static Dio _createDefaultDio() => Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(minutes: 10),
      followRedirects: true,
      maxRedirects: 8,
    ),
  );

  final TallyModelPreferencesStore _prefsStore;
  final Dio _dio;
  final bool _ownsDio;
  final Future<Directory> Function() _supportDirectoryProvider;
  final TallyFilePicker _filePicker;
  final TallyBackupExcluder _backupExcluder;
  final TallyDeviceSupportChecker _deviceSupportChecker;
  final Duration progressThrottle;
  final DateTime Function() _clock;
  final List<TallyBeforeDeleteHook> _beforeDeleteHooks = [];

  CancelToken? _cancelToken;
  Future<void>? _activeTransfer;
  bool _pausing = false;
  bool _cancelling = false;
  bool _initialized = false;
  bool _disposed = false;

  TallyModelState get state => value;

  /// Registers a callback that will be awaited (e.g. `backend.unload()`) before
  /// the installed `.gguf` file is unlinked or replaced.
  void addBeforeDeleteHook(TallyBeforeDeleteHook hook) {
    if (!_beforeDeleteHooks.contains(hook)) {
      _beforeDeleteHooks.add(hook);
    }
  }

  void removeBeforeDeleteHook(TallyBeforeDeleteHook hook) {
    _beforeDeleteHooks.remove(hook);
  }

  void _emit(TallyModelState next) {
    if (_disposed) return;
    value = next;
  }

  Future<Directory> _resolveModelDirectory({bool create = false}) async {
    final base = await _supportDirectoryProvider();
    final dir = Directory(
      '${base.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
    );
    if (create && !await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  File _finalFileIn(Directory dir) =>
      File('${dir.path}${Platform.pathSeparator}${value.spec.fileName}');

  File _partFileIn(Directory dir) =>
      File('${dir.path}${Platform.pathSeparator}${value.spec.fileName}.part');

  /// Inspects device support and existing files on disk to populate initial
  /// state (`ready`, `paused`, `notDownloaded`, or `unsupported`).
  Future<void> initialize({bool force = false}) async {
    if (_disposed || (_initialized && !force)) return;
    _initialized = true;

    final support = await _deviceSupportChecker.checkSupport();
    if (_disposed) return;
    if (!support.supported) {
      _emit(
        value.copyWith(
          stage: TallyModelStage.unsupported,
          unsupportedReason: support.reason,
          errorKind: null,
          errorDetail: null,
        ),
      );
      return;
    }

    Directory modelDir;
    try {
      modelDir = await _resolveModelDirectory(create: false);
    } on MissingPluginException {
      // Headless widget tests without path_provider channel stay cleanly in
      // notDownloaded until an explicit download/import is triggered.
      return;
    } catch (_) {
      return;
    }
    if (_disposed) return;

    final finalFile = _finalFileIn(modelDir);
    if (await finalFile.exists()) {
      final length = await finalFile.length();
      if (length == value.spec.expectedBytes) {
        await _safeExcludeFromBackup(modelDir.path);
        await _safeExcludeFromBackup(finalFile.path);
        if (_disposed) return;
        _emit(
          value.copyWith(
            stage: TallyModelStage.ready,
            downloadedBytes: length,
            totalBytes: value.spec.expectedBytes,
            bytesPerSecond: 0.0,
            installedFilePath: finalFile.path,
            errorKind: null,
            errorDetail: null,
          ),
        );
        return;
      }
      // Remove truncated or unexpected leftover final file.
      await _safeDelete(finalFile);
    }

    final partFile = _partFileIn(modelDir);
    if (await partFile.exists()) {
      final partLen = await partFile.length();
      if (partLen > 0 && partLen < value.spec.expectedBytes) {
        _emit(
          value.copyWith(
            stage: TallyModelStage.paused,
            downloadedBytes: partLen,
            totalBytes: value.spec.expectedBytes,
            bytesPerSecond: 0.0,
            installedFilePath: null,
            errorKind: null,
            errorDetail: null,
          ),
        );
        return;
      }
      await _safeDelete(partFile);
    }

    _emit(
      value.copyWith(
        stage: TallyModelStage.notDownloaded,
        downloadedBytes: 0,
        totalBytes: value.spec.expectedBytes,
        bytesPerSecond: 0.0,
        installedFilePath: null,
        errorKind: null,
        errorDetail: null,
      ),
    );
  }

  /// Toggles whether on-device smart fill is enabled (persisted).
  Future<void> setEnabled(bool enabled) async {
    if (_disposed) return;
    await _prefsStore.setEnabled(enabled);
    if (_disposed) return;
    _emit(
      value.copyWith(preferences: value.preferences.copyWith(enabled: enabled)),
    );
  }

  /// Switches the download source mode (Hugging Face / Mirror / Custom).
  Future<void> setSourceMode(TallyDownloadSource mode) async {
    if (_disposed) return;
    await _prefsStore.setSourceMode(mode);
    if (_disposed) return;
    final clearUrlError =
        value.stage == TallyModelStage.error &&
        value.errorKind == TallyModelErrorKind.invalidCustomUrl;
    _emit(
      value.copyWith(
        stage: clearUrlError ? TallyModelStage.notDownloaded : value.stage,
        errorKind: clearUrlError ? null : value.errorKind,
        errorDetail: clearUrlError ? null : value.errorDetail,
        preferences: value.preferences.copyWith(sourceMode: mode),
      ),
    );
  }

  /// Saves the custom download URL (persisted). Validation happens before
  /// starting a download and can be queried live via [validateTallyCustomUrl].
  Future<void> setCustomUrl(String url) async {
    if (_disposed) return;
    await _prefsStore.setCustomUrl(url);
    if (_disposed) return;
    final clearUrlError =
        value.stage == TallyModelStage.error &&
        value.errorKind == TallyModelErrorKind.invalidCustomUrl;
    _emit(
      value.copyWith(
        stage: clearUrlError ? TallyModelStage.notDownloaded : value.stage,
        errorKind: clearUrlError ? null : value.errorKind,
        errorDetail: clearUrlError ? null : value.errorDetail,
        preferences: value.preferences.copyWith(customUrl: url),
      ),
    );
  }

  /// Marks the onboarding banner dismissed (persisted for entry screen).
  Future<void> setDismissedOnboardingBanner(bool dismissed) async {
    if (_disposed) return;
    await _prefsStore.setDismissedOnboardingBanner(dismissed);
    if (_disposed) return;
    _emit(
      value.copyWith(
        preferences: value.preferences.copyWith(
          dismissedOnboardingBanner: dismissed,
        ),
      ),
    );
  }

  /// Starts or resumes downloading the pinned model using HTTP `Range`.
  Future<void> startDownload() {
    if (_disposed ||
        value.stage == TallyModelStage.unsupported ||
        value.stage == TallyModelStage.downloading ||
        value.stage == TallyModelStage.verifying) {
      return _activeTransfer ?? Future<void>.value();
    }
    final future = _runDownload();
    _activeTransfer = future;
    return future.whenComplete(() {
      if (identical(_activeTransfer, future)) {
        _activeTransfer = null;
      }
    });
  }

  /// Alias for [startDownload] when resuming from [TallyModelStage.paused].
  Future<void> resumeDownload() => startDownload();

  /// Pauses an active download via [CancelToken], flushing and preserving the
  /// `.part` file for subsequent HTTP `Range` resumption.
  Future<void> pause() async {
    if (_disposed) return;
    if (value.stage != TallyModelStage.downloading) return;
    _pausing = true;
    _cancelling = false;
    _cancelToken?.cancel('paused');
    final active = _activeTransfer;
    if (active != null) {
      await active;
    }
  }

  /// Cancels any active/paused download and deletes the `.part` file.
  Future<void> cancelAndDiscard() async {
    if (_disposed) return;
    if (value.stage == TallyModelStage.downloading) {
      _cancelling = true;
      _pausing = false;
      _cancelToken?.cancel('cancelled');
      final active = _activeTransfer;
      if (active != null) {
        await active;
      }
    }
    try {
      final dir = await _resolveModelDirectory(create: false);
      await _safeDelete(_partFileIn(dir));
    } catch (_) {
      // Best-effort cleanup.
    }
    if (_disposed) return;
    if (value.stage != TallyModelStage.ready &&
        value.stage != TallyModelStage.unsupported) {
      _emit(
        value.copyWith(
          stage: TallyModelStage.notDownloaded,
          downloadedBytes: 0,
          bytesPerSecond: 0.0,
          errorKind: null,
          errorDetail: null,
        ),
      );
    }
  }

  Future<void> _runDownload() async {
    final spec = value.spec;
    final prefs = value.preferences;
    final url = spec.resolveUrl(prefs.sourceMode, customUrl: prefs.customUrl);
    if (url == null) {
      _emit(
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          errorKind: TallyModelErrorKind.invalidCustomUrl,
          errorDetail: null,
        ),
      );
      return;
    }

    Directory modelDir;
    try {
      modelDir = await _resolveModelDirectory(create: true);
      await _safeExcludeFromBackup(modelDir.path);
    } catch (e) {
      _emit(
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          errorKind: TallyModelErrorKind.storageError,
          errorDetail: e.toString(),
        ),
      );
      return;
    }
    if (_disposed) return;

    final partFile = _partFileIn(modelDir);
    final finalFile = _finalFileIn(modelDir);

    var existingBytes = 0;
    if (await partFile.exists()) {
      final len = await partFile.length();
      if (len > 0 && len < spec.expectedBytes) {
        existingBytes = len;
      } else {
        await _safeDelete(partFile);
      }
    }

    _pausing = false;
    _cancelling = false;
    var retried416 = false;

    _emit(
      value.copyWith(
        stage: TallyModelStage.downloading,
        downloadedBytes: existingBytes,
        totalBytes: spec.expectedBytes,
        bytesPerSecond: 0.0,
        errorKind: null,
        errorDetail: null,
      ),
    );

    while (true) {
      final cancelToken = CancelToken();
      _cancelToken = cancelToken;

      IOSink? sink;
      StreamSubscription<Uint8List>? subscription;
      var writtenBytes = existingBytes;
      var abortedTooLarge = false;

      try {
        final headers = <String, Object>{
          if (existingBytes > 0)
            HttpHeaders.rangeHeader: 'bytes=$existingBytes-',
        };

        final response = await _dio.get<ResponseBody>(
          url,
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.stream,
            headers: headers,
            validateStatus: (status) =>
                status != null &&
                (status == 200 || status == 206 || status == 416),
          ),
        );

        final statusCode = response.statusCode ?? 0;
        final responseBody = response.data;
        if (responseBody == null) {
          throw DioException(
            requestOptions: response.requestOptions,
            message: 'Empty response stream',
          );
        }

        if (statusCode == 416) {
          await _drainQuietly(responseBody.stream);
          if (existingBytes > 0 && !retried416) {
            retried416 = true;
            await _safeDelete(partFile);
            existingBytes = 0;
            if (!_disposed) {
              _emit(
                value.copyWith(
                  stage: TallyModelStage.downloading,
                  downloadedBytes: 0,
                  bytesPerSecond: 0.0,
                ),
              );
            }
            continue;
          }
          _emit(
            value.copyWith(
              stage: TallyModelStage.error,
              bytesPerSecond: 0.0,
              errorKind: TallyModelErrorKind.httpError,
              errorDetail: 'HTTP 416',
            ),
          );
          return;
        }

        FileMode openMode;
        if (statusCode == 206) {
          final contentRangeHeader = response.headers.value(
            HttpHeaders.contentRangeHeader,
          );
          final parsedRange = TallyContentRange.parse(contentRangeHeader);
          if (parsedRange == null || parsedRange.start != existingBytes) {
            await _drainQuietly(responseBody.stream);
            await _safeDelete(partFile);
            _emit(
              value.copyWith(
                stage: TallyModelStage.error,
                downloadedBytes: 0,
                bytesPerSecond: 0.0,
                errorKind: TallyModelErrorKind.networkError,
                errorDetail: 'Invalid Content-Range header',
              ),
            );
            return;
          }
          if (parsedRange.total != null &&
              parsedRange.total! > spec.expectedBytes) {
            await _drainQuietly(responseBody.stream);
            await _safeDelete(partFile);
            _emit(
              value.copyWith(
                stage: TallyModelStage.error,
                downloadedBytes: 0,
                bytesPerSecond: 0.0,
                errorKind: TallyModelErrorKind.responseTooLarge,
                errorDetail: null,
              ),
            );
            return;
          }
          openMode = FileMode.append;
          writtenBytes = existingBytes;
        } else {
          // HTTP 200 OK: truncate and rewrite from byte 0.
          final contentLengthHeader = response.headers.value(
            HttpHeaders.contentLengthHeader,
          );
          final announcedLength = contentLengthHeader != null
              ? int.tryParse(contentLengthHeader)
              : null;
          if (announcedLength != null && announcedLength > spec.expectedBytes) {
            await _drainQuietly(responseBody.stream);
            await _safeDelete(partFile);
            _emit(
              value.copyWith(
                stage: TallyModelStage.error,
                downloadedBytes: 0,
                bytesPerSecond: 0.0,
                errorKind: TallyModelErrorKind.responseTooLarge,
                errorDetail: null,
              ),
            );
            return;
          }
          openMode = FileMode.write;
          writtenBytes = 0;
          existingBytes = 0;
        }

        sink = partFile.openWrite(mode: openMode);
        var lastEmitAt = _clock();
        var lastSpeedAt = lastEmitAt;
        var bytesSinceSpeedSample = 0;
        var bytesSinceFlush = 0;
        var smoothedSpeed = 0.0;

        final streamDone = Completer<void>();
        subscription = responseBody.stream.listen(
          (Uint8List chunk) {
            if (abortedTooLarge || _pausing || _cancelling || _disposed) {
              return;
            }
            if (writtenBytes + chunk.length > spec.expectedBytes) {
              abortedTooLarge = true;
              cancelToken.cancel('response_too_large');
              if (!streamDone.isCompleted) {
                streamDone.complete();
              }
              return;
            }

            sink!.add(chunk);
            writtenBytes += chunk.length;
            bytesSinceSpeedSample += chunk.length;
            bytesSinceFlush += chunk.length;

            if (bytesSinceFlush >= 2 * 1024 * 1024) {
              bytesSinceFlush = 0;
              subscription?.pause(sink.flush().catchError((Object _) {}));
            }

            final now = _clock();
            final speedElapsedMs = now.difference(lastSpeedAt).inMilliseconds;
            if (speedElapsedMs >= 150) {
              final instant = bytesSinceSpeedSample * 1000.0 / speedElapsedMs;
              smoothedSpeed = smoothedSpeed == 0.0
                  ? instant
                  : (0.3 * instant + 0.7 * smoothedSpeed);
              lastSpeedAt = now;
              bytesSinceSpeedSample = 0;
            }

            if (now.difference(lastEmitAt) >= progressThrottle) {
              lastEmitAt = now;
              _emit(
                value.copyWith(
                  stage: TallyModelStage.downloading,
                  downloadedBytes: writtenBytes,
                  totalBytes: spec.expectedBytes,
                  bytesPerSecond: smoothedSpeed,
                ),
              );
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!streamDone.isCompleted) {
              streamDone.completeError(error, stackTrace);
            }
          },
          onDone: () {
            if (!streamDone.isCompleted) {
              streamDone.complete();
            }
          },
          cancelOnError: true,
        );

        await streamDone.future;
        await subscription.cancel();
        subscription = null;

        await _safeCloseSink(sink);
        sink = null;

        if (abortedTooLarge) {
          await _safeDelete(partFile);
          _emit(
            value.copyWith(
              stage: TallyModelStage.error,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              errorKind: TallyModelErrorKind.responseTooLarge,
              errorDetail: null,
            ),
          );
          return;
        }

        if (_cancelling || _disposed) {
          await _safeDelete(partFile);
          _emit(
            value.copyWith(
              stage: TallyModelStage.notDownloaded,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              errorKind: null,
              errorDetail: null,
            ),
          );
          return;
        }

        if (_pausing) {
          final persistedLen = await partFile.exists()
              ? await partFile.length()
              : 0;
          _emit(
            value.copyWith(
              stage: persistedLen > 0
                  ? TallyModelStage.paused
                  : TallyModelStage.notDownloaded,
              downloadedBytes: persistedLen,
              bytesPerSecond: 0.0,
              errorKind: null,
              errorDetail: null,
            ),
          );
          return;
        }

        // Download stream completed: verify in a background Isolate using
        // streaming 256 KiB chunks (< 2 MiB peak memory).
        _emit(
          value.copyWith(
            stage: TallyModelStage.verifying,
            downloadedBytes: writtenBytes,
            totalBytes: spec.expectedBytes,
            bytesPerSecond: 0.0,
          ),
        );

        final verification = await verifyGgufFileInIsolate(
          TallyGgufVerificationRequest(
            path: partFile.path,
            expectedBytes: spec.expectedBytes,
            expectedSha256: spec.expectedSha256,
          ),
        );

        if (_disposed) return;

        if (!verification.ok) {
          await _safeDelete(partFile);
          _emit(
            value.copyWith(
              stage: TallyModelStage.error,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              errorKind:
                  verification.errorKind ??
                  TallyModelErrorKind.checksumMismatch,
              errorDetail: null,
            ),
          );
          return;
        }

        // Atomically install verified .part -> final .gguf and exclude from
        // iOS iCloud backup.
        if (await finalFile.exists()) {
          await _runBeforeDeleteHooks();
        }
        await _atomicInstall(
          source: partFile,
          target: finalFile,
          moveSource: true,
        );
        await _safeExcludeFromBackup(modelDir.path);
        await _safeExcludeFromBackup(finalFile.path);

        final installedSource = TallyInstalledSource.fromDownloadSource(
          prefs.sourceMode,
        );
        await _prefsStore.setInstalledSource(installedSource);

        if (_disposed) return;
        _emit(
          value.copyWith(
            stage: TallyModelStage.ready,
            downloadedBytes: spec.expectedBytes,
            totalBytes: spec.expectedBytes,
            bytesPerSecond: 0.0,
            installedFilePath: finalFile.path,
            errorKind: null,
            errorDetail: null,
            preferences: value.preferences.copyWith(
              installedSource: installedSource,
            ),
          ),
        );
        return;
      } on DioException catch (e) {
        await subscription?.cancel();
        await _safeCloseSink(sink);

        if (abortedTooLarge) {
          await _safeDelete(partFile);
          _emit(
            value.copyWith(
              stage: TallyModelStage.error,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              errorKind: TallyModelErrorKind.responseTooLarge,
              errorDetail: null,
            ),
          );
          return;
        }

        if (_cancelling || _disposed) {
          await _safeDelete(partFile);
          _emit(
            value.copyWith(
              stage: TallyModelStage.notDownloaded,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              errorKind: null,
              errorDetail: null,
            ),
          );
          return;
        }

        if (_pausing || e.type == DioExceptionType.cancel) {
          final persistedLen = await partFile.exists()
              ? await partFile.length()
              : 0;
          _emit(
            value.copyWith(
              stage: persistedLen > 0
                  ? TallyModelStage.paused
                  : TallyModelStage.notDownloaded,
              downloadedBytes: persistedLen,
              bytesPerSecond: 0.0,
              errorKind: null,
              errorDetail: null,
            ),
          );
          return;
        }

        final status = e.response?.statusCode;
        final persistedLen = await partFile.exists()
            ? await partFile.length()
            : 0;
        _emit(
          value.copyWith(
            stage: TallyModelStage.error,
            downloadedBytes: persistedLen,
            bytesPerSecond: 0.0,
            errorKind: status != null
                ? TallyModelErrorKind.httpError
                : TallyModelErrorKind.networkError,
            errorDetail: status != null ? 'HTTP $status' : e.message,
          ),
        );
        return;
      } catch (e) {
        await subscription?.cancel();
        await _safeCloseSink(sink);

        if (abortedTooLarge) {
          await _safeDelete(partFile);
          _emit(
            value.copyWith(
              stage: TallyModelStage.error,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              errorKind: TallyModelErrorKind.responseTooLarge,
              errorDetail: null,
            ),
          );
          return;
        }
        if (_cancelling || _disposed) {
          await _safeDelete(partFile);
          _emit(
            value.copyWith(
              stage: TallyModelStage.notDownloaded,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              errorKind: null,
              errorDetail: null,
            ),
          );
          return;
        }
        if (_pausing) {
          final persistedLen = await partFile.exists()
              ? await partFile.length()
              : 0;
          _emit(
            value.copyWith(
              stage: persistedLen > 0
                  ? TallyModelStage.paused
                  : TallyModelStage.notDownloaded,
              downloadedBytes: persistedLen,
              bytesPerSecond: 0.0,
              errorKind: null,
              errorDetail: null,
            ),
          );
          return;
        }

        final persistedLen = await partFile.exists()
            ? await partFile.length()
            : 0;
        _emit(
          value.copyWith(
            stage: TallyModelStage.error,
            downloadedBytes: persistedLen,
            bytesPerSecond: 0.0,
            errorKind: TallyModelErrorKind.networkError,
            errorDetail: e.toString(),
          ),
        );
        return;
      } finally {
        if (identical(_cancelToken, cancelToken)) {
          _cancelToken = null;
        }
      }
    }
  }

  /// Opens the platform document picker, verifies the chosen `.gguf` file
  /// (`GGUF` magic header + exact byte length + streaming Isolate SHA-256),
  /// atomically installs it, and excludes it from iOS iCloud backup.
  Future<void> importLocalFile() async {
    if (_disposed ||
        value.stage == TallyModelStage.unsupported ||
        value.stage == TallyModelStage.downloading ||
        value.stage == TallyModelStage.verifying) {
      return;
    }

    final spec = value.spec;
    TallyPickedFile? picked;
    try {
      picked = await _filePicker.pickGgufFile(maxBytes: spec.expectedBytes);
    } on TallyStorageException catch (e) {
      if (_disposed) return;
      _emit(
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          errorKind: e.isFileTooLarge
              ? TallyModelErrorKind.sizeMismatch
              : TallyModelErrorKind.filePickError,
          errorDetail: e.message,
        ),
      );
      return;
    } catch (e) {
      if (_disposed) return;
      _emit(
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          errorKind: TallyModelErrorKind.filePickError,
          errorDetail: e.toString(),
        ),
      );
      return;
    }

    if (_disposed || picked == null) return;

    final previousStage = value.stage;
    final previousBytes = value.downloadedBytes;
    _emit(
      value.copyWith(
        stage: TallyModelStage.verifying,
        bytesPerSecond: 0.0,
        errorKind: null,
        errorDetail: null,
      ),
    );

    final pickedFile = File(picked.path);
    try {
      final verification = await verifyGgufFileInIsolate(
        TallyGgufVerificationRequest(
          path: pickedFile.path,
          expectedBytes: spec.expectedBytes,
          expectedSha256: spec.expectedSha256,
        ),
      );
      if (_disposed) return;

      if (!verification.ok) {
        _emit(
          value.copyWith(
            stage: TallyModelStage.error,
            downloadedBytes: previousStage == TallyModelStage.paused
                ? previousBytes
                : 0,
            bytesPerSecond: 0.0,
            errorKind:
                verification.errorKind ?? TallyModelErrorKind.checksumMismatch,
            errorDetail: null,
          ),
        );
        return;
      }

      final modelDir = await _resolveModelDirectory(create: true);
      await _safeExcludeFromBackup(modelDir.path);
      final finalFile = _finalFileIn(modelDir);

      if (await finalFile.exists()) {
        await _runBeforeDeleteHooks();
      }
      await _atomicInstall(
        source: pickedFile,
        target: finalFile,
        moveSource: picked.isTemporaryCopy,
      );
      await _safeExcludeFromBackup(finalFile.path);
      await _safeDelete(_partFileIn(modelDir));

      await _prefsStore.setInstalledSource(TallyInstalledSource.localImport);
      if (_disposed) return;
      _emit(
        value.copyWith(
          stage: TallyModelStage.ready,
          downloadedBytes: spec.expectedBytes,
          totalBytes: spec.expectedBytes,
          bytesPerSecond: 0.0,
          installedFilePath: finalFile.path,
          errorKind: null,
          errorDetail: null,
          preferences: value.preferences.copyWith(
            installedSource: TallyInstalledSource.localImport,
          ),
        ),
      );
    } catch (e) {
      if (_disposed) return;
      _emit(
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          errorKind: TallyModelErrorKind.storageError,
          errorDetail: e.toString(),
        ),
      );
    } finally {
      if (picked.isTemporaryCopy) {
        await _safeDelete(pickedFile);
      }
    }
  }

  /// Safely deletes the installed model and any partial download.
  ///
  /// Always awaits all registered before-delete hooks (so any active inference
  /// runtime calls `unload()` to release `mmap` handles) BEFORE unlinking files.
  Future<void> deleteModel() async {
    if (_disposed) return;
    if (value.stage == TallyModelStage.downloading) {
      await cancelAndDiscard();
    }

    await _runBeforeDeleteHooks();

    try {
      final dir = await _resolveModelDirectory(create: false);
      await _safeDelete(_finalFileIn(dir));
      await _safeDelete(_partFileIn(dir));
    } catch (e) {
      if (_disposed) return;
      _emit(
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          errorKind: TallyModelErrorKind.storageError,
          errorDetail: e.toString(),
        ),
      );
      return;
    }

    await _prefsStore.setInstalledSource(null);
    if (_disposed) return;
    _emit(
      value.copyWith(
        stage: value.stage == TallyModelStage.unsupported
            ? TallyModelStage.unsupported
            : TallyModelStage.notDownloaded,
        downloadedBytes: 0,
        bytesPerSecond: 0.0,
        installedFilePath: null,
        errorKind: null,
        errorDetail: null,
        preferences: value.preferences.copyWith(installedSource: null),
      ),
    );
  }

  Future<void> _runBeforeDeleteHooks() async {
    final hooks = List<TallyBeforeDeleteHook>.of(_beforeDeleteHooks);
    for (final hook in hooks) {
      await hook();
    }
  }

  Future<void> _atomicInstall({
    required File source,
    required File target,
    required bool moveSource,
  }) async {
    if (moveSource) {
      try {
        await source.rename(target.path);
        return;
      } on FileSystemException {
        // Cross-filesystem move (EXDEV): fall through to staged copy + rename.
      }
    }

    final staging = File('${target.path}.staging');
    try {
      await _copyFileStreamed(source, staging);
      await staging.rename(target.path);
      if (moveSource) {
        await _safeDelete(source);
      }
    } catch (_) {
      await _safeDelete(staging);
      rethrow;
    }
  }

  Future<void> _copyFileStreamed(File source, File destination) async {
    final reader = await source.open(mode: FileMode.read);
    final sink = destination.openWrite(mode: FileMode.write);
    try {
      while (true) {
        final chunk = await reader.read(256 * 1024);
        if (chunk.isEmpty) break;
        sink.add(chunk);
      }
      await sink.flush();
    } finally {
      await reader.close();
      await sink.close();
    }
  }

  Future<void> _safeExcludeFromBackup(String path) async {
    try {
      await _backupExcluder.excludeFromBackup(path);
    } catch (_) {
      // Best-effort on platforms where the channel isn't mounted (e.g. tests).
    }
  }

  Future<void> _safeCloseSink(IOSink? sink) async {
    if (sink == null) return;
    try {
      await sink.flush();
    } catch (_) {}
    try {
      await sink.close();
    } catch (_) {}
  }

  Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  Future<void> _drainQuietly(Stream<Uint8List> stream) async {
    try {
      final sub = stream.listen((_) {}, onError: (Object _) {});
      await sub.cancel();
    } catch (_) {}
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelling = true;
    _cancelToken?.cancel('disposed');
    if (_ownsDio) {
      _dio.close(force: true);
    }
    super.dispose();
  }
}

/// App-lifetime holder owned by `LedgerSessionHost` so a single
/// [TallyModelManager] survives switching between `ServerProfile` sessions
/// without cancelling downloads or losing model state.
class TallyModelManagerSlot {
  TallyModelManager? _instance;
  bool _disposed = false;

  TallyModelManager getOrCreate(TallyModelManager Function() create) {
    if (_disposed) {
      throw StateError('TallyModelManagerSlot has been disposed.');
    }
    return _instance ??= create();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _instance?.dispose();
    _instance = null;
  }
}

/// Overridden by `LedgerSessionHost` so every ledger session shares the same
/// app-wide [TallyModelManager]. `null` outside `LedgerSessionHost`.
final tallyModelManagerSlotProvider = Provider<TallyModelManagerSlot?>(
  (ref) => null,
);

/// App-wide [TallyModelManager] singleton (survives ledger switches inside
/// `LedgerSessionHost`, or container-scoped in standalone unit/widget tests).
final tallyModelManagerInstanceProvider = Provider<TallyModelManager>((ref) {
  final slot = ref.watch(tallyModelManagerSlotProvider);
  if (slot != null) {
    return slot.getOrCreate(() {
      final prefs = ref.read(sharedPreferencesProvider);
      return TallyModelManager(prefs: prefs, autoInitialize: true);
    });
  }
  final prefs = ref.watch(sharedPreferencesProvider);
  final manager = TallyModelManager(prefs: prefs, autoInitialize: true);
  ref.onDispose(manager.dispose);
  return manager;
});

/// Reactive Riverpod provider exposing [TallyModelState] across the app.
final tallyModelManagerProvider =
    NotifierProvider<TallyModelStateNotifier, TallyModelState>(
      TallyModelStateNotifier.new,
    );

/// Bridges [TallyModelManager] (a [ValueNotifier]) into Riverpod's [Notifier]
/// API, mirroring `ProfilesController` / `profilesStoreProvider`.
class TallyModelStateNotifier extends Notifier<TallyModelState> {
  @override
  TallyModelState build() {
    final manager = ref.watch(tallyModelManagerInstanceProvider);
    void sync() => state = manager.value;
    manager.addListener(sync);
    ref.onDispose(() => manager.removeListener(sync));
    return manager.value;
  }

  TallyModelManager get manager => ref.read(tallyModelManagerInstanceProvider);

  Future<void> initialize({bool force = false}) =>
      manager.initialize(force: force);
  Future<void> setEnabled(bool enabled) => manager.setEnabled(enabled);
  Future<void> setSourceMode(TallyDownloadSource mode) =>
      manager.setSourceMode(mode);
  Future<void> setCustomUrl(String url) => manager.setCustomUrl(url);
  Future<void> setDismissedOnboardingBanner(bool dismissed) =>
      manager.setDismissedOnboardingBanner(dismissed);
  Future<void> startDownload() => manager.startDownload();
  Future<void> resumeDownload() => manager.resumeDownload();
  Future<void> pause() => manager.pause();
  Future<void> cancelAndDiscard() => manager.cancelAndDiscard();
  Future<void> importLocalFile() => manager.importLocalFile();
  Future<void> deleteModel() => manager.deleteModel();
}
