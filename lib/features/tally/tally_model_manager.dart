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
  backupExclusionFailed,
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
  /// Marks [path] excluded from iOS iCloud backup.
  ///
  /// Returns `true` when backup exclusion succeeded (or is not applicable on
  /// the current platform), and `false` when it could not be applied.
  Future<bool> excludeFromBackup(String path);
}

/// Backpressured chunk writer for `.part` downloads.
///
/// Uses sequential `await` writes ([RandomAccessFile.writeFrom]) rather than
/// fire-and-forget `IOSink.add`, so disk-full / I/O write errors immediately
/// propagate and never deadlock `pause()` or `cancelAndDiscard()`.
abstract interface class TallyPartFileWriter {
  Future<void> writeChunk(Uint8List chunk);
  Future<void> flush();
  Future<void> close();
}

/// Factory creating a [TallyPartFileWriter] for [file] in [mode].
typedef TallyPartFileWriterFactory = Future<TallyPartFileWriter> Function(
  File file,
  FileMode mode,
);

/// Production [TallyPartFileWriter] backed by [RandomAccessFile].
class RandomAccessPartFileWriter implements TallyPartFileWriter {
  RandomAccessPartFileWriter._(this._raf);

  final RandomAccessFile _raf;
  bool _closed = false;

  static Future<TallyPartFileWriter> open(File file, FileMode mode) async {
    final raf = await file.open(mode: mode);
    return RandomAccessPartFileWriter._(raf);
  }

  @override
  Future<void> writeChunk(Uint8List chunk) async {
    if (_closed) {
      throw const FileSystemException('Writer already closed');
    }
    await _raf.writeFrom(chunk);
  }

  @override
  Future<void> flush() async {
    if (_closed) return;
    await _raf.flush();
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _raf.close();
  }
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
  Future<bool> excludeFromBackup(String path) =>
      _bridge.excludeFromBackup(path);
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
/// method's `this`, `Completer`, or file handles.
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

Future<bool> _hasValidGgufHeader(File file) async {
  final raf = await file.open(mode: FileMode.read);
  try {
    final header = await raf.read(4);
    return _matchesGgufMagic(header);
  } finally {
    await raf.close();
  }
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

/// Injectable file verifier (defaults to [verifyGgufFileInIsolate]).
typedef TallyGgufVerifier = Future<TallyGgufVerificationResult> Function(
  TallyGgufVerificationRequest request,
);

/// Injectable file deletion hook (defaults to `file.delete()`).
typedef TallyFileUnlinker = Future<void> Function(File file);

enum _TallyOpKind { none, initializing, downloading, importing, deleting }

class _StorageWriteFailure implements Exception {
  const _StorageWriteFailure(this.cause);
  final Object cause;
}

class _CancelledSignal {
  const _CancelledSignal();
}

/// Manages on-demand resumable downloading, streaming Isolate SHA-256
/// verification, iOS iCloud backup exclusion, local `.gguf` import, and safe
/// deletion of the pinned Tally model under a strict single-writer lock.
class TallyModelManager extends ValueNotifier<TallyModelState> {
  TallyModelManager({
    required SharedPreferences prefs,
    TallyModelPreferencesStore? prefsStore,
    TallyModelSpec spec = TallyModelRegistry.defaultModel,
    Dio? dio,
    Future<Directory> Function()? supportDirectoryProvider,
    TallyFilePicker? filePicker,
    TallyBackupExcluder? backupExcluder,
    TallyDeviceSupportChecker? deviceSupportChecker,
    TallyPartFileWriterFactory? partFileWriterFactory,
    TallyGgufVerifier? verifier,
    TallyFileUnlinker? fileUnlinker,
    TallyBeforeDeleteHook? onBeforeDeleteModel,
    this.progressThrottle = const Duration(milliseconds: 100),
    DateTime Function()? clock,
    bool autoInitialize = false,
  }) : _prefsStore = prefsStore ?? TallyModelPreferencesStore(prefs),
       _dio = dio ?? _createDefaultDio(),
       _ownsDio = dio == null,
       _supportDirectoryProvider =
           supportDirectoryProvider ?? getApplicationSupportDirectory,
       _filePicker = filePicker ?? PlatformTallyFilePicker(),
       _backupExcluder = backupExcluder ?? PlatformTallyBackupExcluder(),
       _deviceSupportChecker =
           deviceSupportChecker ?? DefaultTallyDeviceSupportChecker(),
       _partFileWriterFactory =
           partFileWriterFactory ?? RandomAccessPartFileWriter.open,
       _verifier = verifier ?? verifyGgufFileInIsolate,
       _fileUnlinker = fileUnlinker ?? _defaultUnlinkFile,
       _clock = clock ?? DateTime.now,
       super(
         TallyModelState(
           spec: spec,
           stage: TallyModelStage.notDownloaded,
           preferences: (prefsStore ?? TallyModelPreferencesStore(prefs))
               .load(),
         ),
       ) {
    if (onBeforeDeleteModel != null) {
      _beforeDeleteHooks.add(onBeforeDeleteModel);
    }
    if (autoInitialize) {
      unawaited(initialize());
    }
  }

  static Future<void> _defaultUnlinkFile(File file) async {
    await file.delete();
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
  final TallyPartFileWriterFactory _partFileWriterFactory;
  final TallyGgufVerifier _verifier;
  final TallyFileUnlinker _fileUnlinker;
  final Duration progressThrottle;
  final DateTime Function() _clock;
  final List<TallyBeforeDeleteHook> _beforeDeleteHooks = [];

  /// Strict single-writer mutex state claimed synchronously before any `await`.
  _TallyOpKind _activeOp = _TallyOpKind.none;
  Future<void>? _activeOpFuture;
  Future<bool>? _activeDeleteFuture;
  int _opToken = 0;
  int _pendingDeletes = 0;

  CancelToken? _cancelToken;
  bool _pausing = false;
  bool _cancelling = false;
  bool _initialized = false;
  bool _disposed = false;

  /// Latest-value serialization state for `setCustomUrl` (prevents out-of-order
  /// slow preference writes from reverting newer text).
  String? _pendingCustomUrl;
  Future<void>? _customUrlFlushLoop;

  TallyModelState get state => value;

  bool _isOpStale(int token) => _disposed || _opToken != token;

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

  void _emitIfCurrent(int token, TallyModelState next) {
    if (_isOpStale(token)) return;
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
  /// state (`ready`, `paused`, `notDownloaded`, `error`, or `unsupported`).
  Future<void> initialize({bool force = false}) {
    if (_disposed || _pendingDeletes > 0) return Future<void>.value();
    if (_activeOp == _TallyOpKind.initializing && _activeOpFuture != null) {
      return _activeOpFuture!;
    }
    if (_activeOp != _TallyOpKind.none) {
      return Future<void>.value();
    }
    if (_initialized && !force) return Future<void>.value();

    _initialized = true;
    _activeOp = _TallyOpKind.initializing;
    final token = ++_opToken;
    final future = _runInitialize(token);
    _activeOpFuture = future;
    return future.whenComplete(() {
      if (identical(_activeOpFuture, future)) {
        _activeOpFuture = null;
        if (_activeOp == _TallyOpKind.initializing) {
          _activeOp = _TallyOpKind.none;
        }
      }
    });
  }

  Future<void> _runInitialize(int token) async {
    final support = await _deviceSupportChecker.checkSupport();
    if (_isOpStale(token)) return;
    if (!support.supported) {
      _emitIfCurrent(
        token,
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
    if (_isOpStale(token)) return;

    final spec = value.spec;
    final finalFile = _finalFileIn(modelDir);
    if (await finalFile.exists()) {
      final stat = await finalFile.stat();
      if (_isOpStale(token)) return;

      final length = stat.size;
      if (length != spec.expectedBytes) {
        // Unified safe delete (runs beforeDeleteHooks before unlinking).
        await _prefsStore.setVerifiedReceipt(null);
        await _prefsStore.setInstalledSource(null);
        final removed = await _deleteOfficialModelFileSafely(
          finalFile,
          token: token,
        );
        if (_isOpStale(token)) return;
        if (!removed) {
          _emitIfCurrent(
            token,
            value.copyWith(
              stage: TallyModelStage.error,
              bytesPerSecond: 0.0,
              installedFilePath: finalFile.path,
              errorKind: TallyModelErrorKind.storageError,
              errorDetail: 'Unable to remove invalid model file',
            ),
          );
          return;
        }
      } else {
        // Same-length guard (M5): verify GGUF magic + trusted receipt; if the
        // receipt is absent or file mtime changed, re-verify SHA-256 in Isolate.
        final modifiedMillis = stat.modified.millisecondsSinceEpoch;
        var valid = await _hasValidGgufHeader(finalFile);
        if (_isOpStale(token)) return;

        final receipt = _prefsStore.loadVerifiedReceipt();
        final receiptMatches =
            valid &&
            receipt != null &&
            receipt.matches(
              spec: spec,
              actualSizeBytes: length,
              actualModifiedMillis: modifiedMillis,
            );

        TallyModelErrorKind? corruptKind;
        if (!valid) {
          corruptKind = TallyModelErrorKind.invalidGgufHeader;
        } else if (!receiptMatches) {
          _emitIfCurrent(
            token,
            value.copyWith(
              stage: TallyModelStage.verifying,
              downloadedBytes: length,
              totalBytes: spec.expectedBytes,
              bytesPerSecond: 0.0,
              errorKind: null,
              errorDetail: null,
            ),
          );
          final verification = await _verifier(
            TallyGgufVerificationRequest(
              path: finalFile.path,
              expectedBytes: spec.expectedBytes,
              expectedSha256: spec.expectedSha256,
            ),
          );
          if (_isOpStale(token)) return;

          if (verification.ok) {
            final freshStat = await finalFile.stat();
            if (_isOpStale(token)) return;
            await _prefsStore.setVerifiedReceipt(
              TallyVerifiedFileReceipt(
                modelId: spec.id,
                fileName: spec.fileName,
                sizeBytes: spec.expectedBytes,
                modifiedMillis: freshStat.modified.millisecondsSinceEpoch,
                sha256: spec.expectedSha256,
              ),
            );
          } else {
            valid = false;
            corruptKind =
                verification.errorKind ?? TallyModelErrorKind.checksumMismatch;
          }
        }

        if (!valid) {
          await _prefsStore.setVerifiedReceipt(null);
          await _prefsStore.setInstalledSource(null);
          final removed = await _deleteOfficialModelFileSafely(
            finalFile,
            token: token,
          );
          if (_isOpStale(token)) return;
          _emitIfCurrent(
            token,
            value.copyWith(
              stage: TallyModelStage.error,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              installedFilePath: removed ? null : finalFile.path,
              errorKind: removed
                  ? (corruptKind ?? TallyModelErrorKind.checksumMismatch)
                  : TallyModelErrorKind.storageError,
              errorDetail: null,
              preferences: value.preferences.copyWith(installedSource: null),
            ),
          );
          return;
        }

        // Check iOS backup exclusion on both directory and file (M1).
        final excluded = await _ensureExcludedFromBackup(
          modelDir.path,
          filePath: finalFile.path,
        );
        if (_isOpStale(token)) return;
        if (!excluded) {
          _emitIfCurrent(
            token,
            value.copyWith(
              stage: TallyModelStage.error,
              downloadedBytes: length,
              totalBytes: spec.expectedBytes,
              bytesPerSecond: 0.0,
              installedFilePath: finalFile.path,
              errorKind: TallyModelErrorKind.backupExclusionFailed,
              errorDetail: null,
            ),
          );
          return;
        }

        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.ready,
            downloadedBytes: length,
            totalBytes: spec.expectedBytes,
            bytesPerSecond: 0.0,
            installedFilePath: finalFile.path,
            errorKind: null,
            errorDetail: null,
          ),
        );
        return;
      }
    }

    final partFile = _partFileIn(modelDir);
    if (await partFile.exists()) {
      final partLen = await partFile.length();
      if (_isOpStale(token)) return;
      if (partLen > 0 && partLen < spec.expectedBytes) {
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.paused,
            downloadedBytes: partLen,
            totalBytes: spec.expectedBytes,
            bytesPerSecond: 0.0,
            installedFilePath: null,
            errorKind: null,
            errorDetail: null,
          ),
        );
        return;
      }
      await _safeDeleteBestEffort(partFile);
    }

    _emitIfCurrent(
      token,
      value.copyWith(
        stage: TallyModelStage.notDownloaded,
        downloadedBytes: 0,
        totalBytes: spec.expectedBytes,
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
    _emit(
      value.copyWith(preferences: value.preferences.copyWith(enabled: enabled)),
    );
    await _prefsStore.setEnabled(enabled);
  }

  /// Switches the download source mode (Hugging Face / Mirror / Custom).
  Future<void> setSourceMode(TallyDownloadSource mode) async {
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
    await _prefsStore.setSourceMode(mode);
  }

  /// Saves the custom download URL using latest-value serialization so slow
  /// asynchronous persistence never reverts newer keystrokes (L1).
  Future<void> setCustomUrl(String url) {
    if (_disposed) return Future<void>.value();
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
    _pendingCustomUrl = url;
    return _customUrlFlushLoop ??= _drainCustomUrlWrites();
  }

  Future<void> _drainCustomUrlWrites() async {
    try {
      while (!_disposed) {
        final next = _pendingCustomUrl;
        if (next == null) break;
        _pendingCustomUrl = null;
        await _prefsStore.setCustomUrl(next);
      }
    } finally {
      _customUrlFlushLoop = null;
      if (!_disposed && _pendingCustomUrl != null) {
        _customUrlFlushLoop = _drainCustomUrlWrites();
      }
    }
  }

  /// Marks the onboarding banner dismissed (persisted for entry screen).
  Future<void> setDismissedOnboardingBanner(bool dismissed) async {
    if (_disposed) return;
    _emit(
      value.copyWith(
        preferences: value.preferences.copyWith(
          dismissedOnboardingBanner: dismissed,
        ),
      ),
    );
    await _prefsStore.setDismissedOnboardingBanner(dismissed);
  }

  /// Retries iOS iCloud backup exclusion for an already-verified model file
  /// without re-downloading weights (M1).
  Future<bool> retryBackupExclusion() async {
    if (_disposed || _pendingDeletes > 0) return false;
    if (_activeOp != _TallyOpKind.none) return false;
    final installedPath = value.installedFilePath;
    if (installedPath == null) return false;

    _activeOp = _TallyOpKind.initializing;
    final token = ++_opToken;
    var ok = false;
    final future = () async {
      final file = File(installedPath);
      if (!await file.exists()) {
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.notDownloaded,
            downloadedBytes: 0,
            installedFilePath: null,
            errorKind: null,
            errorDetail: null,
          ),
        );
        return;
      }
      final excluded = await _ensureExcludedFromBackup(
        file.parent.path,
        filePath: file.path,
      );
      if (_isOpStale(token)) return;
      if (excluded) {
        ok = true;
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.ready,
            downloadedBytes: value.spec.expectedBytes,
            totalBytes: value.spec.expectedBytes,
            bytesPerSecond: 0.0,
            installedFilePath: file.path,
            errorKind: null,
            errorDetail: null,
          ),
        );
      } else {
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.error,
            bytesPerSecond: 0.0,
            installedFilePath: file.path,
            errorKind: TallyModelErrorKind.backupExclusionFailed,
            errorDetail: null,
          ),
        );
      }
    }();
    _activeOpFuture = future;
    try {
      await future;
    } finally {
      if (identical(_activeOpFuture, future)) {
        _activeOpFuture = null;
        if (_activeOp == _TallyOpKind.initializing) {
          _activeOp = _TallyOpKind.none;
        }
      }
    }
    return ok;
  }

  /// Starts or resumes downloading the pinned model using HTTP `Range`.
  ///
  /// Strictly serialized via [_activeOp] claimed synchronously before any
  /// `await` (H1): double-taps coalesce onto the in-flight Future, and calls
  /// during import/delete/initialization are rejected cleanly.
  Future<void> startDownload() {
    if (_disposed ||
        _pendingDeletes > 0 ||
        value.stage == TallyModelStage.unsupported) {
      return Future<void>.value();
    }
    if (_activeOp == _TallyOpKind.downloading && _activeOpFuture != null) {
      return _activeOpFuture!;
    }
    if (_activeOp != _TallyOpKind.none) {
      return Future<void>.value();
    }

    // If the verified model is already installed and only iCloud backup
    // exclusion failed (M1), retry exclusion without re-downloading.
    if (value.stage == TallyModelStage.error &&
        value.errorKind == TallyModelErrorKind.backupExclusionFailed &&
        value.installedFilePath != null) {
      return retryBackupExclusion().then((_) {});
    }

    _activeOp = _TallyOpKind.downloading;
    _pausing = false;
    _cancelling = false;
    final token = ++_opToken;
    final future = _runDownload(token);
    _activeOpFuture = future;
    return future.whenComplete(() {
      if (identical(_activeOpFuture, future)) {
        _activeOpFuture = null;
        if (_activeOp == _TallyOpKind.downloading) {
          _activeOp = _TallyOpKind.none;
        }
      }
    });
  }

  /// Alias for [startDownload] when resuming from [TallyModelStage.paused].
  Future<void> resumeDownload() => startDownload();

  /// Pauses an active download via [CancelToken], flushing and preserving the
  /// `.part` file for subsequent HTTP `Range` resumption.
  Future<void> pause() async {
    if (_disposed) return;
    if (_activeOp != _TallyOpKind.downloading) return;
    _pausing = true;
    _cancelling = false;
    _cancelToken?.cancel('paused');
    final active = _activeOpFuture;
    if (active != null) {
      await active;
    }
  }

  /// Cancels any active/paused download (or in-flight import) and deletes `.part`.
  Future<void> cancelAndDiscard() async {
    if (_disposed) return;
    if (_activeOp == _TallyOpKind.downloading ||
        _activeOp == _TallyOpKind.importing) {
      _cancelling = true;
      _pausing = false;
      _opToken++;
      _cancelToken?.cancel('cancelled');
      final active = _activeOpFuture;
      if (active != null) {
        await active;
      }
    }
    if (_disposed || _activeOp != _TallyOpKind.none || _pendingDeletes > 0) {
      return;
    }

    _activeOp = _TallyOpKind.deleting;
    final token = ++_opToken;
    final future = () async {
      try {
        final dir = await _resolveModelDirectory(create: false);
        await _safeDeleteBestEffort(_partFileIn(dir));
      } catch (_) {
        // Best-effort cleanup for partial discard.
      }
      if (_isOpStale(token)) return;
      if (value.stage != TallyModelStage.ready &&
          value.stage != TallyModelStage.unsupported) {
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.notDownloaded,
            downloadedBytes: 0,
            bytesPerSecond: 0.0,
            errorKind: null,
            errorDetail: null,
          ),
        );
      }
    }();
    _activeOpFuture = future;
    try {
      await future;
    } finally {
      if (identical(_activeOpFuture, future)) {
        _activeOpFuture = null;
        if (_activeOp == _TallyOpKind.deleting) {
          _activeOp = _TallyOpKind.none;
        }
      }
    }
  }

  Future<void> _runDownload(int token) async {
    final spec = value.spec;
    final prefs = value.preferences;
    final url = spec.resolveUrl(prefs.sourceMode, customUrl: prefs.customUrl);
    if (url == null) {
      _emitIfCurrent(
        token,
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
    } catch (e) {
      _emitIfCurrent(
        token,
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          errorKind: TallyModelErrorKind.storageError,
          errorDetail: e.toString(),
        ),
      );
      return;
    }
    if (_isOpStale(token) || _cancelling || _pausing) return;

    final dirExcluded = await _ensureExcludedFromBackup(modelDir.path);
    if (_isOpStale(token) || _cancelling || _pausing) return;
    if (!dirExcluded) {
      _emitIfCurrent(
        token,
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          errorKind: TallyModelErrorKind.backupExclusionFailed,
          errorDetail: null,
        ),
      );
      return;
    }

    final partFile = _partFileIn(modelDir);
    final finalFile = _finalFileIn(modelDir);

    var existingBytes = 0;
    if (await partFile.exists()) {
      final len = await partFile.length();
      if (_isOpStale(token) || _cancelling || _pausing) return;
      if (len > 0 && len < spec.expectedBytes) {
        existingBytes = len;
      } else {
        await _safeDeleteBestEffort(partFile);
      }
    }

    var retried416 = false;

    _emitIfCurrent(
      token,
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
      if (_isOpStale(token) || _cancelling) {
        await _safeDeleteBestEffort(partFile);
        _emitIfCurrent(
          token,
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
        _emitIfCurrent(
          token,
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

      final cancelToken = CancelToken();
      _cancelToken = cancelToken;

      TallyPartFileWriter? writer;
      StreamIterator<Uint8List>? iterator;
      var writtenBytes = existingBytes;
      var abortedTooLarge = false;
      var streamCompletedCleanly = false;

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
            // H2: Do not buffer error response bodies; accept all status codes
            // here so Dio wires handleResponseStream + cancelToken cancellation
            // onto the underlying HttpClientResponse, allowing us to abort the
            // upstream TCP stream immediately on non-200/206/416 responses.
            receiveDataWhenStatusError: false,
            headers: headers,
            validateStatus: (status) => status != null,
          ),
        );

        final statusCode = response.statusCode ?? 0;
        final responseBody = response.data;
        if (responseBody == null) {
          _cancelRequest(cancelToken, 'empty_body');
          throw DioException(
            requestOptions: response.requestOptions,
            message: 'Empty response stream',
          );
        }

        if (statusCode != 200 && statusCode != 206 && statusCode != 416) {
          _cancelRequest(cancelToken, 'http_$statusCode');
          await _cancelStreamQuietly(responseBody.stream);
          final persistedLen = await partFile.exists()
              ? await partFile.length()
              : 0;
          _emitIfCurrent(
            token,
            value.copyWith(
              stage: TallyModelStage.error,
              downloadedBytes: persistedLen,
              bytesPerSecond: 0.0,
              errorKind: TallyModelErrorKind.httpError,
              errorDetail: 'HTTP $statusCode',
            ),
          );
          return;
        }

        if (statusCode == 416) {
          // H2: Explicitly cancel the upstream Dio request immediately.
          _cancelRequest(cancelToken, 'http_416');
          await _cancelStreamQuietly(responseBody.stream);
          if (_isOpStale(token) || _cancelling) {
            await _safeDeleteBestEffort(partFile);
            _emitIfCurrent(
              token,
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
            _emitIfCurrent(
              token,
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
          if (existingBytes > 0 && !retried416) {
            retried416 = true;
            await _safeDeleteBestEffort(partFile);
            existingBytes = 0;
            _emitIfCurrent(
              token,
              value.copyWith(
                stage: TallyModelStage.downloading,
                downloadedBytes: 0,
                bytesPerSecond: 0.0,
              ),
            );
            continue;
          }
          _emitIfCurrent(
            token,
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
            _cancelRequest(cancelToken, 'invalid_content_range');
            await _cancelStreamQuietly(responseBody.stream);
            await _safeDeleteBestEffort(partFile);
            _emitIfCurrent(
              token,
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
            _cancelRequest(cancelToken, 'content_range_too_large');
            await _cancelStreamQuietly(responseBody.stream);
            await _safeDeleteBestEffort(partFile);
            _emitIfCurrent(
              token,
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
            _cancelRequest(cancelToken, 'content_length_too_large');
            await _cancelStreamQuietly(responseBody.stream);
            await _safeDeleteBestEffort(partFile);
            _emitIfCurrent(
              token,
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

        try {
          writer = await _partFileWriterFactory(partFile, openMode);
        } catch (e) {
          _cancelRequest(cancelToken, 'writer_open_failed');
          await _cancelStreamQuietly(responseBody.stream);
          throw _StorageWriteFailure(e);
        }

        iterator = StreamIterator<Uint8List>(responseBody.stream);
        final cancelFuture = cancelToken.whenCancel.then<Object>(
          (_) => const _CancelledSignal(),
          onError: (_) => const _CancelledSignal(),
        );

        var lastEmitAt = _clock();
        var lastSpeedAt = lastEmitAt;
        var bytesSinceSpeedSample = 0;
        var bytesSinceFlush = 0;
        var smoothedSpeed = 0.0;

        while (true) {
          if (_isOpStale(token) || _cancelling || _pausing) {
            _cancelRequest(cancelToken, 'stopped');
            break;
          }

          final step = await Future.any<Object>([
            iterator.moveNext(),
            cancelFuture,
          ]);
          if (step is _CancelledSignal) {
            break;
          }
          final hasNext = step as bool;
          if (!hasNext) {
            streamCompletedCleanly = true;
            break;
          }

          final chunk = iterator.current;
          if (_isOpStale(token) || _cancelling || _pausing) {
            _cancelRequest(cancelToken, 'stopped');
            break;
          }

          if (writtenBytes + chunk.length > spec.expectedBytes) {
            abortedTooLarge = true;
            _cancelRequest(cancelToken, 'response_too_large');
            break;
          }

          // H3: Sequential backpressured write; any disk-full / I/O error
          // throws immediately, cancels the network request, and reports
          // storageError without ever hanging.
          try {
            await writer.writeChunk(chunk);
            bytesSinceFlush += chunk.length;
            if (bytesSinceFlush >= 2 * 1024 * 1024) {
              bytesSinceFlush = 0;
              await writer.flush();
            }
          } catch (e) {
            _cancelRequest(cancelToken, 'storage_write_failed');
            throw _StorageWriteFailure(e);
          }

          writtenBytes += chunk.length;
          bytesSinceSpeedSample += chunk.length;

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
            _emitIfCurrent(
              token,
              value.copyWith(
                stage: TallyModelStage.downloading,
                downloadedBytes: writtenBytes,
                totalBytes: spec.expectedBytes,
                bytesPerSecond: smoothedSpeed,
              ),
            );
          }
        }

        if (!streamCompletedCleanly) {
          _cancelRequest(cancelToken, 'stream_aborted');
        }
        await _safeCancelIterator(iterator);
        iterator = null;

        // Flush & close writer without swallowing write errors on completion.
        if (abortedTooLarge || _cancelling || _isOpStale(token)) {
          await _safeCloseWriterQuietly(writer);
          writer = null;
        } else {
          try {
            await writer.flush();
            await writer.close();
            writer = null;
          } catch (e) {
            await _safeCloseWriterQuietly(writer);
            writer = null;
            _cancelRequest(cancelToken, 'writer_flush_failed');
            throw _StorageWriteFailure(e);
          }
        }

        if (abortedTooLarge) {
          await _safeDeleteBestEffort(partFile);
          _emitIfCurrent(
            token,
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

        if (_cancelling || _isOpStale(token)) {
          await _safeDeleteBestEffort(partFile);
          _emitIfCurrent(
            token,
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
          _emitIfCurrent(
            token,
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
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.verifying,
            downloadedBytes: writtenBytes,
            totalBytes: spec.expectedBytes,
            bytesPerSecond: 0.0,
          ),
        );

        final verification = await _verifier(
          TallyGgufVerificationRequest(
            path: partFile.path,
            expectedBytes: spec.expectedBytes,
            expectedSha256: spec.expectedSha256,
          ),
        );

        if (_isOpStale(token) || _cancelling) {
          await _safeDeleteBestEffort(partFile);
          return;
        }

        if (!verification.ok) {
          await _safeDeleteBestEffort(partFile);
          _emitIfCurrent(
            token,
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
        if (_isOpStale(token) || _cancelling) {
          await _safeDeleteBestEffort(partFile);
          return;
        }

        await _atomicInstall(
          source: partFile,
          target: finalFile,
          moveSource: true,
        );

        final installedStat = await finalFile.stat();
        final installedSource = TallyInstalledSource.fromDownloadSource(
          prefs.sourceMode,
        );
        await _prefsStore.setVerifiedReceipt(
          TallyVerifiedFileReceipt(
            modelId: spec.id,
            fileName: spec.fileName,
            sizeBytes: spec.expectedBytes,
            modifiedMillis: installedStat.modified.millisecondsSinceEpoch,
            sha256: spec.expectedSha256,
          ),
        );
        await _prefsStore.setInstalledSource(installedSource);

        final excluded = await _ensureExcludedFromBackup(
          modelDir.path,
          filePath: finalFile.path,
        );
        if (_isOpStale(token)) return;
        if (!excluded) {
          _emitIfCurrent(
            token,
            value.copyWith(
              stage: TallyModelStage.error,
              downloadedBytes: spec.expectedBytes,
              totalBytes: spec.expectedBytes,
              bytesPerSecond: 0.0,
              installedFilePath: finalFile.path,
              errorKind: TallyModelErrorKind.backupExclusionFailed,
              errorDetail: null,
              preferences: value.preferences.copyWith(
                installedSource: installedSource,
              ),
            ),
          );
          return;
        }

        _emitIfCurrent(
          token,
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
      } on _StorageWriteFailure catch (e) {
        _cancelRequest(cancelToken, 'storage_error');
        await _safeCancelIterator(iterator);
        await _safeCloseWriterQuietly(writer);
        final persistedLen = await partFile.exists()
            ? await partFile.length()
            : 0;
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.error,
            downloadedBytes: persistedLen,
            bytesPerSecond: 0.0,
            errorKind: TallyModelErrorKind.storageError,
            errorDetail: e.cause.toString(),
          ),
        );
        return;
      } on DioException catch (e) {
        // H2: Always cancel the request token on Dio errors (including 4xx/5xx)
        // so any underlying response stream is immediately terminated.
        _cancelRequest(cancelToken, 'dio_exception');
        final errData = e.response?.data;
        if (errData is ResponseBody) {
          await _cancelStreamQuietly(errData.stream);
        }
        await _safeCancelIterator(iterator);
        await _safeCloseWriterQuietly(writer);

        if (abortedTooLarge) {
          await _safeDeleteBestEffort(partFile);
          _emitIfCurrent(
            token,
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

        if (_cancelling || _isOpStale(token)) {
          await _safeDeleteBestEffort(partFile);
          _emitIfCurrent(
            token,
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
          _emitIfCurrent(
            token,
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
        _emitIfCurrent(
          token,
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
        _cancelRequest(cancelToken, 'unexpected_error');
        await _safeCancelIterator(iterator);
        await _safeCloseWriterQuietly(writer);

        if (abortedTooLarge) {
          await _safeDeleteBestEffort(partFile);
          _emitIfCurrent(
            token,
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
        if (_cancelling || _isOpStale(token)) {
          await _safeDeleteBestEffort(partFile);
          _emitIfCurrent(
            token,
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
          _emitIfCurrent(
            token,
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
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.error,
            downloadedBytes: persistedLen,
            bytesPerSecond: 0.0,
            errorKind: e is FileSystemException
                ? TallyModelErrorKind.storageError
                : TallyModelErrorKind.networkError,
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
  ///
  /// Claims [_activeOp] synchronously BEFORE opening the picker (H1) so no
  /// concurrent download or delete can interleave, and always deletes any
  /// temporary copy in `finally` even if disposed/cancelled while picking (M4).
  Future<void> importLocalFile() {
    if (_disposed ||
        _pendingDeletes > 0 ||
        value.stage == TallyModelStage.unsupported) {
      return Future<void>.value();
    }
    if (_activeOp == _TallyOpKind.importing && _activeOpFuture != null) {
      return _activeOpFuture!;
    }
    if (_activeOp != _TallyOpKind.none) {
      return Future<void>.value();
    }

    _activeOp = _TallyOpKind.importing;
    _cancelling = false;
    final token = ++_opToken;
    final future = _runImport(token);
    _activeOpFuture = future;
    return future.whenComplete(() {
      if (identical(_activeOpFuture, future)) {
        _activeOpFuture = null;
        if (_activeOp == _TallyOpKind.importing) {
          _activeOp = _TallyOpKind.none;
        }
      }
    });
  }

  Future<void> _runImport(int token) async {
    final spec = value.spec;
    TallyPickedFile? picked;
    try {
      picked = await _filePicker.pickGgufFile(maxBytes: spec.expectedBytes);
    } on TallyStorageException catch (e) {
      _emitIfCurrent(
        token,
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
      _emitIfCurrent(
        token,
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          errorKind: TallyModelErrorKind.filePickError,
          errorDetail: e.toString(),
        ),
      );
      return;
    }

    if (picked == null) return;

    final pickedFile = File(picked.path);
    try {
      // M4: Check disposed/stale INSIDE try/finally so a late picker result
      // always deletes its temporary staging copy before returning.
      if (_isOpStale(token) || _cancelling) {
        return;
      }

      final previousStage = value.stage;
      final previousBytes = value.downloadedBytes;
      _emitIfCurrent(
        token,
        value.copyWith(
          stage: TallyModelStage.verifying,
          bytesPerSecond: 0.0,
          errorKind: null,
          errorDetail: null,
        ),
      );

      final verification = await _verifier(
        TallyGgufVerificationRequest(
          path: pickedFile.path,
          expectedBytes: spec.expectedBytes,
          expectedSha256: spec.expectedSha256,
        ),
      );
      if (_isOpStale(token) || _cancelling) return;

      if (!verification.ok) {
        _emitIfCurrent(
          token,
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
      if (_isOpStale(token) || _cancelling) return;
      final finalFile = _finalFileIn(modelDir);

      if (await finalFile.exists()) {
        await _runBeforeDeleteHooks();
      }
      if (_isOpStale(token) || _cancelling) return;

      await _atomicInstall(
        source: pickedFile,
        target: finalFile,
        moveSource: picked.isTemporaryCopy,
      );
      await _safeDeleteBestEffort(_partFileIn(modelDir));

      final installedStat = await finalFile.stat();
      await _prefsStore.setVerifiedReceipt(
        TallyVerifiedFileReceipt(
          modelId: spec.id,
          fileName: spec.fileName,
          sizeBytes: spec.expectedBytes,
          modifiedMillis: installedStat.modified.millisecondsSinceEpoch,
          sha256: spec.expectedSha256,
        ),
      );
      await _prefsStore.setInstalledSource(TallyInstalledSource.localImport);

      final excluded = await _ensureExcludedFromBackup(
        modelDir.path,
        filePath: finalFile.path,
      );
      if (_isOpStale(token)) return;
      if (!excluded) {
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.error,
            downloadedBytes: spec.expectedBytes,
            totalBytes: spec.expectedBytes,
            bytesPerSecond: 0.0,
            installedFilePath: finalFile.path,
            errorKind: TallyModelErrorKind.backupExclusionFailed,
            errorDetail: null,
            preferences: value.preferences.copyWith(
              installedSource: TallyInstalledSource.localImport,
            ),
          ),
        );
        return;
      }

      _emitIfCurrent(
        token,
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
      _emitIfCurrent(
        token,
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          errorKind: TallyModelErrorKind.storageError,
          errorDetail: e.toString(),
        ),
      );
    } finally {
      if (picked.isTemporaryCopy) {
        await _safeDeleteBestEffort(pickedFile);
      }
    }
  }

  /// Safely deletes the installed model and any partial download.
  ///
  /// Cancels and waits for any in-flight initialize/download/import/verify
  /// operation to exit first (H1), invokes all registered before-delete hooks
  /// strictly BEFORE unlinking, never swallows unlink/directory errors, and
  /// returns `true` ONLY when deletion genuinely succeeded (M2).
  Future<bool> deleteModel() {
    if (_disposed) return Future<bool>.value(false);
    if (_activeDeleteFuture != null) {
      return _activeDeleteFuture!;
    }

    _pendingDeletes++;
    // Synchronously invalidate any running op so it cannot commit ready state.
    if (_activeOp != _TallyOpKind.none && _activeOp != _TallyOpKind.deleting) {
      _cancelling = true;
      _pausing = false;
      _opToken++;
      _cancelToken?.cancel('delete_requested');
    }

    final future = _runDeleteSerialized();
    _activeDeleteFuture = future;
    return future.whenComplete(() {
      _pendingDeletes--;
      if (identical(_activeDeleteFuture, future)) {
        _activeDeleteFuture = null;
      }
    });
  }

  Future<bool> _runDeleteSerialized() async {
    // Wait until any previously active op completely finishes and releases
    // its file handles before taking the deleting lock.
    while (_activeOp != _TallyOpKind.none && !_disposed) {
      final active = _activeOpFuture;
      if (active != null) {
        try {
          await active;
        } catch (_) {}
      } else {
        break;
      }
    }
    if (_disposed) return false;

    _activeOp = _TallyOpKind.deleting;
    final token = ++_opToken;
    var deleted = false;
    final opFuture = () async {
      Directory dir;
      try {
        dir = await _resolveModelDirectory(create: false);
      } catch (e) {
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.error,
            bytesPerSecond: 0.0,
            errorKind: TallyModelErrorKind.storageError,
            errorDetail: e.toString(),
          ),
        );
        return;
      }
      if (_isOpStale(token)) return;

      final finalFile = _finalFileIn(dir);
      final partFile = _partFileIn(dir);

      final officialRemoved = await _deleteOfficialModelFileSafely(
        finalFile,
        token: token,
      );
      if (_isOpStale(token)) return;
      if (!officialRemoved) {
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.error,
            bytesPerSecond: 0.0,
            installedFilePath: await finalFile.exists() ? finalFile.path : null,
            errorKind: TallyModelErrorKind.storageError,
            errorDetail: 'Failed to delete installed model file',
          ),
        );
        return;
      }

      if (await partFile.exists()) {
        try {
          await _fileUnlinker(partFile);
        } catch (e) {
          _emitIfCurrent(
            token,
            value.copyWith(
              stage: TallyModelStage.error,
              bytesPerSecond: 0.0,
              errorKind: TallyModelErrorKind.storageError,
              errorDetail: e.toString(),
            ),
          );
          return;
        }
      }

      await _prefsStore.setVerifiedReceipt(null);
      await _prefsStore.setInstalledSource(null);
      if (_isOpStale(token)) return;

      deleted = true;
      _emitIfCurrent(
        token,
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
    }();
    _activeOpFuture = opFuture;
    try {
      await opFuture;
    } finally {
      if (identical(_activeOpFuture, opFuture)) {
        _activeOpFuture = null;
        if (_activeOp == _TallyOpKind.deleting) {
          _activeOp = _TallyOpKind.none;
        }
      }
    }
    return deleted;
  }

  /// Unified safe deletion entry point for the official `.gguf` file (M2).
  ///
  /// Always invokes all before-delete hooks BEFORE unlinking and never swallows
  /// hook or unlink failures.
  Future<bool> _deleteOfficialModelFileSafely(
    File finalFile, {
    required int token,
  }) async {
    try {
      await _runBeforeDeleteHooks();
    } catch (_) {
      return false;
    }
    if (_isOpStale(token)) return false;

    if (!await finalFile.exists()) {
      return true;
    }
    try {
      await _fileUnlinker(finalFile);
      return !await finalFile.exists();
    } catch (_) {
      return false;
    }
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
        await _safeDeleteBestEffort(source);
      }
    } catch (_) {
      await _safeDeleteBestEffort(staging);
      rethrow;
    }
  }

  Future<void> _copyFileStreamed(File source, File destination) async {
    final reader = await source.open(mode: FileMode.read);
    final writer = await _partFileWriterFactory(destination, FileMode.write);
    try {
      while (true) {
        final chunk = await reader.read(256 * 1024);
        if (chunk.isEmpty) break;
        await writer.writeChunk(chunk);
      }
      await writer.flush();
      await writer.close();
    } catch (_) {
      await _safeCloseWriterQuietly(writer);
      rethrow;
    } finally {
      await reader.close();
    }
  }

  /// Applies iCloud backup exclusion to [dirPath] and optional [filePath],
  /// returning `false` if either call returns `false` or throws (M1).
  Future<bool> _ensureExcludedFromBackup(
    String dirPath, {
    String? filePath,
  }) async {
    try {
      final dirOk = await _backupExcluder.excludeFromBackup(dirPath);
      if (!dirOk) return false;
      if (filePath != null) {
        final fileOk = await _backupExcluder.excludeFromBackup(filePath);
        if (!fileOk) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  void _cancelRequest(CancelToken token, String reason) {
    if (!token.isCancelled) {
      token.cancel(reason);
    }
  }

  Future<void> _safeCancelIterator(StreamIterator<Uint8List>? iterator) async {
    if (iterator == null) return;
    try {
      await iterator.cancel();
    } catch (_) {}
  }

  Future<void> _safeCloseWriterQuietly(TallyPartFileWriter? writer) async {
    if (writer == null) return;
    try {
      await writer.close();
    } catch (_) {}
  }

  Future<void> _safeDeleteBestEffort(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  Future<void> _cancelStreamQuietly(Stream<Uint8List> stream) async {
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
    _opToken++;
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
  Future<bool> retryBackupExclusion() => manager.retryBackupExclusion();
  Future<void> startDownload() => manager.startDownload();
  Future<void> resumeDownload() => manager.resumeDownload();
  Future<void> pause() => manager.pause();
  Future<void> cancelAndDiscard() => manager.cancelAndDiscard();
  Future<void> importLocalFile() => manager.importLocalFile();
  Future<bool> deleteModel() => manager.deleteModel();
}
