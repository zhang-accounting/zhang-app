import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tally_llm/tally_llm.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MethodChannelTallyReceiptOcrBridge', () {
    const channel = MethodChannel('com.zhangaccounting.tally_llm/ocr_test');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('parses camera ok, gallery no_text, cancelled, and cancelActiveScan', () async {
      final methods = <String>[];
      int? observedMaxDim;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
            methods.add(call.method);
            final args = call.arguments as Map<Object?, Object?>?;
            if (args != null && args.containsKey('maxImageDimension')) {
              observedMaxDim = args['maxImageDimension'] as int?;
            }
            return switch (call.method) {
              'scanFromCamera' => <String, Object?>{
                'status': 'ok',
                'text': 'Corner Cafe\nLatte 32.00',
                'lineCount': 2,
                'elapsedMs': 142,
                'engine': 'apple_vision',
              },
              'scanFromGallery' => <String, Object?>{
                'status': 'no_text',
                'text': '',
                'lineCount': 0,
                'elapsedMs': 88,
                'engine': 'mlkit',
              },
              'cancelActiveScan' => null,
              _ => null,
            };
          });

      final bridge = MethodChannelTallyReceiptOcrBridge(
        channel: channel,
        supportedOverride: true,
      );

      final camera = await bridge.scanFromCamera(maxImageDimension: 4096);
      expect(observedMaxDim, 1600);
      expect(camera.isSuccess, isTrue);
      expect(camera.text, 'Corner Cafe\nLatte 32.00');
      expect(camera.lineCount, 2);
      expect(camera.elapsedMs, 142);
      expect(camera.engine, 'apple_vision');

      final gallery = await bridge.scanFromGallery();
      expect(gallery.isNoText, isTrue);
      expect(gallery.text, isEmpty);
      expect(gallery.engine, 'mlkit');

      await bridge.cancelActiveScan();
      expect(methods, ['scanFromCamera', 'scanFromGallery', 'cancelActiveScan']);
    });

    test('maps structured PlatformException error codes cleanly', () async {
      final cases = <String, TallyOcrErrorCode>{
        'CAMERA_UNAVAILABLE': TallyOcrErrorCode.cameraUnavailable,
        'PERMISSION_DENIED': TallyOcrErrorCode.permissionDenied,
        'SCAN_ALREADY_ACTIVE': TallyOcrErrorCode.alreadyActive,
        'NO_VIEW_CONTROLLER': TallyOcrErrorCode.noHostView,
        'NO_ACTIVITY': TallyOcrErrorCode.noHostView,
        'IMAGE_LOAD_FAILED': TallyOcrErrorCode.imageLoadFailed,
        'OCR_FAILED': TallyOcrErrorCode.ocrFailed,
      };

      final bridge = MethodChannelTallyReceiptOcrBridge(
        channel: channel,
        supportedOverride: true,
      );

      for (final entry in cases.entries) {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (_) async {
              throw PlatformException(
                code: entry.key,
                message: 'Simulated ${entry.key}',
              );
            });

        await expectLater(
          () => bridge.scanFromCamera(),
          throwsA(
            isA<TallyOcrException>()
                .having((e) => e.code, 'code', entry.value)
                .having((e) => e.rawCode, 'rawCode', entry.key),
          ),
        );
      }
    });

    test('rejects calls on unsupported platforms without hitting channel', () async {
      var invoked = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (_) async {
            invoked = true;
            return null;
          });

      final bridge = MethodChannelTallyReceiptOcrBridge(
        channel: channel,
        supportedOverride: false,
      );
      expect(bridge.isSupported, isFalse);

      await expectLater(
        () => bridge.scanFromCamera(),
        throwsA(
          isA<TallyOcrException>().having(
            (e) => e.code,
            'code',
            TallyOcrErrorCode.unsupportedPlatform,
          ),
        ),
      );
      await bridge.cancelActiveScan();
      expect(invoked, isFalse);
    });
  });

  group('FakeTallyReceiptOcrBridge', () {
    test('supports pending gate cancellation and call tracking', () async {
      final gate = Completer<TallyOcrResult>();
      final fake = FakeTallyReceiptOcrBridge()..pendingGate = gate;

      final future = fake.scanFromGallery(maxImageDimension: 1600);
      await fake.cancelActiveScan();
      final res = await future;

      expect(res.isCancelled, isTrue);
      expect(fake.galleryCalls, 1);
      expect(fake.cancelCalls, 1);
      expect(fake.callLog, ['gallery:1600', 'cancel']);
    });
  });
}
