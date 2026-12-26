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

/// Backpressured chunk writer for `.part` downloads and staged copies.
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
/// live native runtime can close load entry points and `unload()` its `mmap`
/// handle first.
typedef TallyBeforeDeleteHook = Future<void> Function();

/// Hook invoked in a `finally` block once a model deletion or replacement
/// window completes (whether it succeeded, failed, or was cancelled), allowing
/// runtimes to re-open load entry points.
typedef TallyAfterDeleteHook = void Function();

/// Injectable file verifier (defaults to [verifyGgufFileInIsolate]).
typedef TallyGgufVerifier = Future<TallyGgufVerificationResult> Function(
  TallyGgufVerificationRequest request,
);

/// Injectable file deletion hook (defaults to `file.delete()`).
typedef TallyFileUnlinker = Future<void> Function(File file);

/// Injectable source file opener used by bounded streaming copy (defaults to
/// `file.open(mode: FileMode.read)`).
typedef TallySourceFileOpener = Future<RandomAccessFile> Function(File file);

enum _TallyOpKind { none, initializing, downloading, importing, deleting }

class _StorageWriteFailure implements Exception {
  const _StorageWriteFailure(this.cause);
  final Object cause;
}

class _OperationCancelledException implements Exception {
  const _OperationCancelledException();
}

class _FileSizeExceededException implements Exception {
  const _FileSizeExceededException();
}

/// Manages on-demand resumable downloading, streaming Isolate SHA-256
/// verification, iOS iCloud backup exclusion, local `.gguf` import, and safe
/// deletion of the pinned Tally model under strict single-writer and
/// per-directory serialization.
///
/// Assumes single-isolate (application main UI isolate) lifecycle management:
/// per-directory FIFO locks, `.part` ownership generations, and active staging
/// registrations are shared within the Dart isolate.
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
    TallySourceFileOpener? sourceFileOpener,
    TallyGgufVerifier? verifier,
    TallyFileUnlinker? fileUnlinker,
    TallyBeforeDeleteHook? onBeforeDeleteModel,
    this.progressThrottle = const Duration(milliseconds: 100),
    DateTime Function()? clock,
    bool autoInitialize = false,
  }) : _instanceId = ++_nextInstanceId,
       _prefsStore = prefsStore ?? TallyModelPreferencesStore(prefs),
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
       _sourceFileOpener = sourceFileOpener ?? _defaultOpenSourceFile,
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

  static int _nextInstanceId = 0;

  /// Isolate-wide per-physical-directory FIFO lock so a newly created manager
  /// pointing at the same physical model directory (including path aliases such
  /// as `/support/.` or symlinks) never races with another manager's in-flight
  /// operation (M5).
  static final Map<String, Future<void>> _directoryLocks = {};

  /// Isolate-wide `.part` file ownership generation keyed by canonical physical
  /// directory path so a superseded manager or cancellation can never delete
  /// another manager's active/paused `.part` file (M5).
  static final Map<String, int> _partOwnersByDir = {};
  static int _nextPartOwnerGen = 0;

  /// Isolate-wide set of canonical paths for active private staging files so
  /// startup/delete orphan reclamation never touches a live copy (M11).
  static final Set<String> _activeStagingPaths = {};

  /// Isolate-wide monotonic installation epoch keyed by canonical physical
  /// directory path, bumped on every official `.gguf` commit or deletion so a
  /// cancelled operation never restores a stale pre-op `ready` snapshot (M6b).
  static final Map<String, int> _installEpochByDir = {};
  static int _nextInstallEpoch = 0;

  static Future<void> _defaultUnlinkFile(File file) async {
    await file.delete();
  }

  static Future<RandomAccessFile> _defaultOpenSourceFile(File file) =>
      file.open(mode: FileMode.read);

  /// Canonicalizes a directory or file path by first resolving symlinks on the
  /// longest existing raw prefix (BEFORE collapsing lexical `..` segments),
  /// then normalizing any remaining non-existent tail segments (M5b).
  static String _canonicalPath(String rawPath) {
    final absPath = Directory(rawPath).absolute.path;
    final resolved = _resolveLongestExistingPrefix(absPath);
    var canonical = Uri.file(resolved).normalizePath().toFilePath();
    final sep = Platform.pathSeparator;
    while (canonical.length > 1 &&
        (canonical.endsWith(sep) || canonical.endsWith('/'))) {
      canonical = canonical.substring(0, canonical.length - 1);
    }
    return canonical;
  }

  static String _canonicalDirectoryKey(String dirPath) =>
      _canonicalPath(dirPath);

  static String _canonicalFilePath(String filePath) => _canonicalPath(filePath);

  static String _resolveLongestExistingPrefix(String absPath) {
    final sep = Platform.pathSeparator;
    String root;
    String remainder;
    if (Platform.isWindows) {
      final normalizedSeps = absPath.replaceAll('/', '\\');
      final driveMatch = RegExp(r'^[A-Za-z]:\\').firstMatch(normalizedSeps);
      if (driveMatch != null) {
        root = driveMatch.group(0)!;
        remainder = normalizedSeps.substring(root.length);
      } else if (normalizedSeps.startsWith(r'\\')) {
        root = r'\\';
        remainder = normalizedSeps.substring(2);
      } else {
        root = '\\';
        remainder = normalizedSeps.startsWith('\\')
            ? normalizedSeps.substring(1)
            : normalizedSeps;
      }
    } else {
      root = '/';
      remainder = absPath.startsWith('/') ? absPath.substring(1) : absPath;
    }

    final segments = remainder
        .split(RegExp(r'[/\\]+'))
        .where((s) => s.isNotEmpty)
        .toList();

    for (var i = segments.length; i >= 0; i--) {
      final prefix = i == 0
          ? root
          : (root.endsWith(sep)
                ? '$root${segments.sublist(0, i).join(sep)}'
                : '$root$sep${segments.sublist(0, i).join(sep)}');
      try {
        final type = FileSystemEntity.typeSync(prefix, followLinks: true);
        if (type != FileSystemEntityType.notFound) {
          final realPrefix = type == FileSystemEntityType.directory
              ? Directory(prefix).resolveSymbolicLinksSync()
              : File(prefix).resolveSymbolicLinksSync();
          if (i == segments.length) {
            return realPrefix;
          }
          final tail = segments.sublist(i).join(sep);
          return realPrefix.endsWith(sep)
              ? '$realPrefix$tail'
              : '$realPrefix$sep$tail';
        }
      } catch (_) {
        // Walk up if stat/realpath fails on this segment.
      }
    }
    return absPath;
  }

  static Dio _createDefaultDio() => Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(minutes: 10),
      followRedirects: true,
      maxRedirects: 8,
    ),
  );

  final int _instanceId;
  final TallyModelPreferencesStore _prefsStore;
  final Dio _dio;
  final bool _ownsDio;
  final Future<Directory> Function() _supportDirectoryProvider;
  final TallyFilePicker _filePicker;
  final TallyBackupExcluder _backupExcluder;
  final TallyDeviceSupportChecker _deviceSupportChecker;
  final TallyPartFileWriterFactory _partFileWriterFactory;
  final TallySourceFileOpener _sourceFileOpener;
  final TallyGgufVerifier _verifier;
  final TallyFileUnlinker _fileUnlinker;
  final Duration progressThrottle;
  final DateTime Function() _clock;
  final List<TallyBeforeDeleteHook> _beforeDeleteHooks = [];
  final List<TallyAfterDeleteHook> _afterDeleteHooks = [];
  final Map<String, int> _ownedPartGenByDir = {};

  /// Reference-counted critical-section depth while the official `.gguf` file
  /// is being deleted, rolled back, or atomically replaced. Stays `> 0` until
  /// the final [TallyModelState] has been published so newly constructed
  /// runtimes synchronously inherit the suspension gate.
  int _modelAccessSuspensionDepth = 0;

  /// Whether model file access (`load` / `warmUp` / `infer`) is currently
  /// suspended because deletion or replacement is in progress.
  bool get isModelAccessSuspended => _modelAccessSuspensionDepth > 0;

  /// Strict single-writer mutex state. [_activeOp] and [_activeOpFuture] are
  /// ALWAYS published together synchronously via [_startExclusiveOp] BEFORE
  /// any operation body runs (M4).
  _TallyOpKind _activeOp = _TallyOpKind.none;
  Future<void>? _activeOpFuture;
  Future<bool>? _activeDeleteFuture;
  int _opToken = 0;
  int _pendingDeletes = 0;

  /// Tracks whether the current `backupExclusionFailed` error belongs to a
  /// freshly verified official `.gguf` file (as opposed to a pre-download
  /// directory check failure) (H2).
  bool _hasVerifiedPendingBackupExclusion = false;

  /// Tracks the isolate-wide installation epoch and directory key verified by
  /// this manager instance when it last entered `ready` (M6b).
  int? _verifiedInstallEpoch;
  String? _verifiedInstallDirKey;

  CancelToken? _cancelToken;
  bool _pausing = false;
  bool _cancelling = false;
  bool _initialized = false;
  bool _disposed = false;

  /// Latest-value serialization state for `setCustomUrl` (L1).
  String? _pendingCustomUrl;
  Future<void>? _customUrlFlushLoop;

  TallyModelState get state => value;

  bool _isOpStale(int token) => _disposed || _opToken != token;

  /// Publishes [_activeOp] and [_activeOpFuture] synchronously using a
  /// [Completer] BEFORE invoking [body], eliminating synchronous re-entrancy
  /// races when listeners call `deleteModel()` inside `notifyListeners()` (M4).
  Future<T> _startExclusiveOp<T>(
    _TallyOpKind kind,
    Future<T> Function(int token) body,
  ) {
    final done = Completer<void>();
    _activeOp = kind;
    _activeOpFuture = done.future;
    final token = ++_opToken;

    return () async {
      try {
        return await body(token);
      } finally {
        if (identical(_activeOpFuture, done.future)) {
          _activeOpFuture = null;
          _activeOp = _TallyOpKind.none;
        }
        if (!done.isCompleted) {
          done.complete();
        }
      }
    }();
  }

  /// Acquires the isolate-wide FIFO lock for the canonical physical directory
  /// corresponding to [dirPath] (M5).
  Future<T> _withDirectoryLock<T>(
    String dirPath,
    Future<T> Function() action,
  ) async {
    final key = _canonicalDirectoryKey(dirPath);
    final previous = _directoryLocks[key] ?? Future<void>.value();
    final release = Completer<void>();
    final chained = previous.whenComplete(() => release.future);
    _directoryLocks[key] = chained;

    try {
      await previous;
    } catch (_) {}

    try {
      return await action();
    } finally {
      if (!release.isCompleted) {
        release.complete();
      }
      if (identical(_directoryLocks[key], chained)) {
        _directoryLocks.remove(key);
      }
    }
  }

  int _claimPartOwnership(String dirKey) {
    final gen = ++_nextPartOwnerGen;
    _partOwnersByDir[dirKey] = gen;
    _ownedPartGenByDir[dirKey] = gen;
    return gen;
  }

  void _releasePartOwnership(String dirKey, {int? expectedGen}) {
    final currentOwner = _partOwnersByDir[dirKey];
    if (expectedGen != null) {
      if (currentOwner == expectedGen) {
        _partOwnersByDir.remove(dirKey);
      }
      if (_ownedPartGenByDir[dirKey] == expectedGen) {
        _ownedPartGenByDir.remove(dirKey);
      }
      return;
    }
    if (currentOwner == null || currentOwner == _ownedPartGenByDir[dirKey]) {
      _partOwnersByDir.remove(dirKey);
    }
    _ownedPartGenByDir.remove(dirKey);
  }

  bool _canDeletePart(String dirKey, {int? expectedGen}) {
    final currentOwner = _partOwnersByDir[dirKey];
    if (expectedGen != null) {
      return currentOwner == null || currentOwner == expectedGen;
    }
    if (currentOwner == null) return true;
    return _ownedPartGenByDir[dirKey] == currentOwner;
  }

  Future<void> _deleteOwnedPartBestEffort(
    String dirKey,
    File partFile, {
    int? expectedGen,
  }) async {
    if (!_canDeletePart(dirKey, expectedGen: expectedGen)) return;
    await _safeDeleteBestEffort(partFile);
    _releasePartOwnership(dirKey, expectedGen: expectedGen);
  }

  /// Reclaims unowned `<fileName>.staging.*` files left behind by interrupted
  /// imports for this model spec inside [modelDir]. Must be called while
  /// holding [_withDirectoryLock] (M11).
  ///
  /// Returns `true` when all unowned orphan staging files were removed cleanly,
  /// or `false` if any best-effort unlink failed (when [failOnError] is false).
  Future<bool> _reclaimOrphanStagingFiles(
    Directory modelDir, {
    bool failOnError = false,
  }) async {
    if (!await modelDir.exists()) return true;
    var allReclaimed = true;
    final prefix = '${value.spec.fileName}.staging.';
    final sep = Platform.pathSeparator;
    await for (final entity in modelDir.list(followLinks: false)) {
      if (entity is! File) continue;
      final path = entity.path;
      final lastSep = path.lastIndexOf(sep);
      final name = lastSep >= 0 ? path.substring(lastSep + 1) : path;
      if (!name.startsWith(prefix)) continue;
      if (_activeStagingPaths.contains(_canonicalFilePath(path))) continue;
      if (failOnError) {
        await _fileUnlinker(entity);
      } else {
        try {
          await _fileUnlinker(entity);
        } catch (_) {
          allReclaimed = false;
        }
      }
    }
    return allReclaimed;
  }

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

  /// Registers paired lifecycle hooks that bracket the entire model file
  /// deletion/replacement window (`onBeginDelete` before unlinking/renaming,
  /// `onEndDelete` guaranteed in a `finally` block once finished).
  void addDeleteLifecycleHooks({
    required TallyBeforeDeleteHook onBeginDelete,
    required TallyAfterDeleteHook onEndDelete,
  }) {
    addBeforeDeleteHook(onBeginDelete);
    if (!_afterDeleteHooks.contains(onEndDelete)) {
      _afterDeleteHooks.add(onEndDelete);
    }
  }

  void removeDeleteLifecycleHooks({
    required TallyBeforeDeleteHook onBeginDelete,
    required TallyAfterDeleteHook onEndDelete,
  }) {
    removeBeforeDeleteHook(onBeginDelete);
    _afterDeleteHooks.remove(onEndDelete);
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

  File _privateStagingFileIn(Directory dir, int token) => File(
    '${dir.path}${Platform.pathSeparator}'
    '${value.spec.fileName}.staging.$_instanceId.$token',
  );

  /// Inspects device support and existing files on disk to populate initial
  /// state (`ready`, `paused`, `notDownloaded`, `error`, or `unsupported`).
  ///
  /// Always performs real streaming Isolate SHA-256 verification of any
  /// existing `.gguf` file before publishing `ready` (H1), and guards all
  /// storage/preference operations against uncaught exceptions (M7).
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
    return _startExclusiveOp<void>(_TallyOpKind.initializing, _runInitialize);
  }

  Future<void> _runInitialize(int token) async {
    try {
      final support = await _deviceSupportChecker.checkSupport();
      if (_isOpStale(token)) return;
      if (!support.supported) {
        _hasVerifiedPendingBackupExclusion = false;
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.unsupported,
            installedFilePath: null,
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
      } catch (e) {
        _initialized = false;
        _hasVerifiedPendingBackupExclusion = false;
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.error,
            bytesPerSecond: 0.0,
            installedFilePath: null,
            errorKind: TallyModelErrorKind.storageError,
            errorDetail: e.toString(),
          ),
        );
        return;
      }
      if (_isOpStale(token)) return;

      await _withDirectoryLock<void>(modelDir.path, () async {
        if (_isOpStale(token)) return;
        final dirKey = _canonicalDirectoryKey(modelDir.path);
        // M11: Reclaim any orphan staging files left by interrupted imports
        // for this model while holding the directory lock. If any orphan unlink
        // fails, reset `_initialized = false` so a future plain `initialize()`
        // retries reclamation once permissions recover.
        final allOrphansReclaimed = await _reclaimOrphanStagingFiles(modelDir);
        if (!allOrphansReclaimed) {
          _initialized = false;
        }
        if (_isOpStale(token)) return;

        final spec = value.spec;
        final finalFile = _finalFileIn(modelDir);

        if (await finalFile.exists()) {
          final stat = await finalFile.stat();
          if (_isOpStale(token)) return;

          final length = stat.size;
          if (length != spec.expectedBytes) {
            _hasVerifiedPendingBackupExclusion = false;
            final removed = await _deleteOfficialModelFileSafely(
              finalFile,
              token: token,
            );
            if (_isOpStale(token)) return;
            if (!removed) {
              // M7: Reset _initialized so plain initialize() can retry once
              // storage permissions recover.
              _initialized = false;
              // H2: Never preserve an unverified/corrupt path in installedFilePath.
              _emitIfCurrent(
                token,
                value.copyWith(
                  stage: TallyModelStage.error,
                  downloadedBytes: 0,
                  bytesPerSecond: 0.0,
                  installedFilePath: null,
                  errorKind: TallyModelErrorKind.storageError,
                  errorDetail: 'Unable to remove invalid model file',
                ),
              );
              return;
            }
            // M7: Clear persisted metadata only AFTER deletion succeeded.
            await _trySetVerifiedReceipt(null);
            await _trySetInstalledSource(null);
            if (_isOpStale(token)) return;
            _emitIfCurrent(
              token,
              value.copyWith(
                preferences: value.preferences.copyWith(installedSource: null),
              ),
            );
          } else {
            // H1: Always stream-verify real file bytes (GGUF magic, exact size,
            // and pinned SHA-256) on cold start before publishing `ready`.
            _emitIfCurrent(
              token,
              value.copyWith(
                stage: TallyModelStage.verifying,
                downloadedBytes: length,
                totalBytes: spec.expectedBytes,
                bytesPerSecond: 0.0,
                installedFilePath: null,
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

            if (!verification.ok) {
              _hasVerifiedPendingBackupExclusion = false;
              final removed = await _deleteOfficialModelFileSafely(
                finalFile,
                token: token,
              );
              if (_isOpStale(token)) return;
              if (removed) {
                await _trySetVerifiedReceipt(null);
                await _trySetInstalledSource(null);
              } else {
                // M7: Reset _initialized so plain initialize() can retry cleanup.
                _initialized = false;
              }
              if (_isOpStale(token)) return;
              _emitIfCurrent(
                token,
                value.copyWith(
                  stage: TallyModelStage.error,
                  downloadedBytes: 0,
                  bytesPerSecond: 0.0,
                  installedFilePath: null,
                  errorKind: removed
                      ? (verification.errorKind ??
                            TallyModelErrorKind.checksumMismatch)
                      : TallyModelErrorKind.storageError,
                  errorDetail: null,
                  preferences: removed
                      ? value.preferences.copyWith(installedSource: null)
                      : value.preferences,
                ),
              );
              return;
            }

            // Verification passed; refresh receipt safely (M7).
            final freshStat = await finalFile.stat();
            if (_isOpStale(token)) return;
            final receiptSaved = await _trySetVerifiedReceipt(
              TallyVerifiedFileReceipt(
                modelId: spec.id,
                fileName: spec.fileName,
                sizeBytes: spec.expectedBytes,
                modifiedMillis: freshStat.modified.millisecondsSinceEpoch,
                sha256: spec.expectedSha256,
              ),
            );
            if (_isOpStale(token)) return;
            if (!receiptSaved) {
              _initialized = false;
              _hasVerifiedPendingBackupExclusion = false;
              _emitIfCurrent(
                token,
                value.copyWith(
                  stage: TallyModelStage.error,
                  downloadedBytes: length,
                  totalBytes: spec.expectedBytes,
                  bytesPerSecond: 0.0,
                  installedFilePath: null,
                  errorKind: TallyModelErrorKind.storageError,
                  errorDetail: 'Failed to persist model verification receipt',
                ),
              );
              return;
            }

            // Check iOS backup exclusion on both directory and verified file (M1).
            final excluded = await _ensureExcludedFromBackup(
              modelDir.path,
              filePath: finalFile.path,
            );
            if (_isOpStale(token)) return;
            if (!excluded) {
              _initialized = false;
              _hasVerifiedPendingBackupExclusion = true;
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

            _hasVerifiedPendingBackupExclusion = false;
            _verifiedInstallEpoch = _installEpochByDir[dirKey] ??=
                ++_nextInstallEpoch;
            _verifiedInstallDirKey = dirKey;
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
            _claimPartOwnership(dirKey);
            _hasVerifiedPendingBackupExclusion = false;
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
          await _deleteOwnedPartBestEffort(dirKey, partFile);
        }

        _hasVerifiedPendingBackupExclusion = false;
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
      });
    } catch (e) {
      // M7: Never escape or leave initialize stuck in `verifying`; allow retry.
      _initialized = false;
      _hasVerifiedPendingBackupExclusion = false;
      _emitIfCurrent(
        token,
        value.copyWith(
          stage: TallyModelStage.error,
          downloadedBytes: 0,
          bytesPerSecond: 0.0,
          installedFilePath: null,
          errorKind: TallyModelErrorKind.storageError,
          errorDetail: e.toString(),
        ),
      );
    }
  }

  /// Toggles whether on-device smart fill is enabled (persisted).
  Future<void> setEnabled(bool enabled) async {
    if (_disposed) return;
    _emit(
      value.copyWith(preferences: value.preferences.copyWith(enabled: enabled)),
    );
    try {
      await _prefsStore.setEnabled(enabled);
    } catch (_) {}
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
    try {
      await _prefsStore.setSourceMode(mode);
    } catch (_) {}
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
        try {
          await _prefsStore.setCustomUrl(next);
        } catch (_) {}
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
    try {
      await _prefsStore.setDismissedOnboardingBanner(dismissed);
    } catch (_) {}
  }

  /// Retries iOS iCloud backup exclusion for an installed official `.gguf` file
  /// after re-verifying its actual bytes (GGUF magic, exact length, SHA-256)
  /// so an unverified or damaged file can NEVER be promoted to `ready` (H2).
  Future<bool> retryBackupExclusion() {
    if (_disposed || _pendingDeletes > 0) return Future<bool>.value(false);
    if (_activeOp != _TallyOpKind.none) return Future<bool>.value(false);

    return _startExclusiveOp<bool>(_TallyOpKind.initializing, (
      int token,
    ) async {
      try {
        final modelDir = await _resolveModelDirectory(create: false);
        if (_isOpStale(token)) return false;

        return await _withDirectoryLock<bool>(modelDir.path, () async {
          if (_isOpStale(token)) return false;
          final spec = value.spec;
          final finalFile = _finalFileIn(modelDir);
          if (!await finalFile.exists()) {
            _hasVerifiedPendingBackupExclusion = false;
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
            return false;
          }

          // H2: Always re-verify real file bytes before promoting to `ready`.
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
              path: finalFile.path,
              expectedBytes: spec.expectedBytes,
              expectedSha256: spec.expectedSha256,
            ),
          );
          if (_isOpStale(token)) return false;

          if (!verification.ok) {
            _hasVerifiedPendingBackupExclusion = false;
            final removed = await _deleteOfficialModelFileSafely(
              finalFile,
              token: token,
            );
            if (_isOpStale(token)) return false;
            if (removed) {
              await _trySetVerifiedReceipt(null);
              await _trySetInstalledSource(null);
            }
            _emitIfCurrent(
              token,
              value.copyWith(
                stage: TallyModelStage.error,
                downloadedBytes: 0,
                bytesPerSecond: 0.0,
                installedFilePath: null,
                errorKind: removed
                    ? (verification.errorKind ??
                          TallyModelErrorKind.checksumMismatch)
                    : TallyModelErrorKind.storageError,
                errorDetail: null,
                preferences: removed
                    ? value.preferences.copyWith(installedSource: null)
                    : value.preferences,
              ),
            );
            return false;
          }

          final excluded = await _ensureExcludedFromBackup(
            modelDir.path,
            filePath: finalFile.path,
          );
          if (_isOpStale(token)) return false;
          if (!excluded) {
            _hasVerifiedPendingBackupExclusion = true;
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
              ),
            );
            return false;
          }

          _hasVerifiedPendingBackupExclusion = false;
          final dirKey = _canonicalDirectoryKey(modelDir.path);
          _verifiedInstallEpoch = _installEpochByDir[dirKey] ??=
              ++_nextInstallEpoch;
          _verifiedInstallDirKey = dirKey;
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
            ),
          );
          return true;
        });
      } catch (e) {
        _hasVerifiedPendingBackupExclusion = false;
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.error,
            bytesPerSecond: 0.0,
            installedFilePath: null,
            errorKind: TallyModelErrorKind.storageError,
            errorDetail: e.toString(),
          ),
        );
        return false;
      }
    });
  }

  /// Starts or resumes downloading the pinned model using HTTP `Range`.
  ///
  /// Strictly serialized via [_startExclusiveOp] before any `await` (H1/M4):
  /// double-taps coalesce onto the in-flight Future, and calls during
  /// import/delete/initialization are rejected cleanly.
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

    // H2: Only shortcut to retryBackupExclusion when a verified official model
    // is genuinely pending backup exclusion — never after a pre-download dir
    // failure or failed bad-file deletion.
    if (_hasVerifiedPendingBackupExclusion &&
        value.stage == TallyModelStage.error &&
        value.errorKind == TallyModelErrorKind.backupExclusionFailed &&
        value.installedFilePath != null) {
      return retryBackupExclusion().then((_) {});
    }

    _pausing = false;
    _cancelling = false;
    return _startExclusiveOp<void>(_TallyOpKind.downloading, _runDownload);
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

  /// Cancels any active/paused download (or in-flight import) and deletes any
  /// owned `.part` file without racing another manager on the same directory.
  ///
  /// When an active download/import is running, cancellation is consumed by
  /// that operation BEFORE it releases the directory lock (M5/M6): pre-commit
  /// cancellations restore an operable state (never leaving the UI stuck in
  /// `downloading`/`verifying`), while post-commit cancellations roll back via
  /// unified safe deletion and never overwrite a rollback/directory error with
  /// `notDownloaded`.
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
      // M5/M6: Active operation cleaned up inside its existing directory lock
      // and emitted its exact terminal state (or rollback error). Never queue
      // a second directory lock acquisition or overwrite that terminal state.
      return;
    }
    if (_disposed || _activeOp != _TallyOpKind.none || _pendingDeletes > 0) {
      return;
    }

    await _startExclusiveOp<void>(_TallyOpKind.deleting, (int token) async {
      Directory dir;
      try {
        dir = await _resolveModelDirectory(create: false);
      } catch (e) {
        // M6: Never infer the official file is absent when directory lookup fails.
        if (value.stage != TallyModelStage.ready &&
            value.stage != TallyModelStage.unsupported) {
          _hasVerifiedPendingBackupExclusion = false;
          _emitIfCurrent(
            token,
            value.copyWith(
              stage: TallyModelStage.error,
              bytesPerSecond: 0.0,
              installedFilePath: null,
              errorKind: TallyModelErrorKind.storageError,
              errorDetail: e.toString(),
            ),
          );
        }
        return;
      }
      if (_isOpStale(token)) return;
      final dirKey = _canonicalDirectoryKey(dir.path);
      await _withDirectoryLock<void>(dir.path, () async {
        if (_isOpStale(token)) return;
        await _deleteOwnedPartBestEffort(dirKey, _partFileIn(dir));
        bool officialExists;
        try {
          officialExists = await _finalFileIn(dir).exists();
        } catch (e) {
          if (_isOpStale(token)) return;
          if (value.stage != TallyModelStage.ready &&
              value.stage != TallyModelStage.unsupported) {
            _hasVerifiedPendingBackupExclusion = false;
            _emitIfCurrent(
              token,
              value.copyWith(
                stage: TallyModelStage.error,
                bytesPerSecond: 0.0,
                installedFilePath: null,
                errorKind: TallyModelErrorKind.storageError,
                errorDetail: e.toString(),
              ),
            );
          }
          return;
        }
        if (_isOpStale(token)) return;
        if (!officialExists &&
            value.stage != TallyModelStage.ready &&
            value.stage != TallyModelStage.unsupported) {
          _hasVerifiedPendingBackupExclusion = false;
          _emitIfCurrent(
            token,
            value.copyWith(
              stage: TallyModelStage.notDownloaded,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              installedFilePath: null,
              errorKind: null,
              errorDetail: null,
            ),
          );
        }
      });
    });
  }

  Future<bool> _isPreOpReadyStillValidLocked({
    required Directory modelDir,
    required String dirKey,
    required int? preOpInstallEpoch,
    required String? preOpInstallDirKey,
  }) async {
    if (preOpInstallEpoch == null || preOpInstallDirKey != dirKey) {
      return false;
    }
    if (_installEpochByDir[dirKey] != preOpInstallEpoch) {
      return false;
    }
    final finalFile = _finalFileIn(modelDir);
    if (!await finalFile.exists()) {
      return false;
    }
    final stat = await finalFile.stat();
    return stat.size == value.spec.expectedBytes;
  }

  Future<void> _emitCancelledDownloadState({
    required Directory modelDir,
    required String dirKey,
    required TallyModelState preOpState,
    required bool preOpHasVerifiedPendingBackup,
    required int? preOpInstallEpoch,
    required String? preOpInstallDirKey,
  }) async {
    if (_disposed || _pendingDeletes > 0) return;
    bool officialExists;
    try {
      officialExists = await _finalFileIn(modelDir).exists();
    } catch (e) {
      _initialized = false;
      _verifiedInstallEpoch = null;
      _verifiedInstallDirKey = null;
      _hasVerifiedPendingBackupExclusion = false;
      _emit(
        value.copyWith(
          stage: TallyModelStage.error,
          downloadedBytes: 0,
          bytesPerSecond: 0.0,
          installedFilePath: null,
          errorKind: TallyModelErrorKind.storageError,
          errorDetail: e.toString(),
        ),
      );
      return;
    }
    if (_disposed || _pendingDeletes > 0) return;
    if (officialExists) {
      if (preOpState.stage == TallyModelStage.ready) {
        final stillValid = await _isPreOpReadyStillValidLocked(
          modelDir: modelDir,
          dirKey: dirKey,
          preOpInstallEpoch: preOpInstallEpoch,
          preOpInstallDirKey: preOpInstallDirKey,
        );
        if (_disposed || _pendingDeletes > 0) return;
        if (stillValid) {
          _hasVerifiedPendingBackupExclusion = preOpHasVerifiedPendingBackup;
          _emit(
            preOpState.copyWith(
              bytesPerSecond: 0.0,
              preferences: value.preferences,
            ),
          );
          return;
        }
        // M6b: Official file on disk no longer matches the prior verified
        // installation epoch; do not restore stale ready and force re-check.
        _initialized = false;
        _verifiedInstallEpoch = null;
        _verifiedInstallDirKey = null;
        _hasVerifiedPendingBackupExclusion = false;
        _emit(
          value.copyWith(
            stage: TallyModelStage.notDownloaded,
            downloadedBytes: 0,
            bytesPerSecond: 0.0,
            installedFilePath: null,
            errorKind: null,
            errorDetail: null,
          ),
        );
        return;
      } else if (preOpState.stage == TallyModelStage.error) {
        _hasVerifiedPendingBackupExclusion = preOpHasVerifiedPendingBackup;
        _emit(
          preOpState.copyWith(
            downloadedBytes: 0,
            bytesPerSecond: 0.0,
            preferences: value.preferences,
          ),
        );
      } else {
        _hasVerifiedPendingBackupExclusion = false;
        _emit(
          value.copyWith(
            stage: TallyModelStage.error,
            downloadedBytes: 0,
            bytesPerSecond: 0.0,
            installedFilePath: null,
            errorKind: TallyModelErrorKind.storageError,
            errorDetail: 'Existing model file prevents discarding state',
          ),
        );
      }
      return;
    }

    if (preOpState.stage == TallyModelStage.ready) {
      _initialized = false;
      _verifiedInstallEpoch = null;
      _verifiedInstallDirKey = null;
    }
    _hasVerifiedPendingBackupExclusion = false;
    _emit(
      value.copyWith(
        stage: TallyModelStage.notDownloaded,
        downloadedBytes: 0,
        bytesPerSecond: 0.0,
        installedFilePath: null,
        errorKind: null,
        errorDetail: null,
      ),
    );
  }

  /// Restores an operable state after a pre-commit import cancellation while
  /// holding [_withDirectoryLock] for [modelDir], verifying disk state and
  /// installation epoch before ever restoring `ready` (M6b).
  Future<void> _emitCancelledImportStateLocked({
    required Directory modelDir,
    required String dirKey,
    required TallyModelState preOpState,
    required bool preOpHasVerifiedPendingBackup,
    required int? preOpInstallEpoch,
    required String? preOpInstallDirKey,
  }) async {
    if (_disposed || _pendingDeletes > 0) return;
    if (preOpState.stage == TallyModelStage.ready) {
      try {
        final stillValid = await _isPreOpReadyStillValidLocked(
          modelDir: modelDir,
          dirKey: dirKey,
          preOpInstallEpoch: preOpInstallEpoch,
          preOpInstallDirKey: preOpInstallDirKey,
        );
        if (_disposed || _pendingDeletes > 0) return;
        if (stillValid) {
          _hasVerifiedPendingBackupExclusion = preOpHasVerifiedPendingBackup;
          _emit(
            preOpState.copyWith(
              bytesPerSecond: 0.0,
              preferences: value.preferences,
            ),
          );
          return;
        }
      } catch (e) {
        if (_disposed || _pendingDeletes > 0) return;
        _initialized = false;
        _verifiedInstallEpoch = null;
        _verifiedInstallDirKey = null;
        _hasVerifiedPendingBackupExclusion = false;
        _emit(
          value.copyWith(
            stage: TallyModelStage.error,
            downloadedBytes: 0,
            bytesPerSecond: 0.0,
            installedFilePath: null,
            errorKind: TallyModelErrorKind.storageError,
            errorDetail: e.toString(),
          ),
        );
        return;
      }
      // M6b: Official file is missing or replaced since preOpState was captured.
      _initialized = false;
      _verifiedInstallEpoch = null;
      _verifiedInstallDirKey = null;
      _hasVerifiedPendingBackupExclusion = false;
      _emit(
        value.copyWith(
          stage: TallyModelStage.notDownloaded,
          downloadedBytes: 0,
          bytesPerSecond: 0.0,
          installedFilePath: null,
          errorKind: null,
          errorDetail: null,
        ),
      );
      return;
    }

    if (preOpState.stage == TallyModelStage.paused) {
      try {
        final partFile = _partFileIn(modelDir);
        if (await partFile.exists()) {
          final len = await partFile.length();
          if (_disposed || _pendingDeletes > 0) return;
          if (len > 0 && len < value.spec.expectedBytes) {
            _hasVerifiedPendingBackupExclusion = false;
            _emit(
              preOpState.copyWith(
                stage: TallyModelStage.paused,
                downloadedBytes: len,
                bytesPerSecond: 0.0,
                preferences: value.preferences,
              ),
            );
            return;
          }
        }
      } catch (_) {}
      if (_disposed || _pendingDeletes > 0) return;
      _initialized = false;
      _hasVerifiedPendingBackupExclusion = false;
      _emit(
        value.copyWith(
          stage: TallyModelStage.notDownloaded,
          downloadedBytes: 0,
          bytesPerSecond: 0.0,
          installedFilePath: null,
          errorKind: null,
          errorDetail: null,
        ),
      );
      return;
    }

    if (preOpState.stage == TallyModelStage.error &&
        preOpHasVerifiedPendingBackup) {
      try {
        final exists = await _finalFileIn(modelDir).exists();
        if (_disposed || _pendingDeletes > 0) return;
        if (!exists) {
          _initialized = false;
          _hasVerifiedPendingBackupExclusion = false;
          _emit(
            value.copyWith(
              stage: TallyModelStage.notDownloaded,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              installedFilePath: null,
              errorKind: null,
              errorDetail: null,
            ),
          );
          return;
        }
      } catch (_) {}
    }

    _hasVerifiedPendingBackupExclusion = preOpHasVerifiedPendingBackup;
    _emit(
      preOpState.copyWith(bytesPerSecond: 0.0, preferences: value.preferences),
    );
  }

  /// Fallback pre-commit import cancellation handler when cancelled before
  /// entering [_withDirectoryLock]. Resolves the model directory and verifies
  /// disk state under the lock before restoring `ready` (M6b).
  Future<void> _emitCancelledImportStateOutsideLock({
    required TallyModelState preOpState,
    required bool preOpHasVerifiedPendingBackup,
    required int? preOpInstallEpoch,
    required String? preOpInstallDirKey,
    Directory? resolvedModelDir,
  }) async {
    if (_disposed || _pendingDeletes > 0) return;
    if (preOpState.stage == TallyModelStage.ready ||
        preOpState.stage == TallyModelStage.paused ||
        preOpHasVerifiedPendingBackup) {
      Directory? dir = resolvedModelDir;
      if (dir == null) {
        try {
          dir = await _resolveModelDirectory(create: false);
        } catch (e) {
          if (_disposed || _pendingDeletes > 0) return;
          _initialized = false;
          _verifiedInstallEpoch = null;
          _verifiedInstallDirKey = null;
          _hasVerifiedPendingBackupExclusion = false;
          _emit(
            value.copyWith(
              stage: TallyModelStage.error,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              installedFilePath: null,
              errorKind: TallyModelErrorKind.storageError,
              errorDetail: e.toString(),
            ),
          );
          return;
        }
      }
      if (_disposed || _pendingDeletes > 0) return;
      final targetDir = dir;
      final dirKey = _canonicalDirectoryKey(targetDir.path);
      await _withDirectoryLock<void>(targetDir.path, () async {
        await _emitCancelledImportStateLocked(
          modelDir: targetDir,
          dirKey: dirKey,
          preOpState: preOpState,
          preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
          preOpInstallEpoch: preOpInstallEpoch,
          preOpInstallDirKey: preOpInstallDirKey,
        );
      });
      return;
    }

    _hasVerifiedPendingBackupExclusion = preOpHasVerifiedPendingBackup;
    _emit(
      preOpState.copyWith(bytesPerSecond: 0.0, preferences: value.preferences),
    );
  }

  Future<void> _runDownload(int token) async {
    final preOpState = value;
    final preOpHasVerifiedPendingBackup = _hasVerifiedPendingBackupExclusion;
    final preOpInstallEpoch = _verifiedInstallEpoch;
    final preOpInstallDirKey = _verifiedInstallDirKey;
    final spec = value.spec;
    final prefs = value.preferences;
    final url = spec.resolveUrl(prefs.sourceMode, customUrl: prefs.customUrl);
    if (url == null) {
      _hasVerifiedPendingBackupExclusion = false;
      _emitIfCurrent(
        token,
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          installedFilePath: null,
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
      if (_disposed || _pendingDeletes > 0) return;
      _hasVerifiedPendingBackupExclusion = false;
      _emit(
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          installedFilePath: null,
          errorKind: TallyModelErrorKind.storageError,
          errorDetail: e.toString(),
        ),
      );
      return;
    }
    if (_disposed || _pendingDeletes > 0 || _pausing) return;

    await _withDirectoryLock<void>(modelDir.path, () async {
      final dirKey = _canonicalDirectoryKey(modelDir.path);
      if (_isOpStale(token) || _cancelling) {
        await _deleteOwnedPartBestEffort(dirKey, _partFileIn(modelDir));
        await _emitCancelledDownloadState(
          modelDir: modelDir,
          dirKey: dirKey,
          preOpState: preOpState,
          preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
          preOpInstallEpoch: preOpInstallEpoch,
          preOpInstallDirKey: preOpInstallDirKey,
        );
        return;
      }
      if (_pausing) return;
      await _runDownloadLocked(
        token: token,
        dirKey: dirKey,
        modelDir: modelDir,
        spec: spec,
        prefs: prefs,
        url: url,
        preOpState: preOpState,
        preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
        preOpInstallEpoch: preOpInstallEpoch,
        preOpInstallDirKey: preOpInstallDirKey,
      );
    });
  }

  Future<void> _runDownloadLocked({
    required int token,
    required String dirKey,
    required Directory modelDir,
    required TallyModelSpec spec,
    required TallyModelPreferences prefs,
    required String url,
    required TallyModelState preOpState,
    required bool preOpHasVerifiedPendingBackup,
    required int? preOpInstallEpoch,
    required String? preOpInstallDirKey,
  }) async {
    final partFile = _partFileIn(modelDir);
    final finalFile = _finalFileIn(modelDir);
    int? claimedPartOwnerGen;

    Future<void> finishCancelledBeforeCommit() async {
      await _deleteOwnedPartBestEffort(
        dirKey,
        partFile,
        expectedGen: claimedPartOwnerGen,
      );
      await _emitCancelledDownloadState(
        modelDir: modelDir,
        dirKey: dirKey,
        preOpState: preOpState,
        preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
        preOpInstallEpoch: preOpInstallEpoch,
        preOpInstallDirKey: preOpInstallDirKey,
      );
    }

    final dirExcluded = await _ensureExcludedFromBackup(modelDir.path);
    if (_isOpStale(token) || _cancelling) {
      await finishCancelledBeforeCommit();
      return;
    }
    if (_pausing) return;
    if (!dirExcluded) {
      // H2: Pre-download directory exclusion failure is NOT a verified model
      // pending backup retry; explicitly clear installedFilePath.
      _hasVerifiedPendingBackupExclusion = false;
      _emitIfCurrent(
        token,
        value.copyWith(
          stage: TallyModelStage.error,
          bytesPerSecond: 0.0,
          installedFilePath: null,
          errorKind: TallyModelErrorKind.backupExclusionFailed,
          errorDetail: null,
        ),
      );
      return;
    }

    claimedPartOwnerGen = _claimPartOwnership(dirKey);

    var existingBytes = 0;
    if (await partFile.exists()) {
      final len = await partFile.length();
      if (_isOpStale(token) || _cancelling) {
        await finishCancelledBeforeCommit();
        return;
      }
      if (_pausing) return;
      if (len > 0 && len < spec.expectedBytes) {
        existingBytes = len;
      } else {
        await _safeDeleteBestEffort(partFile);
      }
    }

    var retried416 = false;

    _hasVerifiedPendingBackupExclusion = false;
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
        await finishCancelledBeforeCommit();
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
      StreamSubscription<Uint8List>? subscription;
      Future<void>? inFlightWrite;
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
            // H2: Never buffer error bodies; accept all status codes so Dio
            // attaches handleResponseStream + cancelToken onto HttpClientResponse.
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
          // M6a: Check cancellation/pause AFTER async stream cleanup so a
          // concurrent cancelAndDiscard() never leaves `downloading` or `.part`.
          if (_isOpStale(token) || _cancelling) {
            await finishCancelledBeforeCommit();
            return;
          }
          if (_pausing) {
            final persistedLen = await partFile.exists()
                ? await partFile.length()
                : 0;
            if (_isOpStale(token) || _cancelling) {
              await finishCancelledBeforeCommit();
              return;
            }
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
          if (_isOpStale(token) || _cancelling) {
            await finishCancelledBeforeCommit();
            return;
          }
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
          _cancelRequest(cancelToken, 'http_416');
          await _cancelStreamQuietly(responseBody.stream);
          if (_isOpStale(token) || _cancelling) {
            await finishCancelledBeforeCommit();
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
            if (_isOpStale(token) || _cancelling) {
              await finishCancelledBeforeCommit();
              return;
            }
            await _deleteOwnedPartBestEffort(
              dirKey,
              partFile,
              expectedGen: claimedPartOwnerGen,
            );
            if (_isOpStale(token) || _cancelling) {
              await finishCancelledBeforeCommit();
              return;
            }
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
            if (_isOpStale(token) || _cancelling) {
              await finishCancelledBeforeCommit();
              return;
            }
            await _deleteOwnedPartBestEffort(
              dirKey,
              partFile,
              expectedGen: claimedPartOwnerGen,
            );
            if (_isOpStale(token) || _cancelling) {
              await finishCancelledBeforeCommit();
              return;
            }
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
            if (_isOpStale(token) || _cancelling) {
              await finishCancelledBeforeCommit();
              return;
            }
            await _deleteOwnedPartBestEffort(
              dirKey,
              partFile,
              expectedGen: claimedPartOwnerGen,
            );
            if (_isOpStale(token) || _cancelling) {
              await finishCancelledBeforeCommit();
              return;
            }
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

        // M1 & H3: Subscribe and IMMEDIATELY pause BEFORE opening the disk
        // writer so upstream applies backpressure while disk opens; register
        // ONE single cancelToken listener per HTTP request (O(1) memory).
        final streamDone = Completer<void>();
        var finished = false;
        var lastEmitAt = _clock();
        var lastSpeedAt = lastEmitAt;
        var bytesSinceSpeedSample = 0;
        var bytesSinceFlush = 0;
        var smoothedSpeed = 0.0;

        void finishStream([Object? error, StackTrace? stackTrace]) {
          if (finished) return;
          finished = true;
          if (!streamDone.isCompleted) {
            if (error != null) {
              streamDone.completeError(error, stackTrace);
            } else {
              streamDone.complete();
            }
          }
        }

        subscription = responseBody.stream.listen(
          (Uint8List chunk) {
            if (finished) return;
            subscription!.pause();
            final writeFuture = () async {
              if (finished || _isOpStale(token) || _cancelling || _pausing) {
                _cancelRequest(cancelToken, 'stopped');
                finishStream();
                return;
              }
              if (writtenBytes + chunk.length > spec.expectedBytes) {
                abortedTooLarge = true;
                _cancelRequest(cancelToken, 'response_too_large');
                finishStream();
                return;
              }

              try {
                final activeWriter = writer!;
                await activeWriter.writeChunk(chunk);
                bytesSinceFlush += chunk.length;
                if (bytesSinceFlush >= 2 * 1024 * 1024) {
                  bytesSinceFlush = 0;
                  await activeWriter.flush();
                }
              } catch (e) {
                _cancelRequest(cancelToken, 'storage_write_failed');
                finishStream(_StorageWriteFailure(e));
                return;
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

              if (!finished && !cancelToken.isCancelled) {
                subscription?.resume();
              }
            }();
            inFlightWrite = writeFuture;
            unawaited(
              writeFuture.whenComplete(() {
                if (identical(inFlightWrite, writeFuture)) {
                  inFlightWrite = null;
                }
              }),
            );
          },
          onError: (Object error, StackTrace stackTrace) {
            finishStream(error, stackTrace);
          },
          onDone: () {
            streamCompletedCleanly = true;
            finishStream();
          },
          cancelOnError: true,
        );
        // Pause synchronously before awaiting disk open (M1).
        subscription.pause();

        // Single O(1) cancellation listener for the entire request (H3).
        unawaited(
          cancelToken.whenCancel.then(
            (_) {
              final sub = subscription;
              if (sub != null) {
                unawaited(sub.cancel().catchError((Object _) {}));
              }
              finishStream();
            },
            onError: (_) {
              final sub = subscription;
              if (sub != null) {
                unawaited(sub.cancel().catchError((Object _) {}));
              }
              finishStream();
            },
          ),
        );

        try {
          writer = await _partFileWriterFactory(partFile, openMode);
        } catch (e) {
          _cancelRequest(cancelToken, 'writer_open_failed');
          await _safeCancelSubscription(subscription);
          subscription = null;
          throw _StorageWriteFailure(e);
        }

        if (_isOpStale(token) ||
            _cancelling ||
            _pausing ||
            cancelToken.isCancelled) {
          _cancelRequest(cancelToken, 'stopped_during_open');
          await _safeCancelSubscription(subscription);
          subscription = null;
        } else {
          subscription.resume();
          try {
            await streamDone.future;
          } finally {
            final pendingWrite = inFlightWrite;
            if (pendingWrite != null) {
              try {
                await pendingWrite;
              } catch (_) {}
            }
          }
        }

        if (!streamCompletedCleanly) {
          _cancelRequest(cancelToken, 'stream_aborted');
        }
        await _safeCancelSubscription(subscription);
        subscription = null;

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

        // M6a: Evaluate cancellation FIRST after closing the writer so a
        // cancelAndDiscard() arriving while awaiting writer.close() on an
        // oversized stream never gets swallowed and leaves `downloading`.
        if (_cancelling || _isOpStale(token)) {
          await finishCancelledBeforeCommit();
          return;
        }

        if (abortedTooLarge) {
          await _deleteOwnedPartBestEffort(
            dirKey,
            partFile,
            expectedGen: claimedPartOwnerGen,
          );
          if (_cancelling || _isOpStale(token)) {
            await finishCancelledBeforeCommit();
            return;
          }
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

        if (_pausing) {
          final persistedLen = await partFile.exists()
              ? await partFile.length()
              : 0;
          if (_cancelling || _isOpStale(token)) {
            await finishCancelledBeforeCommit();
            return;
          }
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
          await finishCancelledBeforeCommit();
          return;
        }

        if (!verification.ok) {
          await _deleteOwnedPartBestEffort(
            dirKey,
            partFile,
            expectedGen: claimedPartOwnerGen,
          );
          if (_isOpStale(token) || _cancelling) {
            await finishCancelledBeforeCommit();
            return;
          }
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

        // Pre-commit check & atomic install (M6/M5).
        final replacingExisting = await finalFile.exists();
        var suspended = false;
        try {
          if (replacingExisting) {
            await _beginModelAccessSuspension();
            suspended = true;
          }
          if (_isOpStale(token) || _cancelling) {
            await finishCancelledBeforeCommit();
            return;
          }
          await partFile.rename(finalFile.path);
          _releasePartOwnership(dirKey, expectedGen: claimedPartOwnerGen);
          _installEpochByDir[dirKey] = ++_nextInstallEpoch;

          final installedSource = TallyInstalledSource.fromDownloadSource(
            prefs.sourceMode,
          );
          await _finalizeCommittedModel(
            token: token,
            dirKey: dirKey,
            modelDir: modelDir,
            finalFile: finalFile,
            spec: spec,
            installedSource: installedSource,
          );
        } finally {
          if (suspended) {
            _endModelAccessSuspension();
          }
        }
        return;
      } on _StorageWriteFailure catch (e) {
        _cancelRequest(cancelToken, 'storage_error');
        await _safeCancelSubscription(subscription);
        final pendingWrite = inFlightWrite;
        if (pendingWrite != null) {
          try {
            await pendingWrite;
          } catch (_) {}
        }
        await _safeCloseWriterQuietly(writer);
        if (_cancelling || _isOpStale(token)) {
          await finishCancelledBeforeCommit();
          return;
        }
        final persistedLen = await partFile.exists()
            ? await partFile.length()
            : 0;
        if (_cancelling || _isOpStale(token)) {
          await finishCancelledBeforeCommit();
          return;
        }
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
        _cancelRequest(cancelToken, 'dio_exception');
        final errData = e.response?.data;
        if (errData is ResponseBody) {
          await _cancelStreamQuietly(errData.stream);
        }
        await _safeCancelSubscription(subscription);
        final pendingWrite = inFlightWrite;
        if (pendingWrite != null) {
          try {
            await pendingWrite;
          } catch (_) {}
        }
        await _safeCloseWriterQuietly(writer);

        if (_cancelling || _isOpStale(token)) {
          await finishCancelledBeforeCommit();
          return;
        }

        if (abortedTooLarge) {
          await _deleteOwnedPartBestEffort(
            dirKey,
            partFile,
            expectedGen: claimedPartOwnerGen,
          );
          if (_cancelling || _isOpStale(token)) {
            await finishCancelledBeforeCommit();
            return;
          }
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

        if (_pausing || e.type == DioExceptionType.cancel) {
          final persistedLen = await partFile.exists()
              ? await partFile.length()
              : 0;
          if (_cancelling || _isOpStale(token)) {
            await finishCancelledBeforeCommit();
            return;
          }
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
        if (_cancelling || _isOpStale(token)) {
          await finishCancelledBeforeCommit();
          return;
        }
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
        await _safeCancelSubscription(subscription);
        final pendingWrite = inFlightWrite;
        if (pendingWrite != null) {
          try {
            await pendingWrite;
          } catch (_) {}
        }
        await _safeCloseWriterQuietly(writer);

        if (_cancelling || _isOpStale(token)) {
          await finishCancelledBeforeCommit();
          return;
        }

        if (abortedTooLarge) {
          await _deleteOwnedPartBestEffort(
            dirKey,
            partFile,
            expectedGen: claimedPartOwnerGen,
          );
          if (_cancelling || _isOpStale(token)) {
            await finishCancelledBeforeCommit();
            return;
          }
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
        if (_pausing) {
          final persistedLen = await partFile.exists()
              ? await partFile.length()
              : 0;
          if (_cancelling || _isOpStale(token)) {
            await finishCancelledBeforeCommit();
            return;
          }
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
        if (_cancelling || _isOpStale(token)) {
          await finishCancelledBeforeCommit();
          return;
        }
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

  /// Opens the platform document picker, copies into a size-bounded private
  /// staging file inside `models/tally-1`, verifies the closed staging file
  /// (`GGUF` magic header + exact byte length + streaming Isolate SHA-256),
  /// atomically installs it, and excludes it from iOS iCloud backup (M3/M6).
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

    _cancelling = false;
    return _startExclusiveOp<void>(_TallyOpKind.importing, _runImport);
  }

  Future<void> _runImport(int token) async {
    final preOpState = value;
    final preOpHasVerifiedPendingBackup = _hasVerifiedPendingBackupExclusion;
    final preOpInstallEpoch = _verifiedInstallEpoch;
    final preOpInstallDirKey = _verifiedInstallDirKey;
    final spec = value.spec;
    TallyPickedFile? picked;
    try {
      picked = await _filePicker.pickGgufFile(maxBytes: spec.expectedBytes);
    } on TallyStorageException catch (e) {
      if (_isOpStale(token) || _cancelling) {
        await _emitCancelledImportStateOutsideLock(
          preOpState: preOpState,
          preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
          preOpInstallEpoch: preOpInstallEpoch,
          preOpInstallDirKey: preOpInstallDirKey,
        );
        return;
      }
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
      if (_isOpStale(token) || _cancelling) {
        await _emitCancelledImportStateOutsideLock(
          preOpState: preOpState,
          preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
          preOpInstallEpoch: preOpInstallEpoch,
          preOpInstallDirKey: preOpInstallDirKey,
        );
        return;
      }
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

    if (picked == null) {
      if (_isOpStale(token) || _cancelling) {
        await _emitCancelledImportStateOutsideLock(
          preOpState: preOpState,
          preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
          preOpInstallEpoch: preOpInstallEpoch,
          preOpInstallDirKey: preOpInstallDirKey,
        );
      }
      return;
    }

    final pickedFile = File(picked.path);
    Directory? resolvedModelDir;
    var committed = false;
    try {
      // M4: Check disposed/stale INSIDE try/finally so a late picker result
      // always deletes its temporary staging copy before returning.
      if (_isOpStale(token) || _cancelling) {
        await _emitCancelledImportStateOutsideLock(
          preOpState: preOpState,
          preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
          preOpInstallEpoch: preOpInstallEpoch,
          preOpInstallDirKey: preOpInstallDirKey,
        );
        return;
      }

      final previousStage = preOpState.stage;
      final previousBytes = preOpState.downloadedBytes;
      _emitIfCurrent(
        token,
        value.copyWith(
          stage: TallyModelStage.verifying,
          bytesPerSecond: 0.0,
          errorKind: null,
          errorDetail: null,
        ),
      );

      final modelDir = await _resolveModelDirectory(create: true);
      resolvedModelDir = modelDir;
      if (_isOpStale(token) || _cancelling) {
        await _emitCancelledImportStateOutsideLock(
          preOpState: preOpState,
          preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
          preOpInstallEpoch: preOpInstallEpoch,
          preOpInstallDirKey: preOpInstallDirKey,
          resolvedModelDir: modelDir,
        );
        return;
      }

      await _withDirectoryLock<void>(modelDir.path, () async {
        final dirKey = _canonicalDirectoryKey(modelDir.path);

        Future<void> finishCancelledImport() async {
          await _emitCancelledImportStateLocked(
            modelDir: modelDir,
            dirKey: dirKey,
            preOpState: preOpState,
            preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
            preOpInstallEpoch: preOpInstallEpoch,
            preOpInstallDirKey: preOpInstallDirKey,
          );
        }

        if (_isOpStale(token) || _cancelling) {
          await finishCancelledImport();
          return;
        }

        // M11: Enforce iCloud backup exclusion on modelDir BEFORE creating any
        // 271.5 MiB private staging file inside Application Support.
        final dirExcluded = await _ensureExcludedFromBackup(modelDir.path);
        if (_isOpStale(token) || _cancelling) {
          await finishCancelledImport();
          return;
        }
        if (!dirExcluded) {
          _hasVerifiedPendingBackupExclusion = false;
          _emitIfCurrent(
            token,
            value.copyWith(
              stage: TallyModelStage.error,
              bytesPerSecond: 0.0,
              installedFilePath: null,
              errorKind: TallyModelErrorKind.backupExclusionFailed,
              errorDetail: null,
            ),
          );
          return;
        }

        final finalFile = _finalFileIn(modelDir);
        File? stagingFile = _privateStagingFileIn(modelDir, token);
        final stagingPathKey = _canonicalFilePath(stagingFile.path);
        _activeStagingPaths.add(stagingPathKey);

        try {
          // M3: Copy boundedly into an operation-private staging file inside
          // modelDir and close it completely BEFORE computing SHA-256 so the
          // source file cannot be mutated between verification and install.
          try {
            await _copyFileBounded(
              source: pickedFile,
              destination: stagingFile,
              maxBytes: spec.expectedBytes,
              token: token,
            );
          } on _OperationCancelledException {
            await finishCancelledImport();
            return;
          } on _FileSizeExceededException {
            // M6a: Check cancellation AFTER _copyFileBounded closed/cleaned up
            // staging so concurrent cancelAndDiscard() never leaves verifying.
            if (_isOpStale(token) || _cancelling) {
              await finishCancelledImport();
              return;
            }
            _emitIfCurrent(
              token,
              value.copyWith(
                stage: TallyModelStage.error,
                downloadedBytes: previousStage == TallyModelStage.paused
                    ? previousBytes
                    : 0,
                bytesPerSecond: 0.0,
                errorKind: TallyModelErrorKind.sizeMismatch,
                errorDetail: null,
              ),
            );
            return;
          }

          if (_isOpStale(token) || _cancelling) {
            await finishCancelledImport();
            return;
          }

          final verification = await _verifier(
            TallyGgufVerificationRequest(
              path: stagingFile.path,
              expectedBytes: spec.expectedBytes,
              expectedSha256: spec.expectedSha256,
            ),
          );
          if (_isOpStale(token) || _cancelling) {
            await finishCancelledImport();
            return;
          }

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
                    verification.errorKind ??
                    TallyModelErrorKind.checksumMismatch,
                errorDetail: null,
              ),
            );
            return;
          }

          // Pre-commit check: suspend model access and run before-delete hooks
          // when replacing an existing official file, keeping load entry points
          // gated until final state is published (or unwinds).
          final replacingExisting = await finalFile.exists();
          var suspended = false;
          try {
            if (replacingExisting) {
              await _beginModelAccessSuspension();
              suspended = true;
            }
            if (_isOpStale(token) || _cancelling) {
              await finishCancelledImport();
              return;
            }
            await stagingFile.rename(finalFile.path);
            committed = true;
            stagingFile = null;
            _installEpochByDir[dirKey] = ++_nextInstallEpoch;

            await _finalizeCommittedModel(
              token: token,
              dirKey: dirKey,
              modelDir: modelDir,
              finalFile: finalFile,
              spec: spec,
              installedSource: TallyInstalledSource.localImport,
            );
          } finally {
            if (suspended) {
              _endModelAccessSuspension();
            }
          }
        } finally {
          if (stagingFile != null) {
            await _safeDeleteBestEffort(stagingFile);
          }
          _activeStagingPaths.remove(stagingPathKey);
        }
      });
    } on _OperationCancelledException {
      if (!committed) {
        await _emitCancelledImportStateOutsideLock(
          preOpState: preOpState,
          preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
          preOpInstallEpoch: preOpInstallEpoch,
          preOpInstallDirKey: preOpInstallDirKey,
          resolvedModelDir: resolvedModelDir,
        );
      }
      return;
    } catch (e) {
      if (!committed && (_isOpStale(token) || _cancelling)) {
        await _emitCancelledImportStateOutsideLock(
          preOpState: preOpState,
          preOpHasVerifiedPendingBackup: preOpHasVerifiedPendingBackup,
          preOpInstallEpoch: preOpInstallEpoch,
          preOpInstallDirKey: preOpInstallDirKey,
          resolvedModelDir: resolvedModelDir,
        );
        return;
      }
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

  /// Post-commit finalization after atomic `rename` to [finalFile] (M1/M5a/M6/M7).
  ///
  /// If cancelled by `cancelAndDiscard()` while awaiting backup exclusion,
  /// safely rolls back the committed file via [_deleteOfficialModelFileSafely]
  /// so UI state and disk reality can never diverge.
  Future<void> _finalizeCommittedModel({
    required int token,
    required String dirKey,
    required Directory modelDir,
    required File finalFile,
    required TallyModelSpec spec,
    required TallyInstalledSource installedSource,
  }) async {
    try {
      final installedStat = await finalFile.stat();
      await _trySetVerifiedReceipt(
        TallyVerifiedFileReceipt(
          modelId: spec.id,
          fileName: spec.fileName,
          sizeBytes: spec.expectedBytes,
          modifiedMillis: installedStat.modified.millisecondsSinceEpoch,
          sha256: spec.expectedSha256,
        ),
      );
    } catch (_) {}
    await _trySetInstalledSource(installedSource);

    final excluded = await _ensureExcludedFromBackup(
      modelDir.path,
      filePath: finalFile.path,
    );

    if (_disposed) return;

    // M6: Cancellation arrived AFTER atomic rename commit.
    if (_isOpStale(token) || _cancelling) {
      if (_pendingDeletes > 0) {
        // deleteModel() is already queued behind this op and will delete cleanly.
        return;
      }
      // cancelAndDiscard() cancelled post-commit: safely roll back the official
      // file so UI never reports `notDownloaded` while the file remains on disk.
      final rolledBack = await _deleteOfficialModelFileSafely(
        finalFile,
        ignoreStale: true,
      );
      if (rolledBack) {
        final receiptCleared = await _trySetVerifiedReceipt(null);
        final sourceCleared = await _trySetInstalledSource(null);
        _hasVerifiedPendingBackupExclusion = false;
        _verifiedInstallEpoch = null;
        _verifiedInstallDirKey = null;
        if (!receiptCleared || !sourceCleared) {
          _emit(
            value.copyWith(
              stage: TallyModelStage.error,
              downloadedBytes: 0,
              bytesPerSecond: 0.0,
              installedFilePath: null,
              errorKind: TallyModelErrorKind.storageError,
              errorDetail:
                  'Rolled back model but failed to clear saved preferences',
              preferences: value.preferences.copyWith(installedSource: null),
            ),
          );
          return;
        }
        _emit(
          value.copyWith(
            stage: TallyModelStage.notDownloaded,
            downloadedBytes: 0,
            bytesPerSecond: 0.0,
            installedFilePath: null,
            errorKind: null,
            errorDetail: null,
            preferences: value.preferences.copyWith(installedSource: null),
          ),
        );
      } else {
        _hasVerifiedPendingBackupExclusion = false;
        _verifiedInstallEpoch = null;
        _verifiedInstallDirKey = null;
        _emit(
          value.copyWith(
            stage: TallyModelStage.error,
            bytesPerSecond: 0.0,
            installedFilePath: null,
            errorKind: TallyModelErrorKind.storageError,
            errorDetail: 'Failed to roll back cancelled installation',
          ),
        );
      }
      return;
    }

    if (!excluded) {
      _hasVerifiedPendingBackupExclusion = true;
      _verifiedInstallEpoch = null;
      _verifiedInstallDirKey = null;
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

    // M5a: Installation is now irreversible (verified + excluded from backup).
    // Only now clean up obsolete `.part` files owned by this manager (or
    // unowned), never deleting another live instance's paused `.part`.
    await _deleteOwnedPartBestEffort(dirKey, _partFileIn(modelDir));
    if (_disposed || _pendingDeletes > 0) return;

    _hasVerifiedPendingBackupExclusion = false;
    _verifiedInstallEpoch = _installEpochByDir[dirKey] ??= ++_nextInstallEpoch;
    _verifiedInstallDirKey = dirKey;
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
  }

  /// Safely deletes the installed model and any partial download.
  ///
  /// Cancels and waits for any in-flight initialize/download/import/verify
  /// operation to exit first (H1/M4), invokes all registered before-delete
  /// hooks strictly BEFORE unlinking, never swallows unlink/directory/prefs
  /// errors, and returns `true` ONLY when deletion genuinely succeeded (M2/M7).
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
    // M4: Wait until any previously active op completely finishes and releases
    // its lock. Because _startExclusiveOp always publishes _activeOpFuture
    // synchronously alongside _activeOp, this never breaks prematurely.
    while (_activeOp != _TallyOpKind.none && !_disposed) {
      final active = _activeOpFuture;
      if (active != null) {
        try {
          await active;
        } catch (_) {}
      } else {
        await Future<void>.delayed(Duration.zero);
      }
    }
    if (_disposed) return false;

    return _startExclusiveOp<bool>(_TallyOpKind.deleting, (int token) async {
      try {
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
          return false;
        }
        if (_isOpStale(token)) return false;

        return await _withDirectoryLock<bool>(dir.path, () async {
          if (_isOpStale(token)) return false;
          final dirKey = _canonicalDirectoryKey(dir.path);
          final finalFile = _finalFileIn(dir);
          final partFile = _partFileIn(dir);

          var suspended = false;
          try {
            var beforeDeleteOk = true;
            try {
              await _beginModelAccessSuspension();
              suspended = true;
            } catch (_) {
              beforeDeleteOk = false;
            }
            if (_isOpStale(token)) return false;

            final officialRemoved = beforeDeleteOk
                ? await _deleteOfficialModelFileSafely(finalFile, token: token)
                : false;
            if (_isOpStale(token)) return false;
            if (!officialRemoved) {
              final stillExists = await finalFile.exists();
              _hasVerifiedPendingBackupExclusion = false;
              _emitIfCurrent(
                token,
                value.copyWith(
                  stage: TallyModelStage.error,
                  bytesPerSecond: 0.0,
                  // Preserve installedFilePath only if the previously verified
                  // file still exists and was already ready; otherwise null.
                  installedFilePath: stillExists && value.isReady
                      ? finalFile.path
                      : null,
                  errorKind: TallyModelErrorKind.storageError,
                  errorDetail: 'Failed to delete installed model file',
                ),
              );
              return false;
            }

            if (await partFile.exists()) {
              try {
                await _fileUnlinker(partFile);
              } catch (e) {
                _hasVerifiedPendingBackupExclusion = false;
                _emitIfCurrent(
                  token,
                  value.copyWith(
                    stage: TallyModelStage.error,
                    downloadedBytes: 0,
                    bytesPerSecond: 0.0,
                    installedFilePath: null,
                    errorKind: TallyModelErrorKind.storageError,
                    errorDetail: e.toString(),
                  ),
                );
                return false;
              }
            }
            _partOwnersByDir.remove(dirKey);
            _ownedPartGenByDir.remove(dirKey);

            // M11: Reclaim any unowned orphan staging files left by interrupted
            // imports so deleting the model truly frees all disk space.
            try {
              await _reclaimOrphanStagingFiles(dir, failOnError: true);
            } catch (e) {
              _hasVerifiedPendingBackupExclusion = false;
              _emitIfCurrent(
                token,
                value.copyWith(
                  stage: TallyModelStage.error,
                  downloadedBytes: 0,
                  bytesPerSecond: 0.0,
                  installedFilePath: null,
                  errorKind: TallyModelErrorKind.storageError,
                  errorDetail: e.toString(),
                ),
              );
              return false;
            }

            // M7: Files are gone from disk; if clearing persisted preferences
            // throws, NEVER stay in `ready` — reflect disk reality (null path)
            // and return false cleanly without throwing.
            final receiptCleared = await _trySetVerifiedReceipt(null);
            final sourceCleared = await _trySetInstalledSource(null);
            if (_isOpStale(token)) return false;

            _hasVerifiedPendingBackupExclusion = false;
            if (!receiptCleared || !sourceCleared) {
              _emitIfCurrent(
                token,
                value.copyWith(
                  stage: TallyModelStage.error,
                  downloadedBytes: 0,
                  bytesPerSecond: 0.0,
                  installedFilePath: null,
                  errorKind: TallyModelErrorKind.storageError,
                  errorDetail: 'Model removed but failed to clear preferences',
                  preferences: value.preferences.copyWith(
                    installedSource: null,
                  ),
                ),
              );
              return false;
            }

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
            return true;
          } finally {
            if (suspended) {
              _endModelAccessSuspension();
            }
          }
        });
      } catch (e) {
        _hasVerifiedPendingBackupExclusion = false;
        _emitIfCurrent(
          token,
          value.copyWith(
            stage: TallyModelStage.error,
            bytesPerSecond: 0.0,
            installedFilePath: null,
            errorKind: TallyModelErrorKind.storageError,
            errorDetail: e.toString(),
          ),
        );
        return false;
      }
    });
  }

  /// Unified safe deletion entry point for the official `.gguf` file (M2/M5/M6).
  ///
  /// Always invokes all before-delete hooks BEFORE unlinking, keeps load gates
  /// suspended until the unlink attempt finishes, and always runs after-delete
  /// hooks in `finally`.
  Future<bool> _deleteOfficialModelFileSafely(
    File finalFile, {
    int? token,
    bool ignoreStale = false,
  }) async {
    var suspended = false;
    try {
      try {
        await _beginModelAccessSuspension();
        suspended = true;
      } catch (_) {
        return false;
      }
      if (!ignoreStale && token != null && _isOpStale(token)) return false;

      if (!await finalFile.exists()) {
        return true;
      }
      try {
        await _fileUnlinker(finalFile);
        final removed = !await finalFile.exists();
        if (removed) {
          final parentKey = _canonicalDirectoryKey(finalFile.parent.path);
          _installEpochByDir[parentKey] = ++_nextInstallEpoch;
          if (_verifiedInstallDirKey == parentKey) {
            _verifiedInstallEpoch = null;
            _verifiedInstallDirKey = null;
          }
        }
        return removed;
      } catch (_) {
        return false;
      }
    } finally {
      if (suspended) {
        _endModelAccessSuspension();
      }
    }
  }

  /// Enters a reference-counted model-access suspension window.
  ///
  /// Only the outermost `0 -> 1` transition runs `_beforeDeleteHooks`, and only
  /// the matching `1 -> 0` transition in [_endModelAccessSuspension] runs
  /// `_afterDeleteHooks`. Any runtime created while
  /// [_modelAccessSuspensionDepth] `> 0` synchronously inherits one suspension
  /// gate and is released on the `1 -> 0` transition.
  Future<void> _beginModelAccessSuspension() async {
    final wasSuspended = _modelAccessSuspensionDepth > 0;
    _modelAccessSuspensionDepth++;
    if (wasSuspended) return;
    try {
      final hooks = List<TallyBeforeDeleteHook>.of(_beforeDeleteHooks);
      for (final hook in hooks) {
        await hook();
      }
    } catch (_) {
      _endModelAccessSuspension();
      rethrow;
    }
  }

  void _endModelAccessSuspension() {
    if (_modelAccessSuspensionDepth <= 0) return;
    _modelAccessSuspensionDepth--;
    if (_modelAccessSuspensionDepth > 0) return;
    final hooks = List<TallyAfterDeleteHook>.of(_afterDeleteHooks);
    for (final hook in hooks) {
      try {
        hook();
      } catch (_) {
        // After-delete cleanup must never mask the deletion outcome.
      }
    }
  }

  /// Bounded streaming copy with zero FD leaks (M2/M3/M6).
  ///
  /// Opens [source] and immediately enters `try/finally` so `reader.close()`
  /// ALWAYS executes even if opening [destination] fails, while enforcing
  /// [maxBytes] and checking cancellation on every chunk.
  Future<void> _copyFileBounded({
    required File source,
    required File destination,
    required int maxBytes,
    required int token,
  }) async {
    final reader = await _sourceFileOpener(source);
    TallyPartFileWriter? writer;
    try {
      writer = await _partFileWriterFactory(destination, FileMode.write);
      var copied = 0;
      while (true) {
        if (_isOpStale(token) || _cancelling) {
          throw const _OperationCancelledException();
        }
        final chunk = await reader.read(256 * 1024);
        if (chunk.isEmpty) break;
        copied += chunk.length;
        if (copied > maxBytes) {
          throw const _FileSizeExceededException();
        }
        await writer.writeChunk(chunk);
      }
      await writer.flush();
      await writer.close();
      writer = null;
    } catch (_) {
      await _safeCloseWriterQuietly(writer);
      await _safeDeleteBestEffort(destination);
      rethrow;
    } finally {
      await reader.close();
    }
  }

  Future<bool> _trySetVerifiedReceipt(TallyVerifiedFileReceipt? receipt) async {
    try {
      await _prefsStore.setVerifiedReceipt(receipt);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _trySetInstalledSource(TallyInstalledSource? source) async {
    try {
      await _prefsStore.setInstalledSource(source);
      return true;
    } catch (_) {
      return false;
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

  Future<void> _safeCancelSubscription(
    StreamSubscription<Uint8List>? subscription,
  ) async {
    if (subscription == null) return;
    try {
      await subscription.cancel();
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
      return TallyModelManager(
        prefs: prefs,
        deviceSupportChecker: DefaultTallyDeviceSupportChecker(
          circuitBreakerStore: SharedPrefsTallyCircuitBreakerStore(prefs),
        ),
        autoInitialize: true,
      );
    });
  }
  final prefs = ref.watch(sharedPreferencesProvider);
  final manager = TallyModelManager(
    prefs: prefs,
    deviceSupportChecker: DefaultTallyDeviceSupportChecker(
      circuitBreakerStore: SharedPrefsTallyCircuitBreakerStore(prefs),
    ),
    autoInitialize: true,
  );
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
