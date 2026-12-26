import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tally_llm/tally_llm.dart';
import 'package:zhang_app/features/tally/tally_model_manager.dart';
import 'package:zhang_app/features/tally/tally_model_registry.dart';
import 'package:zhang_app/features/tally/tally_native_backend.dart';

class _RecordingBackupExcluder implements TallyBackupExcluder {
  _RecordingBackupExcluder({this.failOnPath});

  final List<String> excludedPaths = <String>[];
  bool Function(String path)? failOnPath;
  bool throwError = false;

  @override
  Future<bool> excludeFromBackup(String path) async {
    excludedPaths.add(path);
    if (throwError) {
      throw const TallyStorageException(
        'EXCLUDE_BACKUP_FAILED',
        'Simulated error',
      );
    }
    if (failOnPath != null && failOnPath!(path)) {
      return false;
    }
    return true;
  }
}

class _FailingPartFileWriter implements TallyPartFileWriter {
  _FailingPartFileWriter(this._inner, {required this.failOnChunkIndex});

  final TallyPartFileWriter _inner;
  final int failOnChunkIndex;
  int _chunksWritten = 0;

  @override
  Future<void> writeChunk(Uint8List chunk) async {
    _chunksWritten++;
    if (_chunksWritten == failOnChunkIndex) {
      throw const FileSystemException('No space left on device');
    }
    await _inner.writeChunk(chunk);
  }

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<void> close() => _inner.close();
}

class _DelayedCustomUrlPrefsStore extends TallyModelPreferencesStore {
  _DelayedCustomUrlPrefsStore(super.prefs);

  final List<String> writtenUrls = <String>[];
  final List<Completer<void>> pendingGates = <Completer<void>>[];

  @override
  Future<void> setCustomUrl(String url) async {
    final gate = Completer<void>();
    pendingGates.add(gate);
    await gate.future;
    writtenUrls.add(url);
    await super.setCustomUrl(url);
  }
}

class _FailingReceiptPrefsStore extends TallyModelPreferencesStore {
  _FailingReceiptPrefsStore(super.prefs);

  bool failOnWriteReceipt = false;
  bool failOnClearReceipt = false;

  @override
  Future<void> setVerifiedReceipt(TallyVerifiedFileReceipt? receipt) async {
    if (receipt != null && failOnWriteReceipt) {
      throw const FileSystemException('Simulated receipt write failure');
    }
    if (receipt == null && failOnClearReceipt) {
      throw const FileSystemException('Simulated receipt clear failure');
    }
    return super.setVerifiedReceipt(receipt);
  }
}

class _CallbackBackupExcluder implements TallyBackupExcluder {
  _CallbackBackupExcluder(this.handler);

  final Future<bool> Function(String path) handler;

  @override
  Future<bool> excludeFromBackup(String path) => handler(path);
}

class _StreamingFakeAdapter implements HttpClientAdapter {
  _StreamingFakeAdapter(this.onFetch);

  final Future<ResponseBody> Function(
    RequestOptions options,
    Future<void>? cancelFuture,
  )
  onFetch;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => onFetch(options, cancelFuture);

  @override
  void close({bool force = false}) {}
}

class _FakeFilePicker implements TallyFilePicker {
  _FakeFilePicker(this.handler);

  final Future<TallyPickedFile?> Function(int? maxBytes) handler;
  int? lastMaxBytes;

  @override
  Future<TallyPickedFile?> pickGgufFile({int? maxBytes}) {
    lastMaxBytes = maxBytes;
    return handler(maxBytes);
  }
}

class _StaticDeviceSupportChecker implements TallyDeviceSupportChecker {
  const _StaticDeviceSupportChecker(this.result);

  final TallyDeviceSupportResult result;

  @override
  Future<TallyDeviceSupportResult> checkSupport() async => result;
}

/// Generates a deterministic synthetic GGUF payload starting with `GGUF` magic.
Uint8List _makeSyntheticGguf(int length, {int seed = 0x5A}) {
  final bytes = Uint8List(length);
  const magic = TallyModelRegistry.ggufMagicBytes;
  for (var i = 0; i < 4 && i < length; i++) {
    bytes[i] = magic[i];
  }
  for (var i = 4; i < length; i++) {
    bytes[i] = (i * 31 + seed) & 0xFF;
  }
  return bytes;
}

TallyModelSpec _specForPayload(
  Uint8List payload, {
  required String hfUrl,
  String? mirrorUrl,
}) {
  final digest = sha256.convert(payload).toString();
  return TallyModelSpec(
    id: 'tally-test-model',
    displayName: 'Tally-1 Test',
    quantization: 'Q4_K_M',
    repo: 'example/tally-test',
    revision: 'v1.0.0',
    fileName: 'tally-test-v1.0.0-Q4_K_M.gguf',
    expectedBytes: payload.length,
    expectedSha256: digest,
    huggingFaceUrl: hfUrl,
    mirrorUrl: mirrorUrl ?? hfUrl,
  );
}

void main() {
  group('TallyModelRegistry & validation', () {
    test('pins exact Tally-1 0.6B v1.0.0 Q4_K_M artifact metadata', () {
      const model = TallyModelRegistry.defaultModel;
      expect(model.id, 'tally-1-0.6b-q4_k_m');
      expect(model.repo, 'Kilerd/tally-1-0.6b');
      expect(model.revision, 'v1.0.0');
      expect(model.fileName, 'tally-1-0.6b-v1.0.0-Q4_K_M.gguf');
      expect(model.expectedBytes, 284642208);
      expect(model.formattedSize, '271.5 MB');
      expect(
        model.expectedSha256,
        '8ecd780c1381a2a0c886c32f8a083efbc0b8d52860d332ae0b2d1ca9be6e6906',
      );
      expect(
        model.huggingFaceUrl,
        'https://huggingface.co/Kilerd/tally-1-0.6b/resolve/v1.0.0/tally-1-0.6b-v1.0.0-Q4_K_M.gguf',
      );
      expect(
        model.mirrorUrl,
        'https://hf-mirror.com/Kilerd/tally-1-0.6b/resolve/v1.0.0/tally-1-0.6b-v1.0.0-Q4_K_M.gguf',
      );
    });

    test('strictly validates custom download URLs', () {
      expect(
        validateTallyCustomUrl('https://cdn.example.com/model.gguf'),
        isNull,
      );
      expect(
        validateTallyCustomUrl('http://192.168.1.20:8080/tally.gguf'),
        isNull,
      );
      expect(validateTallyCustomUrl(''), TallyCustomUrlValidationError.empty);
      expect(
        validateTallyCustomUrl('   '),
        TallyCustomUrlValidationError.empty,
      );
      expect(
        validateTallyCustomUrl('ftp://example.com/model.gguf'),
        TallyCustomUrlValidationError.unsupportedScheme,
      );
      expect(
        validateTallyCustomUrl('file:///etc/passwd'),
        TallyCustomUrlValidationError.unsupportedScheme,
      );
      expect(
        validateTallyCustomUrl('javascript:alert(1)'),
        TallyCustomUrlValidationError.unsupportedScheme,
      );
      expect(
        validateTallyCustomUrl('https:///no-host.gguf'),
        TallyCustomUrlValidationError.missingHost,
      );
      expect(
        validateTallyCustomUrl('https://.bad.example.com/model.gguf'),
        TallyCustomUrlValidationError.missingHost,
      );
      expect(
        validateTallyCustomUrl('https://example.com/has space.gguf'),
        TallyCustomUrlValidationError.invalidUri,
      );
      expect(
        validateTallyCustomUrl('not a url'),
        TallyCustomUrlValidationError.invalidUri,
      );
    });

    test('parses Content-Range headers strictly', () {
      final valid = TallyContentRange.parse('bytes 100-199/200');
      expect(valid, isNotNull);
      expect(valid!.start, 100);
      expect(valid.end, 199);
      expect(valid.total, 200);

      final unknownTotal = TallyContentRange.parse('bytes 0-99/*');
      expect(unknownTotal, isNotNull);
      expect(unknownTotal!.total, isNull);

      expect(TallyContentRange.parse(null), isNull);
      expect(TallyContentRange.parse('items 0-10/20'), isNull);
      expect(TallyContentRange.parse('bytes 200-100/300'), isNull);
      expect(TallyContentRange.parse('bytes 0-200/200'), isNull);
    });

    test(
      'persists and reloads TallyModelPreferences via SharedPreferences',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final store = TallyModelPreferencesStore(prefs);

        expect(store.load(), const TallyModelPreferences());

        await store.setEnabled(false);
        await store.setSourceMode(TallyDownloadSource.custom);
        await store.setCustomUrl('https://mirror.example.org/tally.gguf');
        await store.setDismissedOnboardingBanner(true);
        await store.setInstalledSource(TallyInstalledSource.localImport);

        final reloaded = TallyModelPreferencesStore(prefs).load();
        expect(reloaded.enabled, isFalse);
        expect(reloaded.sourceMode, TallyDownloadSource.custom);
        expect(reloaded.customUrl, 'https://mirror.example.org/tally.gguf');
        expect(reloaded.dismissedOnboardingBanner, isTrue);
        expect(reloaded.installedSource, TallyInstalledSource.localImport);

        await store.setInstalledSource(null);
        expect(store.load().installedSource, isNull);
      },
    );
  });

  group('TallyModelManager loopback HTTP download & verification', () {
    late Directory tempRoot;
    late SharedPreferences prefs;
    HttpOverrides? previousHttpOverrides;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('tally_mgr_test_');
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      // SharedPreferences.setMockInitialValues initializes
      // TestWidgetsFlutterBinding, which installs a mock HttpOverrides that
      // rejects real loopback sockets. Clear it for local HttpServer tests.
      previousHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDown(() async {
      HttpOverrides.global = previousHttpOverrides;
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('downloads fresh file (200), verifies SHA-256 in Isolate, installs atomically, and excludes from backup', () async {
      final payload = _makeSyntheticGguf(512 * 1024 + 137);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      server.listen((HttpRequest req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(
          HttpHeaders.contentLengthHeader,
          payload.length.toString(),
        );
        req.response.add(payload);
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);
      final excluder = _RecordingBackupExcluder();

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: excluder,
      );
      addTearDown(manager.dispose);

      final observedStages = <TallyModelStage>[];
      manager.addListener(() => observedStages.add(manager.state.stage));

      await manager.startDownload();

      expect(
        manager.state.stage,
        TallyModelStage.ready,
        reason:
            'errorKind=${manager.state.errorKind}, detail=${manager.state.errorDetail}',
      );
      expect(manager.state.isReady, isTrue);
      expect(manager.state.isActiveForInference, isTrue);
      expect(manager.state.downloadedBytes, payload.length);
      expect(
        manager.state.preferences.installedSource,
        TallyInstalledSource.huggingFace,
      );
      expect(observedStages, contains(TallyModelStage.downloading));
      expect(observedStages, contains(TallyModelStage.verifying));
      expect(observedStages.last, TallyModelStage.ready);

      final finalFile = File(manager.state.installedFilePath!);
      expect(await finalFile.exists(), isTrue);
      expect(await finalFile.readAsBytes(), payload);
      expect(await File('${finalFile.path}.part').exists(), isFalse);

      // Both the models/tally-1 directory and final .gguf file must be excluded.
      expect(excluder.excludedPaths, contains(finalFile.parent.path));
      expect(excluder.excludedPaths, contains(finalFile.path));
    });

    test('resumes partial .part via HTTP 206 Partial Content with strict Content-Range', () async {
      final payload = _makeSyntheticGguf(400 * 1024);
      final splitOffset = 150 * 1024;
      final recordedRanges = <String?>[];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader);
        recordedRanges.add(range);
        expect(range, 'bytes=$splitOffset-');
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $splitOffset-${payload.length - 1}/${payload.length}',
        );
        req.response.add(payload.sublist(splitOffset));
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);

      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final partFile = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}.part',
      );
      await partFile.writeAsBytes(payload.sublist(0, splitOffset));

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager.dispose);

      await manager.initialize();
      expect(manager.state.stage, TallyModelStage.paused);
      expect(manager.state.downloadedBytes, splitOffset);

      await manager.resumeDownload();

      expect(recordedRanges, ['bytes=$splitOffset-']);
      expect(
        manager.state.stage,
        TallyModelStage.ready,
        reason:
            'errorKind=${manager.state.errorKind}, detail=${manager.state.errorDetail}',
      );
      expect(
        await File(manager.state.installedFilePath!).readAsBytes(),
        payload,
      );
    });

    test('rewrites from byte 0 when server answers 200 OK to a Range request', () async {
      final payload = _makeSyntheticGguf(300 * 1024);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        // Ignore Range and return full 200 OK body.
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(
          HttpHeaders.contentLengthHeader,
          payload.length.toString(),
        );
        req.response.add(payload);
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);

      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final partFile = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}.part',
      );
      // Write stale garbage bytes into .part to prove 200 truncates cleanly.
      await partFile.writeAsBytes(
        Uint8List.fromList(List.filled(64 * 1024, 9)),
      );

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager.dispose);

      await manager.startDownload();

      expect(
        manager.state.stage,
        TallyModelStage.ready,
        reason:
            'errorKind=${manager.state.errorKind}, detail=${manager.state.errorDetail}',
      );
      expect(
        await File(manager.state.installedFilePath!).readAsBytes(),
        payload,
      );
    });

    test('deletes .part and retries once from 0 on HTTP 416 Range Not Satisfiable', () async {
      final payload = _makeSyntheticGguf(260 * 1024);
      var requestCount = 0;
      final seenRanges = <String?>[];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        requestCount++;
        seenRanges.add(req.headers.value(HttpHeaders.rangeHeader));
        if (requestCount == 1) {
          req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(
          HttpHeaders.contentLengthHeader,
          payload.length.toString(),
        );
        req.response.add(payload);
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);

      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final partFile = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}.part',
      );
      await partFile.writeAsBytes(payload.sublist(0, 80 * 1024));

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager.dispose);

      await manager.startDownload();

      expect(requestCount, 2);
      expect(seenRanges, ['bytes=${80 * 1024}-', null]);
      expect(
        manager.state.stage,
        TallyModelStage.ready,
        reason:
            'errorKind=${manager.state.errorKind}, detail=${manager.state.errorDetail}',
      );
      expect(
        await File(manager.state.installedFilePath!).readAsBytes(),
        payload,
      );
    });

    test('aborts immediately and deletes .part when stream exceeds expectedBytes', () async {
      final expectedPayload = _makeSyntheticGguf(64 * 1024);
      final oversizedPayload = _makeSyntheticGguf(96 * 1024);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        // Chunked transfer without Content-Length to exercise runtime stream guard.
        req.response.statusCode = HttpStatus.ok;
        req.response.add(oversizedPayload.sublist(0, 48 * 1024));
        await req.response.flush();
        req.response.add(oversizedPayload.sublist(48 * 1024));
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(expectedPayload, hfUrl: url);

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager.dispose);

      await manager.startDownload();

      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.responseTooLarge);
      expect(manager.state.downloadedBytes, 0);

      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      expect(
        await File(
          '${modelDir.path}${Platform.pathSeparator}${spec.fileName}.part',
        ).exists(),
        isFalse,
      );
      expect(
        await File('${modelDir.path}${Platform.pathSeparator}${spec.fileName}')
            .exists(),
        isFalse,
      );
    });

    test('pauses via CancelToken keeping .part, then resumes to completion', () async {
      final payload = _makeSyntheticGguf(320 * 1024);
      final firstChunkSize = 128 * 1024;
      final firstChunkFlushed = Completer<void>();
      final releaseServer = Completer<void>();
      var requestIndex = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        if (!releaseServer.isCompleted) releaseServer.complete();
        await server.close(force: true);
      });

      server.listen((HttpRequest req) async {
        requestIndex++;
        if (requestIndex == 1) {
          req.response.statusCode = HttpStatus.ok;
          req.response.add(payload.sublist(0, firstChunkSize));
          await req.response.flush();
          if (!firstChunkFlushed.isCompleted) firstChunkFlushed.complete();
          await releaseServer.future;
          try {
            await req.response.close();
          } catch (_) {}
          return;
        }
        final range = req.headers.value(HttpHeaders.rangeHeader);
        final start = int.parse(
          RegExp(r'bytes=(\d+)-').firstMatch(range!)!.group(1)!,
        );
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${payload.length - 1}/${payload.length}',
        );
        req.response.add(payload.sublist(start));
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        progressThrottle: Duration.zero,
      );
      addTearDown(manager.dispose);

      final firstChunkReceived = Completer<void>();
      manager.addListener(() {
        if (manager.state.downloadedBytes >= firstChunkSize &&
            !firstChunkReceived.isCompleted) {
          firstChunkReceived.complete();
        }
      });

      final downloadFuture = manager.startDownload();
      await firstChunkFlushed.future;
      await firstChunkReceived.future;

      await manager.pause();
      await downloadFuture;
      if (!releaseServer.isCompleted) releaseServer.complete();

      expect(manager.state.stage, TallyModelStage.paused);
      expect(manager.state.downloadedBytes, firstChunkSize);

      await manager.resumeDownload();

      expect(
        manager.state.stage,
        TallyModelStage.ready,
        reason:
            'errorKind=${manager.state.errorKind}, detail=${manager.state.errorDetail}',
      );
      expect(
        await File(manager.state.installedFilePath!).readAsBytes(),
        payload,
      );
    });

    test('rejects tampered SHA-256 download and deletes .part', () async {
      final validPayload = _makeSyntheticGguf(128 * 1024);
      final tampered = Uint8List.fromList(validPayload);
      tampered[tampered.length - 1] ^= 0x01;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.add(tampered);
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(validPayload, hfUrl: url);

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager.dispose);

      await manager.startDownload();

      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.checksumMismatch);
      expect(manager.state.installedFilePath, isNull);

      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      expect(
        await File(
          '${modelDir.path}${Platform.pathSeparator}${spec.fileName}.part',
        ).exists(),
        isFalse,
      );
    });

    test('imports valid local GGUF, verifies magic + size + SHA-256, excludes backup, and cleans temp copy', () async {
      final payload = _makeSyntheticGguf(300 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/a.gguf',
      );
      final pickedTmp = File(
        '${tempRoot.path}${Platform.pathSeparator}picked_tmp.gguf',
      );
      await pickedTmp.writeAsBytes(payload);

      final excluder = _RecordingBackupExcluder();
      final picker = _FakeFilePicker(
        (maxBytes) async => TallyPickedFile(
          path: pickedTmp.path,
          displayName: 'local.gguf',
          isTemporaryCopy: true,
        ),
      );

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        filePicker: picker,
        backupExcluder: excluder,
      );
      addTearDown(manager.dispose);

      await manager.importLocalFile();

      expect(picker.lastMaxBytes, payload.length);
      expect(
        manager.state.stage,
        TallyModelStage.ready,
        reason:
            'errorKind=${manager.state.errorKind}, detail=${manager.state.errorDetail}',
      );
      expect(
        manager.state.preferences.installedSource,
        TallyInstalledSource.localImport,
      );
      final installed = File(manager.state.installedFilePath!);
      expect(await installed.exists(), isTrue);
      expect(await installed.readAsBytes(), payload);
      expect(await pickedTmp.exists(), isFalse);
      expect(excluder.excludedPaths, contains(installed.parent.path));
      expect(excluder.excludedPaths, contains(installed.path));
    });

    test('rejects local import with invalid GGUF magic header and cleans temp copy', () async {
      final validPayload = _makeSyntheticGguf(64 * 1024);
      final badFile = File(
        '${tempRoot.path}${Platform.pathSeparator}not_gguf.bin',
      );
      final badBytes = Uint8List.fromList(validPayload);
      badBytes[0] = 0x50; // 'P'
      badBytes[1] = 0x4B; // 'K'
      await badFile.writeAsBytes(badBytes);

      final spec = _specForPayload(
        validPayload,
        hfUrl: 'https://example.com/a.gguf',
      );
      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        filePicker: _FakeFilePicker(
          (_) async => TallyPickedFile(
            path: badFile.path,
            displayName: 'not_gguf.bin',
            isTemporaryCopy: true,
          ),
        ),
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager.dispose);

      await manager.importLocalFile();

      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.invalidGgufHeader);
      expect(await badFile.exists(), isFalse);
    });

    test('invokes before-delete unload hook strictly BEFORE unlinking model files', () async {
      final payload = _makeSyntheticGguf(64 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/a.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final installed = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );
      await installed.writeAsBytes(payload);
      final leftoverPart = File('${installed.path}.part');
      await leftoverPart.writeAsBytes(payload.sublist(0, 1024));

      var unloadCalled = false;
      var fileStillExistedDuringUnload = false;

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        onBeforeDeleteModel: () async {
          unloadCalled = true;
          fileStillExistedDuringUnload = await installed.exists();
        },
      );
      addTearDown(manager.dispose);

      await manager.initialize();
      expect(
        manager.state.stage,
        TallyModelStage.ready,
        reason:
            'errorKind=${manager.state.errorKind}, detail=${manager.state.errorDetail}',
      );

      await manager.deleteModel();

      expect(unloadCalled, isTrue);
      expect(fileStillExistedDuringUnload, isTrue);
      expect(await installed.exists(), isFalse);
      expect(await leftoverPart.exists(), isFalse);
      expect(manager.state.stage, TallyModelStage.notDownloaded);
      expect(manager.state.installedFilePath, isNull);
    });

    test(
      'marks 32-bit Android or tripped circuit breaker as unsupported',
      () async {
        final checker32 = DefaultTallyDeviceSupportChecker(
          currentAbi: () => Abi.androidArm,
        );
        final res32 = await checker32.checkSupport();
        expect(res32.supported, isFalse);

        final brokenStore = InMemoryTallyCircuitBreakerStore(
          'Unsupported native runtime',
        );
        final checkerBroken = DefaultTallyDeviceSupportChecker(
          currentAbi: () => Abi.androidArm64,
          circuitBreakerStore: brokenStore,
        );
        final resBroken = await checkerBroken.checkSupport();
        expect(resBroken.supported, isFalse);

        final manager = TallyModelManager(
          prefs: prefs,
          supportDirectoryProvider: () async => tempRoot,
          deviceSupportChecker: const _StaticDeviceSupportChecker(
            TallyDeviceSupportResult.unsupported('32-bit device'),
          ),
        );
        addTearDown(manager.dispose);

        await manager.initialize();
        expect(manager.state.stage, TallyModelStage.unsupported);
        expect(manager.state.unsupportedReason, '32-bit device');
      },
    );

    test('H1: coalesces double-tap startDownload before directory resolves and preserves single writer SHA-256', () async {
      final payload = _makeSyntheticGguf(256 * 1024);
      var httpRequests = 0;
      var writersOpened = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        httpRequests++;
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(
          HttpHeaders.contentLengthHeader,
          payload.length.toString(),
        );
        req.response.add(payload);
        await req.response.close();
      });

      final dirGate = Completer<Directory>();
      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () => dirGate.future,
        backupExcluder: _RecordingBackupExcluder(),
        partFileWriterFactory: (file, mode) {
          writersOpened++;
          return RandomAccessPartFileWriter.open(file, mode);
        },
      );
      addTearDown(manager.dispose);

      // Double-tap before directory lookup resolves.
      final f1 = manager.startDownload();
      final f2 = manager.startDownload();
      dirGate.complete(tempRoot);
      await Future.wait([f1, f2]);

      expect(httpRequests, 1);
      expect(writersOpened, 1);
      expect(manager.state.stage, TallyModelStage.ready);
      expect(
        sha256
            .convert(await File(manager.state.installedFilePath!).readAsBytes())
            .toString(),
        spec.expectedSha256,
      );
    });

    test('H1: rejects startDownload while importLocalFile is awaiting delayed picker', () async {
      final payload = _makeSyntheticGguf(128 * 1024);
      var httpRequests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        httpRequests++;
        req.response.statusCode = HttpStatus.ok;
        req.response.add(payload);
        await req.response.close();
      });

      final pickedFile = File(
        '${tempRoot.path}${Platform.pathSeparator}picked_delayed.gguf',
      );
      await pickedFile.writeAsBytes(payload);
      final pickGate = Completer<TallyPickedFile?>();

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        filePicker: _FakeFilePicker((_) => pickGate.future),
      );
      addTearDown(manager.dispose);

      final importFuture = manager.importLocalFile();
      // Attempt concurrent download while OS picker is still open.
      await manager.startDownload();
      expect(httpRequests, 0);

      pickGate.complete(
        TallyPickedFile(
          path: pickedFile.path,
          displayName: 'picked.gguf',
          isTemporaryCopy: true,
        ),
      );
      await importFuture;

      expect(httpRequests, 0);
      expect(manager.state.stage, TallyModelStage.ready);
      expect(
        manager.state.preferences.installedSource,
        TallyInstalledSource.localImport,
      );
    });

    test('H1: deleteModel during verification barrier waits and prevents stale ready commit', () async {
      final payload = _makeSyntheticGguf(128 * 1024);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.add(payload);
        await req.response.close();
      });

      final verifyEntered = Completer<void>();
      final releaseVerify = Completer<void>();
      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        verifier: (req) async {
          if (!verifyEntered.isCompleted) verifyEntered.complete();
          await releaseVerify.future;
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(manager.dispose);

      final dlFuture = manager.startDownload();
      await verifyEntered.future;

      // Request delete while download is paused inside verification.
      final deleteFuture = manager.deleteModel();
      releaseVerify.complete();

      final deleted = await deleteFuture;
      await dlFuture;

      expect(deleted, isTrue);
      expect(manager.state.stage, TallyModelStage.notDownloaded);
      expect(manager.state.installedFilePath, isNull);
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      expect(
        await File('${modelDir.path}${Platform.pathSeparator}${spec.fileName}')
            .exists(),
        isFalse,
      );
      expect(
        await File(
          '${modelDir.path}${Platform.pathSeparator}${spec.fileName}.part',
        ).exists(),
        isFalse,
      );
    });

    test('H2: cancels upstream stream promptly on continuous 500 error, oversized 200, and wrong-offset 206', () async {
      final expectedPayload = _makeSyntheticGguf(32 * 1024);

      Future<({int chunksSent, bool clientDisconnected})> runScenario(
        Future<void> Function(
          HttpRequest req,
          void Function() onChunkSent,
          bool Function() isDisconnected,
        )
        handler, {
        bool seedPart = false,
        required TallyModelErrorKind expectedError,
      }) async {
        var chunksSent = 0;
        var disconnected = false;
        final serverDone = Completer<void>();
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        server.listen((HttpRequest req) async {
          unawaited(
            req.response.done.then(
              (_) {
                disconnected = true;
                if (!serverDone.isCompleted) serverDone.complete();
              },
              onError: (Object _) {
                disconnected = true;
                if (!serverDone.isCompleted) serverDone.complete();
              },
            ),
          );
          try {
            await handler(req, () => chunksSent++, () => disconnected);
          } catch (_) {
            disconnected = true;
          } finally {
            if (!serverDone.isCompleted) serverDone.complete();
          }
        });

        final subRoot = await tempRoot.createTemp('h2_');
        final url =
            'http://${server.address.address}:${server.port}/model.gguf';
        final spec = _specForPayload(expectedPayload, hfUrl: url);

        if (seedPart) {
          final modelDir = Directory(
            '${subRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
          );
          await modelDir.create(recursive: true);
          await File(
            '${modelDir.path}${Platform.pathSeparator}${spec.fileName}.part',
          ).writeAsBytes(expectedPayload.sublist(0, 8 * 1024));
        }

        final manager = TallyModelManager(
          prefs: prefs,
          spec: spec,
          supportDirectoryProvider: () async => subRoot,
          backupExcluder: _RecordingBackupExcluder(),
        );
        addTearDown(manager.dispose);

        await manager.startDownload();
        expect(manager.state.stage, TallyModelStage.error);
        expect(manager.state.errorKind, expectedError);
        await serverDone.future.timeout(const Duration(seconds: 5));
        return (chunksSent: chunksSent, clientDisconnected: disconnected);
      }

      // 1. Continuous chunked 500 error body.
      final res500 = await runScenario((req, onChunk, isDisconnected) async {
        req.response.statusCode = HttpStatus.internalServerError;
        final block = Uint8List(64 * 1024);
        for (var i = 0; i < 200 && !isDisconnected(); i++) {
          req.response.add(block);
          onChunk();
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        if (!isDisconnected()) {
          await req.response.close();
        }
      }, expectedError: TallyModelErrorKind.httpError);
      expect(res500.clientDisconnected, isTrue);
      expect(res500.chunksSent, lessThan(40));

      // 2. Oversized 200 announcing Content-Length > expectedBytes.
      final res200 = await runScenario((req, onChunk, isDisconnected) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(
          HttpHeaders.contentLengthHeader,
          (expectedPayload.length * 100).toString(),
        );
        final block = Uint8List(64 * 1024);
        for (var i = 0; i < 200 && !isDisconnected(); i++) {
          req.response.add(block);
          onChunk();
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        if (!isDisconnected()) {
          await req.response.close();
        }
      }, expectedError: TallyModelErrorKind.responseTooLarge);
      expect(res200.clientDisconnected, isTrue);
      expect(res200.chunksSent, lessThan(40));

      // 3. Wrong-offset 206 Content-Range.
      final res206 = await runScenario(
        (req, onChunk, isDisconnected) async {
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 0-${expectedPayload.length - 1}/${expectedPayload.length}',
          );
          final block = Uint8List(8 * 1024);
          for (var i = 0; i < 200 && !isDisconnected(); i++) {
            req.response.add(block);
            onChunk();
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          if (!isDisconnected()) {
            await req.response.close();
          }
        },
        seedPart: true,
        expectedError: TallyModelErrorKind.networkError,
      );
      expect(res206.clientDisconnected, isTrue);
      expect(res206.chunksSent, lessThan(40));
    });

    test('H3: disk write failure on first chunk and mid-stream reports storageError, never hangs, and retry succeeds', () async {
      final payload = _makeSyntheticGguf(128 * 1024);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        req.response.statusCode = HttpStatus.ok;
        final half = payload.length ~/ 2;
        req.response.add(payload.sublist(0, half));
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        req.response.add(payload.sublist(half));
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);
      var failOnChunk = 1;
      var verifierCalls = 0;

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        partFileWriterFactory: (file, mode) async {
          final real = await RandomAccessPartFileWriter.open(file, mode);
          if (failOnChunk > 0) {
            return _FailingPartFileWriter(real, failOnChunkIndex: failOnChunk);
          }
          return real;
        },
        verifier: (req) {
          verifierCalls++;
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(manager.dispose);

      // 1. First-chunk write failure.
      await manager.startDownload();
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);
      expect(verifierCalls, 0);
      await manager.cancelAndDiscard();
      expect(manager.state.stage, TallyModelStage.notDownloaded);

      // 2. Mid-stream disk-full failure (chunk 2).
      failOnChunk = 2;
      await manager.startDownload();
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);
      expect(verifierCalls, 0);

      // 3. Disk space freed -> retry completes cleanly.
      failOnChunk = 0;
      await manager.cancelAndDiscard();
      await manager.startDownload();
      expect(manager.state.stage, TallyModelStage.ready);
      expect(verifierCalls, 1);
    });

    test('M1: surfaces backup exclusion failure instead of silent ready and retries without re-downloading', () async {
      final payload = _makeSyntheticGguf(96 * 1024);
      var httpRequests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        httpRequests++;
        req.response.statusCode = HttpStatus.ok;
        req.response.add(payload);
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);
      final excluder = _RecordingBackupExcluder(
        failOnPath: (path) => path.endsWith('.gguf'),
      );

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: excluder,
      );
      addTearDown(manager.dispose);

      await manager.startDownload();

      expect(httpRequests, 1);
      expect(manager.state.stage, TallyModelStage.error);
      expect(
        manager.state.errorKind,
        TallyModelErrorKind.backupExclusionFailed,
      );
      expect(manager.state.isReady, isFalse);

      // Retry when excluder throws an exception still surfaces failure cleanly.
      excluder.failOnPath = null;
      excluder.throwError = true;
      final retryFailed = await manager.retryBackupExclusion();
      expect(retryFailed, isFalse);
      expect(
        manager.state.errorKind,
        TallyModelErrorKind.backupExclusionFailed,
      );

      // Retry after backup exclusion becomes healthy: zero extra HTTP downloads.
      excluder.throwError = false;
      await manager.startDownload();

      expect(httpRequests, 1);
      expect(manager.state.stage, TallyModelStage.ready);
      expect(manager.state.isReady, isTrue);
    });

    test('M2: unified safe delete runs beforeDeleteHooks on init cleanup and returns false without throwing on unlink error', () async {
      final payload = _makeSyntheticGguf(64 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/a.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final installed = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );

      // 1. Abnormal-length official file cleaned during initialize() MUST run
      //    beforeDeleteHooks before unlinking.
      await installed.writeAsBytes(payload.sublist(0, 1024));
      var hookCalls = 0;
      final initManager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        onBeforeDeleteModel: () async {
          hookCalls++;
          expect(await installed.exists(), isTrue);
        },
      );
      addTearDown(initManager.dispose);

      await initManager.initialize();
      expect(hookCalls, 1);
      expect(await installed.exists(), isFalse);
      expect(initManager.state.stage, TallyModelStage.notDownloaded);

      // 2. Failing unlink in deleteModel() returns false without throwing.
      await installed.writeAsBytes(payload);
      final failDeleteManager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        fileUnlinker: (_) async => throw const FileSystemException('EACCES'),
      );
      addTearDown(failDeleteManager.dispose);
      await failDeleteManager.initialize();
      expect(failDeleteManager.state.stage, TallyModelStage.ready);

      final deleted = await failDeleteManager.deleteModel();
      expect(deleted, isFalse);
      expect(failDeleteManager.state.stage, TallyModelStage.error);
      expect(
        failDeleteManager.state.errorKind,
        TallyModelErrorKind.storageError,
      );
      expect(await installed.exists(), isTrue);
    });

    test('M4: deletes late temporary import copy if manager is disposed while picker is open', () async {
      final payload = _makeSyntheticGguf(64 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/a.gguf',
      );
      final lateTemp = File(
        '${tempRoot.path}${Platform.pathSeparator}late_import_copy.gguf',
      );
      await lateTemp.writeAsBytes(payload);

      final pickGate = Completer<TallyPickedFile?>();
      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        filePicker: _FakeFilePicker((_) => pickGate.future),
        backupExcluder: _RecordingBackupExcluder(),
      );

      final importFuture = manager.importLocalFile();
      manager.dispose();

      pickGate.complete(
        TallyPickedFile(
          path: lateTemp.path,
          displayName: 'late.gguf',
          isTemporaryCopy: true,
        ),
      );
      await importFuture;

      expect(await lateTemp.exists(), isFalse);
    });

    test('M5: detects same-length corrupted model on restart, runs unload hook, and deletes it', () async {
      final validPayload = _makeSyntheticGguf(128 * 1024);
      final corruptSameLength = Uint8List.fromList(validPayload);
      corruptSameLength[corruptSameLength.length - 1] ^= 0xFF;

      final spec = _specForPayload(
        validPayload,
        hfUrl: 'https://example.com/a.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final installed = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );
      await installed.writeAsBytes(corruptSameLength);

      var unloadCalls = 0;
      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        onBeforeDeleteModel: () async {
          unloadCalls++;
        },
      );
      addTearDown(manager.dispose);

      await manager.initialize();

      expect(unloadCalls, 1);
      expect(await installed.exists(), isFalse);
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.checksumMismatch);
    });

    test('L1: serializes slow setCustomUrl writes so latest keystroke is preserved', () async {
      final slowStore = _DelayedCustomUrlPrefsStore(prefs);
      final manager = TallyModelManager(
        prefs: prefs,
        prefsStore: slowStore,
        supportDirectoryProvider: () async => tempRoot,
      );
      addTearDown(manager.dispose);

      final f1 = manager.setCustomUrl('https://a');
      final f2 = manager.setCustomUrl('https://a.ex');
      final f3 = manager.setCustomUrl('https://a.example.com/m.gguf');

      // In-memory state immediately reflects latest keystroke.
      expect(
        manager.state.preferences.customUrl,
        'https://a.example.com/m.gguf',
      );

      // Drain delayed persistence gates.
      while (slowStore.pendingGates.isNotEmpty) {
        final next = slowStore.pendingGates.removeAt(0);
        if (!next.isCompleted) next.complete();
        await Future<void>.delayed(Duration.zero);
      }
      await Future.wait([f1, f2, f3]);

      expect(
        prefs.getString(TallyModelPreferencesStore.keyCustomUrl),
        'https://a.example.com/m.gguf',
      );
      expect(
        manager.state.preferences.customUrl,
        'https://a.example.com/m.gguf',
      );
    });

    test('r2 H1: cold start always re-verifies actual bytes even when mtime or receipt matches', () async {
      final payload = _makeSyntheticGguf(64 * 1024);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.add(payload);
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);

      // Install valid model & persist receipt.
      final manager1 = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager1.dispose);
      await manager1.startDownload();
      expect(manager1.state.stage, TallyModelStage.ready);
      final installed = File(manager1.state.installedFilePath!);
      final originalMtime = await installed.lastModified();

      // Case 1: Tamper last byte while preserving exact original mtime.
      final tampered1 = Uint8List.fromList(payload);
      tampered1[tampered1.length - 1] ^= 0x01;
      await installed.writeAsBytes(tampered1, flush: true);
      await installed.setLastModified(originalMtime);

      var verifyCalls2 = 0;
      var unloadCalls2 = 0;
      final manager2 = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        onBeforeDeleteModel: () async => unloadCalls2++,
        verifier: (req) {
          verifyCalls2++;
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(manager2.dispose);
      await manager2.initialize();

      expect(verifyCalls2, 1);
      expect(unloadCalls2, 1);
      expect(manager2.state.stage, TallyModelStage.error);
      expect(manager2.state.errorKind, TallyModelErrorKind.checksumMismatch);
      expect(manager2.state.isReady, isFalse);
      expect(await installed.exists(), isFalse);

      // Case 2: Write tampered file AND forge a matching receipt modifiedMillis.
      final tampered2 = Uint8List.fromList(payload);
      tampered2[tampered2.length - 1] ^= 0x02;
      await installed.writeAsBytes(tampered2, flush: true);
      final forgedMtime =
          (await installed.stat()).modified.millisecondsSinceEpoch;
      await TallyModelPreferencesStore(prefs).setVerifiedReceipt(
        TallyVerifiedFileReceipt(
          modelId: spec.id,
          fileName: spec.fileName,
          sizeBytes: spec.expectedBytes,
          modifiedMillis: forgedMtime,
          sha256: spec.expectedSha256,
        ),
      );

      var verifyCalls3 = 0;
      final manager3 = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        verifier: (req) {
          verifyCalls3++;
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(manager3.dispose);
      await manager3.initialize();

      expect(verifyCalls3, 1);
      expect(manager3.state.stage, TallyModelStage.error);
      expect(manager3.state.errorKind, TallyModelErrorKind.checksumMismatch);
      expect(manager3.state.isReady, isFalse);
      expect(await installed.exists(), isFalse);
    });

    test('r2 H2: backup retry never promotes an unverified 3-byte bad file to ready', () async {
      final validPayload = _makeSyntheticGguf(8);
      var httpRequests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        httpRequests++;
        req.response.statusCode = HttpStatus.ok;
        req.response.add(validPayload);
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(validPayload, hfUrl: url);
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final badFile = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );
      await badFile.writeAsBytes(Uint8List.fromList([0x47, 0x47, 0x55]));

      var failUnlink = true;
      final excluder = _RecordingBackupExcluder(failOnPath: (_) => true);
      var verifierCalls = 0;

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: excluder,
        fileUnlinker: (f) async {
          if (failUnlink) throw const FileSystemException('EACCES');
          await f.delete();
        },
        verifier: (req) {
          verifierCalls++;
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(manager.dispose);

      // 1. Cold start sees 3-byte bad file, unlink fails -> storageError,
      //    installedFilePath MUST be null.
      await manager.initialize();
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);
      expect(manager.state.installedFilePath, isNull);

      // 2. Retry download hits pre-download directory exclusion failure ->
      //    installedFilePath MUST remain null.
      await manager.startDownload();
      expect(manager.state.stage, TallyModelStage.error);
      expect(
        manager.state.errorKind,
        TallyModelErrorKind.backupExclusionFailed,
      );
      expect(manager.state.installedFilePath, isNull);
      expect(httpRequests, 0);

      // 3. Direct public retryBackupExclusion() against 3-byte bad file MUST
      //    re-verify and reject (NEVER promote to ready!).
      excluder.failOnPath = null;
      final directOk = await manager.retryBackupExclusion();
      expect(directOk, isFalse);
      expect(verifierCalls, greaterThanOrEqualTo(1));
      expect(manager.state.isReady, isFalse);

      // 4. Re-allow unlink & retry startDownload(): runs real download + verify.
      failUnlink = false;
      await manager.startDownload();
      expect(httpRequests, 1);
      expect(manager.state.stage, TallyModelStage.ready);
      expect(await badFile.length(), validPayload.length);
    });

    test('r2 H3: downloads 12,000 tiny chunks with O(1) cancel listener and supports mid-stream pause and cancel', () async {
      const chunkCount = 12000;
      const chunkSize = 16;
      final payload = _makeSyntheticGguf(chunkCount * chunkSize);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/tiny-chunks.gguf',
      );

      // 1. Full 12,000-chunk completion.
      final dio = Dio();
      dio.httpClientAdapter = _StreamingFakeAdapter((options, _) async {
        Stream<Uint8List> emitChunks() async* {
          for (var i = 0; i < chunkCount; i++) {
            final start = i * chunkSize;
            yield Uint8List.sublistView(payload, start, start + chunkSize);
          }
        }

        return ResponseBody(
          emitChunks(),
          200,
          headers: {
            Headers.contentLengthHeader: [payload.length.toString()],
          },
        );
      });

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: dio,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager.dispose);

      await manager.startDownload();
      expect(manager.state.stage, TallyModelStage.ready);
      expect(
        await File(manager.state.installedFilePath!).readAsBytes(),
        payload,
      );

      // Clean up before mid-stream pause & cancel checks.
      expect(await manager.deleteModel(), isTrue);

      // 2. Mid-stream pause at chunk 6,000 must actively cancel an open upstream
      //    stream (hold open at chunk 6,500 so onCancel is false before pause()).
      var pauseUpstreamCancelled = false;
      final pauseReached = Completer<void>();
      final releasePauseWrite = Completer<void>();
      final pauseDio = Dio();
      pauseDio.httpClientAdapter = _StreamingFakeAdapter((options, _) async {
        late StreamController<Uint8List> controller;
        var idx = 0;
        const holdAtChunk = 6500;
        void pump() {
          if (controller.isClosed ||
              controller.isPaused ||
              idx >= holdAtChunk) {
            return;
          }
          Future<void>.microtask(() {
            if (controller.isClosed ||
                controller.isPaused ||
                idx >= holdAtChunk) {
              return;
            }
            final start = idx * chunkSize;
            idx++;
            controller.add(
              Uint8List.sublistView(payload, start, start + chunkSize),
            );
            if (idx < holdAtChunk) {
              pump();
            }
          });
        }

        controller = StreamController<Uint8List>(
          onListen: pump,
          onResume: pump,
          onCancel: () {
            pauseUpstreamCancelled = true;
          },
        );
        return ResponseBody(
          controller.stream,
          200,
          headers: {
            Headers.contentLengthHeader: [payload.length.toString()],
          },
        );
      });

      var pauseChunksWritten = 0;
      final pauseManager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: pauseDio,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        partFileWriterFactory: (file, mode) async {
          final real = await RandomAccessPartFileWriter.open(file, mode);
          return _BarrierOnChunkWriter(
            real,
            onChunk: (chunkIndex) async {
              pauseChunksWritten = chunkIndex;
              if (chunkIndex == 6000) {
                if (!pauseReached.isCompleted) pauseReached.complete();
                await releasePauseWrite.future;
              }
            },
          );
        },
      );
      addTearDown(pauseManager.dispose);

      final pauseDl = pauseManager.startDownload();
      await pauseReached.future;
      expect(pauseUpstreamCancelled, isFalse);
      final pauseCall = pauseManager.pause();
      releasePauseWrite.complete();
      await Future.wait([pauseDl, pauseCall]);

      expect(pauseUpstreamCancelled, isTrue);
      expect(pauseManager.state.stage, TallyModelStage.paused);
      expect(pauseChunksWritten, 6000);
      expect(pauseManager.state.downloadedBytes, 6000 * chunkSize);
      final partFile = File(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}${Platform.pathSeparator}${spec.fileName}.part',
      );
      expect(await partFile.length(), 6000 * chunkSize);
      await pauseManager.cancelAndDiscard();
      expect(await partFile.exists(), isFalse);

      // 3. Mid-stream cancelAndDiscard at chunk 6,000 must actively cancel an
      //    open upstream stream (hold open at chunk 6,500) and remove .part.
      var cancelUpstreamCancelled = false;
      final cancelReached = Completer<void>();
      final releaseCancelWrite = Completer<void>();
      final cancelDio = Dio();
      cancelDio.httpClientAdapter = _StreamingFakeAdapter((options, _) async {
        late StreamController<Uint8List> controller;
        var idx = 0;
        const holdAtChunk = 6500;
        void pump() {
          if (controller.isClosed ||
              controller.isPaused ||
              idx >= holdAtChunk) {
            return;
          }
          Future<void>.microtask(() {
            if (controller.isClosed ||
                controller.isPaused ||
                idx >= holdAtChunk) {
              return;
            }
            final start = idx * chunkSize;
            idx++;
            controller.add(
              Uint8List.sublistView(payload, start, start + chunkSize),
            );
            if (idx < holdAtChunk) {
              pump();
            }
          });
        }

        controller = StreamController<Uint8List>(
          onListen: pump,
          onResume: pump,
          onCancel: () {
            cancelUpstreamCancelled = true;
          },
        );
        return ResponseBody(
          controller.stream,
          200,
          headers: {
            Headers.contentLengthHeader: [payload.length.toString()],
          },
        );
      });

      final cancelManager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: cancelDio,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        partFileWriterFactory: (file, mode) async {
          final real = await RandomAccessPartFileWriter.open(file, mode);
          return _BarrierOnChunkWriter(
            real,
            onChunk: (chunkIndex) async {
              if (chunkIndex == 6000) {
                if (!cancelReached.isCompleted) cancelReached.complete();
                await releaseCancelWrite.future;
              }
            },
          );
        },
      );
      addTearDown(cancelManager.dispose);

      final cancelDl = cancelManager.startDownload();
      await cancelReached.future;
      expect(cancelUpstreamCancelled, isFalse);
      final cancelCall = cancelManager.cancelAndDiscard();
      releaseCancelWrite.complete();
      await Future.wait([cancelDl, cancelCall]);

      expect(cancelUpstreamCancelled, isTrue);
      expect(cancelManager.state.stage, TallyModelStage.notDownloaded);
      expect(await partFile.exists(), isFalse);
    });

    test('r2 M1: pauses upstream stream BEFORE slow file open and cancels cleanly on open failure', () async {
      final payload = _makeSyntheticGguf(32);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/slow-open.gguf',
      );

      var chunksEmittedBeforeOpenDone = 0;
      var openFinished = false;
      var upstreamCancelled = false;

      final dio = Dio();
      dio.httpClientAdapter = _StreamingFakeAdapter((options, _) async {
        late StreamController<Uint8List> controller;
        var index = 0;
        void schedulePump() {
          if (controller.isPaused || controller.isClosed || index >= 200) {
            return;
          }
          Timer(const Duration(milliseconds: 1), () {
            if (controller.isPaused || controller.isClosed || index >= 200) {
              return;
            }
            index++;
            if (!openFinished) chunksEmittedBeforeOpenDone++;
            controller.add(Uint8List(128));
            schedulePump();
          });
        }

        controller = StreamController<Uint8List>(
          onListen: schedulePump,
          onResume: schedulePump,
          onCancel: () {
            upstreamCancelled = true;
          },
        );
        return ResponseBody(controller.stream, 200);
      });

      // Slow writer open (80ms) that succeeds -> upstream must not flood
      // hundreds of chunks while writer is still opening.
      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: dio,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        partFileWriterFactory: (file, mode) async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          openFinished = true;
          throw const FileSystemException('Simulated open failure');
        },
      );
      addTearDown(manager.dispose);

      await manager.startDownload();

      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);
      expect(chunksEmittedBeforeOpenDone, lessThanOrEqualTo(2));
      expect(upstreamCancelled, isTrue);
    });

    test('r2 M2: closes source reader cleanly without leaking FDs when staging open or write fails', () async {
      final payload = _makeSyntheticGguf(64 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/a.gguf',
      );
      final sourceFile = File(
        '${tempRoot.path}${Platform.pathSeparator}non_temp_src.gguf',
      );
      await sourceFile.writeAsBytes(payload);

      var failMode = 'open';
      var openedReaders = 0;
      var closedReaders = 0;
      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        sourceFileOpener: (file) async {
          openedReaders++;
          final raw = await file.open(mode: FileMode.read);
          return _TrackingRandomAccessFile(raw, onClose: () => closedReaders++);
        },
        filePicker: _FakeFilePicker(
          (_) async => TallyPickedFile(
            path: sourceFile.path,
            displayName: 'src.gguf',
            isTemporaryCopy: false,
          ),
        ),
        partFileWriterFactory: (file, mode) async {
          if (failMode == 'open') {
            throw const FileSystemException('Target open failed');
          }
          final real = await RandomAccessPartFileWriter.open(file, mode);
          return _FailingPartFileWriter(real, failOnChunkIndex: 1);
        },
      );
      addTearDown(manager.dispose);

      // Repeatedly trigger target open failure -> must not leak reader FDs.
      for (var i = 0; i < 8; i++) {
        await manager.importLocalFile();
        expect(manager.state.stage, TallyModelStage.error);
        expect(manager.state.errorKind, TallyModelErrorKind.storageError);
      }

      // Trigger disk-full failure on first chunk write.
      failMode = 'write';
      await manager.importLocalFile();
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);

      // Directly assert every opened source reader had close() invoked (L2).
      expect(openedReaders, 9);
      expect(closedReaders, 9);

      // Staging artifacts must be cleaned up, while original non-temp source stays intact.
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      final leftover = modelDir
          .listSync()
          .where((e) => e.path.contains('.staging.'))
          .toList();
      expect(leftover, isEmpty);
      expect(await sourceFile.exists(), isTrue);
    });

    test('r2 M3: verifies closed private staging file so mutating source mid-copy cannot corrupt installed model', () async {
      final validPayload = _makeSyntheticGguf(512 * 1024);
      final spec = _specForPayload(
        validPayload,
        hfUrl: 'https://example.com/a.gguf',
      );

      // Seed an already-installed valid official model.
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final official = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );
      await official.writeAsBytes(validPayload);

      // Non-temporary source starts valid, then gets tampered on chunk 1 write.
      final sourceFile = File(
        '${tempRoot.path}${Platform.pathSeparator}mutable_src.gguf',
      );
      await sourceFile.writeAsBytes(validPayload);

      var tamperedSource = false;
      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        filePicker: _FakeFilePicker(
          (_) async => TallyPickedFile(
            path: sourceFile.path,
            displayName: 'mutable_src.gguf',
            isTemporaryCopy: false,
          ),
        ),
        partFileWriterFactory: (file, mode) async {
          final real = await RandomAccessPartFileWriter.open(file, mode);
          return _MutatingSourceOnFirstChunkWriter(
            real,
            onFirstChunk: () async {
              if (!tamperedSource) {
                tamperedSource = true;
                final mutated = Uint8List.fromList(validPayload);
                mutated[mutated.length - 1] ^= 0xAA;
                await sourceFile.writeAsBytes(mutated, flush: true);
              }
            },
          );
        },
      );
      addTearDown(manager.dispose);

      await manager.importLocalFile();

      // Staging copy captured the tampered tail -> verification MUST reject
      // it and leave the existing valid official model completely untouched!
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.checksumMismatch);
      expect(await official.readAsBytes(), validPayload);
    });

    test('r2 M4: synchronous deleteModel re-entry from ValueNotifier listener unlocks cleanly', () async {
      final manager = TallyModelManager(
        prefs: prefs,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager.dispose);

      await manager.setSourceMode(TallyDownloadSource.custom);
      await manager.setCustomUrl('ftp://invalid-scheme.example/model.gguf');

      Future<bool>? reentrantDelete;
      manager.addListener(() {
        if (manager.state.stage == TallyModelStage.error &&
            manager.state.errorKind == TallyModelErrorKind.invalidCustomUrl &&
            reentrantDelete == null) {
          reentrantDelete = manager.deleteModel();
        }
      });

      await manager.startDownload();
      expect(reentrantDelete, isNotNull);
      final deleted = await reentrantDelete!;
      expect(deleted, isTrue);

      // Lock MUST be completely released so subsequent initialize(force: true) runs.
      await manager.initialize(force: true);
      expect(manager.state.stage, TallyModelStage.notDownloaded);
    });

    test('r2 M5: disposed instance A cannot delete new instance B .part in the same directory', () async {
      final payload = _makeSyntheticGguf(128 * 1024);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.add(payload);
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/model.gguf';
      final spec = _specForPayload(payload, hfUrl: url);

      final aEnteredVerify = Completer<void>();
      final releaseA = Completer<void>();

      final managerA = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        verifier: (req) async {
          if (!aEnteredVerify.isCompleted) aEnteredVerify.complete();
          await releaseA.future;
          return verifyGgufFileInIsolate(req);
        },
      );

      final aDownload = managerA.startDownload();
      await aEnteredVerify.future;

      // Dispose A while its verification is still blocked, then start B on
      // the exact same directory.
      managerA.dispose();

      final managerB = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(managerB.dispose);

      final bDownload = managerB.startDownload();
      // Release A: per-directory lock ensures A unwinds cleanly BEFORE B runs.
      releaseA.complete();

      await Future.wait([aDownload, bDownload]);

      expect(managerB.state.stage, TallyModelStage.ready);
      expect(
        sha256
            .convert(
              await File(managerB.state.installedFilePath!).readAsBytes(),
            )
            .toString(),
        spec.expectedSha256,
      );
    });

    test('r2 M6: cancelAndDiscard before rename aborts install; cancel after rename rolls back official file cleanly', () async {
      final payload = _makeSyntheticGguf(96 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/a.gguf',
      );
      final sourceFile = File(
        '${tempRoot.path}${Platform.pathSeparator}import_m6.gguf',
      );
      await sourceFile.writeAsBytes(payload);
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      final official = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );

      // Part A: cancel BEFORE rename (inside verification barrier).
      final verifyGate = Completer<void>();
      final releaseVerify = Completer<void>();
      final managerPre = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        filePicker: _FakeFilePicker(
          (_) async => TallyPickedFile(
            path: sourceFile.path,
            displayName: 'm6.gguf',
            isTemporaryCopy: false,
          ),
        ),
        verifier: (req) async {
          if (!verifyGate.isCompleted) verifyGate.complete();
          await releaseVerify.future;
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(managerPre.dispose);

      final importPre = managerPre.importLocalFile();
      await verifyGate.future;
      final cancelPre = managerPre.cancelAndDiscard();
      releaseVerify.complete();
      await Future.wait([importPre, cancelPre]);

      expect(managerPre.state.stage, TallyModelStage.notDownloaded);
      expect(await official.exists(), isFalse);

      // Part B: cancel AFTER rename commit (while awaiting excludeFromBackup).
      final backupEntered = Completer<void>();
      final releaseBackup = Completer<void>();
      var rollbackHookCalled = false;

      final managerPost = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        filePicker: _FakeFilePicker(
          (_) async => TallyPickedFile(
            path: sourceFile.path,
            displayName: 'm6.gguf',
            isTemporaryCopy: false,
          ),
        ),
        onBeforeDeleteModel: () async {
          rollbackHookCalled = true;
        },
        backupExcluder: _CallbackBackupExcluder((path) async {
          if (path.endsWith('.gguf')) {
            if (!backupEntered.isCompleted) backupEntered.complete();
            await releaseBackup.future;
          }
          return true;
        }),
      );
      addTearDown(managerPost.dispose);

      final importPost = managerPost.importLocalFile();
      await backupEntered.future;
      // Official file has already been atomically committed on disk.
      expect(await official.exists(), isTrue);

      final cancelPost = managerPost.cancelAndDiscard();
      releaseBackup.complete();
      await Future.wait([importPost, cancelPost]);

      // Rollback MUST delete the committed file so UI and disk agree 100%.
      expect(rollbackHookCalled, isTrue);
      expect(await official.exists(), isFalse);
      expect(managerPost.state.stage, TallyModelStage.notDownloaded);
      expect(managerPost.state.installedFilePath, isNull);
    });

    test('r2 M7: receipt persistence errors never escape, never hang initialize in verifying, and never leave deleteModel in ready', () async {
      final payload = _makeSyntheticGguf(64 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/a.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final official = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );
      await official.writeAsBytes(payload);

      // 1. Receipt write throws during initialize(): must catch cleanly,
      //    exit verifying, and allow a subsequent plain initialize() retry.
      final failingStore = _FailingReceiptPrefsStore(prefs)
        ..failOnWriteReceipt = true;
      final manager = TallyModelManager(
        prefs: prefs,
        prefsStore: failingStore,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager.dispose);

      await manager.initialize();
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);
      expect(manager.state.installedFilePath, isNull);

      // Recover prefs store -> plain initialize() (without force) succeeds!
      failingStore.failOnWriteReceipt = false;
      await manager.initialize();
      expect(manager.state.stage, TallyModelStage.ready);

      // 2. Receipt clear throws during deleteModel() after file unlink:
      //    must return false without throwing and MUST NOT stay ready!
      failingStore.failOnClearReceipt = true;
      final deleted = await manager.deleteModel();
      expect(deleted, isFalse);
      expect(await official.exists(), isFalse);
      expect(manager.state.isReady, isFalse);
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.installedFilePath, isNull);
    });

    test('r3 M5: directory aliases (/support vs /support/.) share one canonical physical directory lock', () async {
      final payload = _makeSyntheticGguf(8);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((HttpRequest req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.add(payload);
        await req.response.close();
      });

      final url = 'http://${server.address.address}:${server.port}/alias.gguf';
      final spec = _specForPayload(payload, hfUrl: url);

      final aEnteredVerify = Completer<void>();
      final releaseA = Completer<void>();
      var bStartedVerify = false;

      final managerA = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        verifier: (req) async {
          if (!aEnteredVerify.isCompleted) aEnteredVerify.complete();
          await releaseA.future;
          return verifyGgufFileInIsolate(req);
        },
      );

      final aDownload = managerA.startDownload();
      await aEnteredVerify.future;
      managerA.dispose();

      // Alias path `/support/.` must map to the EXACT same physical directory lock.
      final aliasRoot = Directory('${tempRoot.path}${Platform.pathSeparator}.');
      final managerB = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => aliasRoot,
        backupExcluder: _RecordingBackupExcluder(),
        verifier: (req) async {
          bStartedVerify = true;
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(managerB.dispose);

      final bDownload = managerB.startDownload();
      // Give B a brief window; because it shares A's physical directory lock,
      // B MUST still be blocked waiting for A to release the lock.
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(bStartedVerify, isFalse);

      releaseA.complete();
      await Future.wait([aDownload, bDownload]);

      expect(bStartedVerify, isTrue);
      expect(managerB.state.stage, TallyModelStage.ready);
      expect(
        await File(managerB.state.installedFilePath!).readAsBytes(),
        payload,
      );
    });

    test('r3 M5: cancelAndDiscard cleans up inside existing lock and never deletes successor B .part', () async {
      final payload = _makeSyntheticGguf(8);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/handoff.gguf',
      );

      final aEnteredVerify = Completer<void>();
      final releaseA = Completer<void>();

      final dioA = Dio();
      dioA.httpClientAdapter = _StreamingFakeAdapter(
        (options, _) async => ResponseBody.fromBytes(payload, 200),
      );
      final managerA = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: dioA,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        verifier: (req) async {
          if (!aEnteredVerify.isCompleted) aEnteredVerify.complete();
          await releaseA.future;
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(managerA.dispose);

      // B streams first 4 bytes and pauses on a barrier so we can pause B.
      final bWroteFirstHalf = Completer<void>();
      final releaseBStream = Completer<void>();
      final dioB = Dio();
      dioB.httpClientAdapter = _StreamingFakeAdapter((options, _) async {
        late StreamController<Uint8List> controller;
        controller = StreamController<Uint8List>(
          onListen: () {
            controller.add(Uint8List.sublistView(payload, 0, 4));
            releaseBStream.future.then((_) {
              if (!controller.isClosed) {
                controller.add(Uint8List.sublistView(payload, 4, 8));
                controller.close();
              }
            });
          },
        );
        return ResponseBody(
          controller.stream,
          200,
          headers: {
            Headers.contentLengthHeader: ['8'],
          },
        );
      });

      final managerB = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: dioB,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        partFileWriterFactory: (file, mode) async {
          final real = await RandomAccessPartFileWriter.open(file, mode);
          return _BarrierOnChunkWriter(
            real,
            onChunk: (chunkIndex) async {
              if (chunkIndex == 1 && !bWroteFirstHalf.isCompleted) {
                bWroteFirstHalf.complete();
              }
            },
          );
        },
      );
      addTearDown(managerB.dispose);

      // 1. A enters verify holding the directory lock; B queues behind A.
      final aDownload = managerA.startDownload();
      await aEnteredVerify.future;
      final bDownload = managerB.startDownload();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // 2. A calls cancelAndDiscard() while B is queued; release A.
      final aCancel = managerA.cancelAndDiscard();
      releaseA.complete();

      // 3. B acquires the lock, writes 4 B, and pauses.
      await bWroteFirstHalf.future;
      final bPause = managerB.pause();
      if (!releaseBStream.isCompleted) releaseBStream.complete();

      await Future.wait([aDownload, aCancel, bDownload, bPause]);

      // 4. B must remain paused with 4 B AND its 4 B .part file MUST exist on disk!
      final partFile = File(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}${Platform.pathSeparator}${spec.fileName}.part',
      );
      expect(managerB.state.stage, TallyModelStage.paused);
      expect(managerB.state.downloadedBytes, 4);
      expect(await partFile.exists(), isTrue);
      expect(await partFile.length(), 4);

      // Even an extra idle A.cancelAndDiscard() must respect B's .part ownership.
      await managerA.cancelAndDiscard();
      expect(await partFile.exists(), isTrue);
      expect(await partFile.length(), 4);
    });

    test('r3 M6: cancelling import while a valid model is installed restores ready instead of sticking in verifying', () async {
      final payload = _makeSyntheticGguf(64 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m6-ready.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final official = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );
      await official.writeAsBytes(payload);

      final sourceFile = File(
        '${tempRoot.path}${Platform.pathSeparator}new_import.gguf',
      );
      await sourceFile.writeAsBytes(payload);

      var blockNextVerify = false;
      final verifyEntered = Completer<void>();
      final releaseVerify = Completer<void>();

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        filePicker: _FakeFilePicker(
          (_) async => TallyPickedFile(
            path: sourceFile.path,
            displayName: 'new_import.gguf',
            isTemporaryCopy: false,
          ),
        ),
        verifier: (req) async {
          if (blockNextVerify) {
            if (!verifyEntered.isCompleted) verifyEntered.complete();
            await releaseVerify.future;
          }
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(manager.dispose);

      await manager.initialize();
      expect(manager.state.stage, TallyModelStage.ready);

      blockNextVerify = true;
      final importFuture = manager.importLocalFile();
      await verifyEntered.future;
      expect(manager.state.stage, TallyModelStage.verifying);

      final cancelFuture = manager.cancelAndDiscard();
      releaseVerify.complete();
      await Future.wait([importFuture, cancelFuture]);

      expect(manager.state.stage, TallyModelStage.ready);
      expect(manager.state.installedFilePath, official.path);
      expect(await official.readAsBytes(), payload);
    });

    test('r3 M6: cancelling download after 3-byte bad-file unlink failure restores error state instead of sticking in downloading', () async {
      final payload = _makeSyntheticGguf(8);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m6-bad.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final badFile = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );
      await badFile.writeAsBytes(const [1, 2, 3]);

      final wrote4Bytes = Completer<void>();
      final releaseStream = Completer<void>();
      final dio = Dio();
      dio.httpClientAdapter = _StreamingFakeAdapter((options, _) async {
        late StreamController<Uint8List> controller;
        controller = StreamController<Uint8List>(
          onListen: () {
            controller.add(Uint8List.sublistView(payload, 0, 4));
            releaseStream.future.then((_) {
              if (!controller.isClosed) {
                controller.add(Uint8List.sublistView(payload, 4, 8));
                controller.close();
              }
            });
          },
        );
        return ResponseBody(
          controller.stream,
          200,
          headers: {
            Headers.contentLengthHeader: ['8'],
          },
        );
      });

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: dio,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        fileUnlinker: (file) async {
          if (file.path == badFile.path) {
            throw const FileSystemException('Permission denied');
          }
          await file.delete();
        },
        partFileWriterFactory: (file, mode) async {
          final real = await RandomAccessPartFileWriter.open(file, mode);
          return _BarrierOnChunkWriter(
            real,
            onChunk: (chunkIndex) async {
              if (chunkIndex == 1 && !wrote4Bytes.isCompleted) {
                wrote4Bytes.complete();
              }
            },
          );
        },
      );
      addTearDown(manager.dispose);

      await manager.initialize();
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);

      final dl = manager.startDownload();
      await wrote4Bytes.future;
      expect(manager.state.stage, TallyModelStage.downloading);

      final cancel = manager.cancelAndDiscard();
      releaseStream.complete();
      await Future.wait([dl, cancel]);

      // Must return to operable storageError — NEVER stuck in downloading!
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);
      expect(await badFile.exists(), isTrue);
      expect(await File('${badFile.path}.part').exists(), isFalse);
    });

    test('r3 M6: post-commit cancel with failed rollback unlink and directory lookup error preserves storageError', () async {
      final payload = _makeSyntheticGguf(64 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m6-rollback.gguf',
      );
      final sourceFile = File(
        '${tempRoot.path}${Platform.pathSeparator}m6_rollback_src.gguf',
      );
      await sourceFile.writeAsBytes(payload);
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      final official = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );

      final backupEntered = Completer<void>();
      final releaseBackup = Completer<void>();
      var failDirectoryLookup = false;

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async {
          if (failDirectoryLookup) {
            throw const FileSystemException('Support dir unavailable');
          }
          return tempRoot;
        },
        filePicker: _FakeFilePicker(
          (_) async => TallyPickedFile(
            path: sourceFile.path,
            displayName: 'm6_rollback_src.gguf',
            isTemporaryCopy: false,
          ),
        ),
        fileUnlinker: (file) async {
          if (file.path == official.path) {
            throw const FileSystemException('Rollback unlink failed');
          }
          await file.delete();
        },
        backupExcluder: _CallbackBackupExcluder((path) async {
          if (path.endsWith('.gguf')) {
            if (!backupEntered.isCompleted) backupEntered.complete();
            await releaseBackup.future;
          }
          return true;
        }),
      );
      addTearDown(manager.dispose);

      final importFuture = manager.importLocalFile();
      await backupEntered.future;
      expect(await official.exists(), isTrue);

      // Fail any subsequent directory lookup while rollback unlink also fails.
      failDirectoryLookup = true;
      final cancelFuture = manager.cancelAndDiscard();
      releaseBackup.complete();
      await Future.wait([importFuture, cancelFuture]);

      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);
      expect(await official.exists(), isTrue);

      // A follow-up idle cancelAndDiscard while directory lookup fails must
      // ALSO keep storageError rather than inferring notDownloaded.
      await manager.cancelAndDiscard();
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);
    });

    test('r3 M7: plain initialize() retries cleanup after wrong-length bad-file unlink failure', () async {
      final payload = _makeSyntheticGguf(8);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m7-short.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final badFile = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );
      await badFile.writeAsBytes(const [1, 2, 3]);

      var failUnlink = true;
      var unlinkAttempts = 0;
      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        fileUnlinker: (file) async {
          unlinkAttempts++;
          if (failUnlink) {
            throw const FileSystemException('Read-only volume');
          }
          await file.delete();
        },
      );
      addTearDown(manager.dispose);

      await manager.initialize();
      expect(unlinkAttempts, 1);
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);
      expect(await badFile.exists(), isTrue);

      // Recover permissions -> plain initialize() (without force) MUST retry!
      failUnlink = false;
      await manager.initialize();
      expect(unlinkAttempts, 2);
      expect(await badFile.exists(), isFalse);
      expect(manager.state.stage, TallyModelStage.notDownloaded);
    });

    test('r3 M7: plain initialize() retries cleanup after same-length corrupt-file unlink failure', () async {
      final validPayload = _makeSyntheticGguf(64 * 1024);
      final corruptPayload = Uint8List.fromList(validPayload);
      corruptPayload[corruptPayload.length - 1] ^= 0xFF;
      final spec = _specForPayload(
        validPayload,
        hfUrl: 'https://example.com/m7-corrupt.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final badFile = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );
      await badFile.writeAsBytes(corruptPayload);

      var failUnlink = true;
      var unlinkAttempts = 0;
      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        fileUnlinker: (file) async {
          unlinkAttempts++;
          if (failUnlink) {
            throw const FileSystemException('Read-only volume');
          }
          await file.delete();
        },
      );
      addTearDown(manager.dispose);

      await manager.initialize();
      expect(unlinkAttempts, 1);
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.storageError);
      expect(await badFile.exists(), isTrue);

      // Recover permissions -> plain initialize() (without force) MUST retry!
      failUnlink = false;
      await manager.initialize();
      expect(unlinkAttempts, 2);
      expect(await badFile.exists(), isFalse);
      expect(manager.state.stage, TallyModelStage.error);
      expect(manager.state.errorKind, TallyModelErrorKind.checksumMismatch);
    });

    test('r3 M11: importLocalFile enforces directory backup exclusion BEFORE creating any staging file', () async {
      final payload = _makeSyntheticGguf(64 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m11-dir.gguf',
      );
      final sourceFile = File(
        '${tempRoot.path}${Platform.pathSeparator}m11_src.gguf',
      );
      await sourceFile.writeAsBytes(payload);

      var writerOpened = false;
      final backupExcluder = _RecordingBackupExcluder(failOnPath: (_) => true);

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: backupExcluder,
        filePicker: _FakeFilePicker(
          (_) async => TallyPickedFile(
            path: sourceFile.path,
            displayName: 'm11_src.gguf',
            isTemporaryCopy: false,
          ),
        ),
        partFileWriterFactory: (file, mode) async {
          writerOpened = true;
          return RandomAccessPartFileWriter.open(file, mode);
        },
      );
      addTearDown(manager.dispose);

      await manager.importLocalFile();

      expect(manager.state.stage, TallyModelStage.error);
      expect(
        manager.state.errorKind,
        TallyModelErrorKind.backupExclusionFailed,
      );
      expect(manager.state.installedFilePath, isNull);
      expect(backupExcluder.excludedPaths, isNotEmpty);
      expect(writerOpened, isFalse);

      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      final stagingLeftovers = modelDir
          .listSync()
          .where((e) => e.path.contains('.staging.'))
          .toList();
      expect(stagingLeftovers, isEmpty);
    });

    test('r3 M11: initialize() automatically reclaims orphan staging files left by interrupted imports', () async {
      final payload = _makeSyntheticGguf(32 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m11-orphan.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final orphanStaging = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}.staging.1.5',
      );
      await orphanStaging.writeAsBytes(payload);
      final unrelatedFile = File(
        '${modelDir.path}${Platform.pathSeparator}other-model.gguf.staging.1.1',
      );
      await unrelatedFile.writeAsBytes(const [9, 8, 7]);

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager.dispose);

      await manager.initialize();

      expect(manager.state.stage, TallyModelStage.notDownloaded);
      expect(await orphanStaging.exists(), isFalse);
      expect(await unrelatedFile.exists(), isTrue);
    });

    test('r3 M11: deleteModel() reclaims orphan staging files and concurrent operations protect active staging copies', () async {
      final payload = _makeSyntheticGguf(64 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m11-delete.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);

      // 1. deleteModel() cleans up orphan staging for this model without touching other models.
      final orphanA = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}.staging.1.5',
      );
      await orphanA.writeAsBytes(payload);
      final otherModelStaging = File(
        '${modelDir.path}${Platform.pathSeparator}other-model.gguf.staging.1.1',
      );
      await otherModelStaging.writeAsBytes(const [1, 2, 3]);

      final deleteManager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(deleteManager.dispose);

      expect(await deleteManager.deleteModel(), isTrue);
      expect(await orphanA.exists(), isFalse);
      expect(await otherModelStaging.exists(), isTrue);

      // 2. Active staging copy protection: while A is verifying its live staging
      //    copy, a pre-seeded orphan exists and B calls initialize() on the same
      //    directory. A's active staging copy must remain intact so A succeeds,
      //    and B reclaims only the orphan once it acquires the directory lock.
      final sourceFile = File(
        '${tempRoot.path}${Platform.pathSeparator}m11_active_src.gguf',
      );
      await sourceFile.writeAsBytes(payload);
      final orphanB = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}.staging.99.99',
      );
      await orphanB.writeAsBytes(const [4, 5, 6]);

      final aVerifyEntered = Completer<void>();
      final releaseAVerify = Completer<void>();
      late String activeStagingPath;

      final managerA = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        filePicker: _FakeFilePicker(
          (_) async => TallyPickedFile(
            path: sourceFile.path,
            displayName: 'm11_active_src.gguf',
            isTemporaryCopy: false,
          ),
        ),
        verifier: (req) async {
          activeStagingPath = req.path;
          if (!aVerifyEntered.isCompleted) aVerifyEntered.complete();
          await releaseAVerify.future;
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(managerA.dispose);

      final managerB = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(managerB.dispose);

      final aImport = managerA.importLocalFile();
      await aVerifyEntered.future;
      expect(await File(activeStagingPath).exists(), isTrue);

      final bInit = managerB.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      // Active staging copy is STILL protected while A is verifying.
      expect(await File(activeStagingPath).exists(), isTrue);

      releaseAVerify.complete();
      await Future.wait([aImport, bInit]);

      expect(managerA.state.stage, TallyModelStage.ready);
      expect(managerB.state.stage, TallyModelStage.ready);
      expect(await orphanB.exists(), isFalse);
      expect(await otherModelStaging.exists(), isTrue);
    });

    test('r4 M6a: cancelAndDiscard during writer.close() on oversized stream exits downloading cleanly', () async {
      final payload = _makeSyntheticGguf(8);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m6a-oversized.gguf',
      );

      final closeEntered = Completer<void>();
      final releaseClose = Completer<void>();

      Dio buildOversizedDio() {
        final d = Dio();
        d.httpClientAdapter = _StreamingFakeAdapter((options, _) async {
          late StreamController<Uint8List> controller;
          controller = StreamController<Uint8List>(
            onListen: () {
              // 4 B + 5 B = 9 B > 8 B limit (no Content-Length header).
              controller.add(Uint8List.fromList(const [1, 2, 3, 4]));
              Future<void>.microtask(() {
                if (!controller.isClosed) {
                  controller.add(Uint8List.fromList(const [5, 6, 7, 8, 9]));
                }
              });
            },
          );
          return ResponseBody(controller.stream, 200);
        });
        return d;
      }

      // 1. Concurrent cancelAndDiscard while awaiting writer.close() on oversized stream.
      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: buildOversizedDio(),
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        partFileWriterFactory: (file, mode) async {
          final real = await RandomAccessPartFileWriter.open(file, mode);
          return _BarrierOnCloseWriter(
            real,
            onClose: () async {
              if (!closeEntered.isCompleted) closeEntered.complete();
              await releaseClose.future;
            },
          );
        },
      );
      addTearDown(manager.dispose);

      final dl = manager.startDownload();
      await closeEntered.future;
      final cancel = manager.cancelAndDiscard();
      releaseClose.complete();
      await Future.wait([dl, cancel]);

      final partFile = File(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}${Platform.pathSeparator}${spec.fileName}.part',
      );
      expect(manager.state.stage, TallyModelStage.notDownloaded);
      expect(await partFile.exists(), isFalse);

      // 2. Control run without cancel still reports responseTooLarge.
      final controlManager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: buildOversizedDio(),
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(controlManager.dispose);

      await controlManager.startDownload();
      expect(controlManager.state.stage, TallyModelStage.error);
      expect(
        controlManager.state.errorKind,
        TallyModelErrorKind.responseTooLarge,
      );
      expect(await partFile.exists(), isFalse);
    });

    test('r4 M6a: cancelAndDiscard during HTTP 500 rejection stream cleanup exits downloading and deletes .part', () async {
      final payload = _makeSyntheticGguf(8);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m6a-500.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final partFile = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}.part',
      );
      await partFile.writeAsBytes(payload.sublist(0, 4));

      final cancelCleanupEntered = Completer<void>();
      final releaseCancelCleanup = Completer<void>();

      final dio = Dio();
      dio.httpClientAdapter = _StreamingFakeAdapter((options, _) async {
        late StreamController<Uint8List> controller;
        controller = StreamController<Uint8List>(
          onCancel: () async {
            if (!cancelCleanupEntered.isCompleted) {
              cancelCleanupEntered.complete();
            }
            await releaseCancelCleanup.future;
          },
        );
        return ResponseBody(controller.stream, 500);
      });

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: dio,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(manager.dispose);

      await manager.initialize();
      expect(manager.state.stage, TallyModelStage.paused);
      expect(manager.state.downloadedBytes, 4);

      final dl = manager.startDownload();
      await cancelCleanupEntered.future;
      final cancel = manager.cancelAndDiscard();
      releaseCancelCleanup.complete();
      await Future.wait([dl, cancel]);

      expect(manager.state.stage, TallyModelStage.notDownloaded);
      expect(await partFile.exists(), isFalse);
    });

    test('r4 M6a: cancelAndDiscard during writer.close() on oversized local import exits verifying cleanly', () async {
      final payload = _makeSyntheticGguf(8);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m6a-import.gguf',
      );
      final oversizedSource = File(
        '${tempRoot.path}${Platform.pathSeparator}oversized_import.gguf',
      );
      await oversizedSource.writeAsBytes(Uint8List(16));

      final closeEntered = Completer<void>();
      final releaseClose = Completer<void>();

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        filePicker: _FakeFilePicker(
          (_) async => TallyPickedFile(
            path: oversizedSource.path,
            displayName: 'oversized_import.gguf',
            isTemporaryCopy: false,
          ),
        ),
        partFileWriterFactory: (file, mode) async {
          final real = await RandomAccessPartFileWriter.open(file, mode);
          return _BarrierOnCloseWriter(
            real,
            onClose: () async {
              if (!closeEntered.isCompleted) closeEntered.complete();
              await releaseClose.future;
            },
          );
        },
      );
      addTearDown(manager.dispose);

      final imp = manager.importLocalFile();
      await closeEntered.future;
      final cancel = manager.cancelAndDiscard();
      releaseClose.complete();
      await Future.wait([imp, cancel]);

      expect(manager.state.stage, TallyModelStage.notDownloaded);
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      final leftovers = modelDir
          .listSync()
          .where((e) => e.path.contains('.staging.'))
          .toList();
      expect(leftovers, isEmpty);
    });

    test('r4 M5a: cancelled import rollback preserves sibling B paused 4-byte .part so B resumes from offset 4', () async {
      final payload = _makeSyntheticGguf(8);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m5a-handoff.gguf',
      );
      final importSource = File(
        '${tempRoot.path}${Platform.pathSeparator}m5a_import.gguf',
      );
      await importSource.writeAsBytes(payload);

      final aPickerEntered = Completer<void>();
      final releaseAPicker = Completer<void>();
      final aBackupEntered = Completer<void>();
      final releaseABackup = Completer<void>();

      final managerA = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        filePicker: _FakeFilePicker((_) async {
          if (!aPickerEntered.isCompleted) aPickerEntered.complete();
          await releaseAPicker.future;
          return TallyPickedFile(
            path: importSource.path,
            displayName: 'm5a_import.gguf',
            isTemporaryCopy: false,
          );
        }),
        backupExcluder: _CallbackBackupExcluder((path) async {
          if (path.endsWith('.gguf')) {
            if (!aBackupEntered.isCompleted) aBackupEntered.complete();
            await releaseABackup.future;
          }
          return true;
        }),
      );
      addTearDown(managerA.dispose);

      // B downloads first 4 bytes and pauses; on resume expects Range: bytes=4-.
      final bWroteFirstHalf = Completer<void>();
      final releaseBFirstStream = Completer<void>();
      String? resumeRangeHeader;
      var bRequestCount = 0;

      final dioB = Dio();
      dioB.httpClientAdapter = _StreamingFakeAdapter((options, _) async {
        bRequestCount++;
        if (bRequestCount == 1) {
          late StreamController<Uint8List> controller;
          controller = StreamController<Uint8List>(
            onListen: () {
              controller.add(Uint8List.sublistView(payload, 0, 4));
              releaseBFirstStream.future.then((_) {
                if (!controller.isClosed) {
                  controller.add(Uint8List.sublistView(payload, 4, 8));
                  controller.close();
                }
              });
            },
          );
          return ResponseBody(
            controller.stream,
            200,
            headers: {
              Headers.contentLengthHeader: ['8'],
            },
          );
        }
        resumeRangeHeader = options.headers[HttpHeaders.rangeHeader]
            ?.toString();
        return ResponseBody.fromBytes(
          Uint8List.sublistView(payload, 4, 8),
          206,
          headers: {
            HttpHeaders.contentRangeHeader: ['bytes 4-7/8'],
            Headers.contentLengthHeader: ['4'],
          },
        );
      });

      final managerB = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: dioB,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        partFileWriterFactory: (file, mode) async {
          final real = await RandomAccessPartFileWriter.open(file, mode);
          return _BarrierOnChunkWriter(
            real,
            onChunk: (chunkIndex) async {
              if (bRequestCount == 1 &&
                  chunkIndex == 1 &&
                  !bWroteFirstHalf.isCompleted) {
                bWroteFirstHalf.complete();
              }
            },
          );
        },
      );
      addTearDown(managerB.dispose);

      // 1. A starts import and waits at picker.
      final aImport = managerA.importLocalFile();
      await aPickerEntered.future;

      // 2. B downloads 4 bytes into the same directory and pauses.
      final bFirstDl = managerB.startDownload();
      await bWroteFirstHalf.future;
      final bPause = managerB.pause();
      if (!releaseBFirstStream.isCompleted) releaseBFirstStream.complete();
      await Future.wait([bFirstDl, bPause]);

      final partFile = File(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}${Platform.pathSeparator}${spec.fileName}.part',
      );
      expect(managerB.state.stage, TallyModelStage.paused);
      expect(managerB.state.downloadedBytes, 4);
      expect(await partFile.length(), 4);

      // 3. A returns file, commits rename, enters backup exclusion wait, then
      //    gets cancelled and rolls back its official file.
      releaseAPicker.complete();
      await aBackupEntered.future;
      final aCancel = managerA.cancelAndDiscard();
      releaseABackup.complete();
      await Future.wait([aImport, aCancel]);

      expect(managerA.state.stage, TallyModelStage.notDownloaded);
      expect(await partFile.exists(), isTrue);
      expect(await partFile.length(), 4);

      // 4. B resumes from offset 4 and completes ready cleanly!
      await managerB.resumeDownload();
      expect(resumeRangeHeader, 'bytes=4-');
      expect(managerB.state.stage, TallyModelStage.ready);
      expect(
        await File(managerB.state.installedFilePath!).readAsBytes(),
        payload,
      );
    });

    test('r4 M5b: symlink followed by .. (link/../models/tally-1 vs sub/models/tally-1) shares one physical directory lock', () async {
      final subDir = Directory('${tempRoot.path}${Platform.pathSeparator}sub');
      final realDir = Directory('${subDir.path}${Platform.pathSeparator}real');
      await realDir.create(recursive: true);

      final link = Link('${tempRoot.path}${Platform.pathSeparator}link');
      await link.create(realDir.path);

      final payload = _makeSyntheticGguf(8);
      final dioA = Dio()
        ..httpClientAdapter = _StreamingFakeAdapter(
          (options, _) async => ResponseBody.fromBytes(payload, 200),
        );
      final dioB = Dio()
        ..httpClientAdapter = _StreamingFakeAdapter(
          (options, _) async => ResponseBody.fromBytes(payload, 200),
        );
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m5b-symlink.gguf',
      );

      final aEnteredVerify = Completer<void>();
      final releaseA = Completer<void>();
      var bEnteredVerify = false;

      // Path via symlink + `..`: `<tempRoot>/link/..` -> resolves to `<tempRoot>/sub`!
      final symlinkParentRoot = Directory(
        '${link.path}${Platform.pathSeparator}..',
      );

      final managerA = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: dioA,
        supportDirectoryProvider: () async => symlinkParentRoot,
        backupExcluder: _RecordingBackupExcluder(),
        verifier: (req) async {
          if (!aEnteredVerify.isCompleted) aEnteredVerify.complete();
          await releaseA.future;
          return verifyGgufFileInIsolate(req);
        },
      );

      final managerB = TallyModelManager(
        prefs: prefs,
        spec: spec,
        dio: dioB,
        supportDirectoryProvider: () async => subDir,
        backupExcluder: _RecordingBackupExcluder(),
        verifier: (req) async {
          bEnteredVerify = true;
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(managerB.dispose);

      final aDownload = managerA.startDownload();
      await aEnteredVerify.future;
      managerA.dispose();

      final bDownload = managerB.startDownload();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      // Must share the EXACT SAME physical lock key so B waits for A.
      expect(bEnteredVerify, isFalse);

      releaseA.complete();
      await Future.wait([aDownload, bDownload]);

      expect(bEnteredVerify, isTrue);
      expect(managerB.state.stage, TallyModelStage.ready);
      expect(
        await File(managerB.state.installedFilePath!).readAsBytes(),
        payload,
      );
    });

    test('r4 M6b: cancelling import after sibling B deletes official file does not restore stale ready and allows plain initialize()', () async {
      final payload = _makeSyntheticGguf(64 * 1024);
      final spec = _specForPayload(
        payload,
        hfUrl: 'https://example.com/m6b-stale-ready.gguf',
      );
      final modelDir = Directory(
        '${tempRoot.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final official = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      );
      await official.writeAsBytes(payload);

      final sourceFile = File(
        '${tempRoot.path}${Platform.pathSeparator}m6b_import.gguf',
      );
      await sourceFile.writeAsBytes(payload);

      final aPickerEntered = Completer<void>();
      final releaseAPicker = Completer<void>();
      var blockAVerify = false;
      final aVerifyEntered = Completer<void>();
      final releaseAVerify = Completer<void>();
      var aVerifyCount = 0;

      final managerA = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
        filePicker: _FakeFilePicker((_) async {
          if (!aPickerEntered.isCompleted) aPickerEntered.complete();
          await releaseAPicker.future;
          return TallyPickedFile(
            path: sourceFile.path,
            displayName: 'm6b_import.gguf',
            isTemporaryCopy: false,
          );
        }),
        verifier: (req) async {
          aVerifyCount++;
          if (blockAVerify) {
            if (!aVerifyEntered.isCompleted) aVerifyEntered.complete();
            await releaseAVerify.future;
          }
          return verifyGgufFileInIsolate(req);
        },
      );
      addTearDown(managerA.dispose);

      final managerB = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempRoot,
        backupExcluder: _RecordingBackupExcluder(),
      );
      addTearDown(managerB.dispose);

      // 1. A initializes and enters ready.
      await managerA.initialize();
      expect(managerA.state.stage, TallyModelStage.ready);
      expect(aVerifyCount, 1);

      // 2. A starts import and blocks at picker.
      blockAVerify = true;
      final aImport = managerA.importLocalFile();
      await aPickerEntered.future;

      // 3. Sibling B deletes the official file while A is in the picker.
      expect(await managerB.deleteModel(), isTrue);
      expect(await official.exists(), isFalse);

      // 4. A finishes picker, enters staging verify barrier, then cancels.
      releaseAPicker.complete();
      await aVerifyEntered.future;
      final aCancel = managerA.cancelAndDiscard();
      releaseAVerify.complete();
      await Future.wait([aImport, aCancel]);

      // A must NOT restore stale ready!
      expect(managerA.state.stage, TallyModelStage.notDownloaded);
      expect(managerA.state.installedFilePath, isNull);

      // 5. Plain initialize() (without force: true) must NOT be skipped — prove
      //    it runs by restoring a valid file on disk and observing re-verification.
      blockAVerify = false;
      await official.writeAsBytes(payload);
      await managerA.initialize();
      expect(aVerifyCount, 3);
      expect(managerA.state.stage, TallyModelStage.ready);
    });
  });
}

class _BarrierOnCloseWriter implements TallyPartFileWriter {
  _BarrierOnCloseWriter(this._inner, {required this.onClose});

  final TallyPartFileWriter _inner;
  final Future<void> Function() onClose;
  var _closeNotified = false;

  @override
  Future<void> writeChunk(Uint8List chunk) => _inner.writeChunk(chunk);

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<void> close() async {
    if (!_closeNotified) {
      _closeNotified = true;
      await onClose();
    }
    await _inner.close();
  }
}

class _BarrierOnChunkWriter implements TallyPartFileWriter {
  _BarrierOnChunkWriter(this._inner, {required this.onChunk});

  final TallyPartFileWriter _inner;
  final Future<void> Function(int chunkIndex) onChunk;
  var _chunks = 0;

  @override
  Future<void> writeChunk(Uint8List chunk) async {
    await _inner.writeChunk(chunk);
    _chunks++;
    await onChunk(_chunks);
  }

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<void> close() => _inner.close();
}

class _TrackingRandomAccessFile implements RandomAccessFile {
  _TrackingRandomAccessFile(this._inner, {required this.onClose});

  final RandomAccessFile _inner;
  final void Function() onClose;

  @override
  Future<Uint8List> read(int count) => _inner.read(count);

  @override
  Future<void> close() async {
    onClose();
    await _inner.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MutatingSourceOnFirstChunkWriter implements TallyPartFileWriter {
  _MutatingSourceOnFirstChunkWriter(this._inner, {required this.onFirstChunk});

  final TallyPartFileWriter _inner;
  final Future<void> Function() onFirstChunk;
  var _called = false;

  @override
  Future<void> writeChunk(Uint8List chunk) async {
    await _inner.writeChunk(chunk);
    if (!_called) {
      _called = true;
      await onFirstChunk();
    }
  }

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<void> close() => _inner.close();
}
