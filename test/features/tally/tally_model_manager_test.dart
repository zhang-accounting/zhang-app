import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tally_llm/tally_llm.dart';
import 'package:zhang_app/features/tally/tally_model_manager.dart';
import 'package:zhang_app/features/tally/tally_model_registry.dart';
import 'package:zhang_app/features/tally/tally_native_backend.dart';

class _RecordingBackupExcluder implements TallyBackupExcluder {
  final List<String> excludedPaths = <String>[];

  @override
  Future<void> excludeFromBackup(String path) async {
    excludedPaths.add(path);
  }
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
  });
}
