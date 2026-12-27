import 'dart:async';
import 'dart:convert';

import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tally_llm/tally_llm.dart';
import 'package:zhang_app/core/theme/app_theme.dart';
import 'package:zhang_app/data/api/zhang_api_client.dart';
import 'package:zhang_app/data/models/account.dart';
import 'package:zhang_app/data/models/amount.dart';
import 'package:zhang_app/data/models/commodity.dart';
import 'package:zhang_app/data/models/for_new_transaction.dart';
import 'package:zhang_app/data/models/options.dart';
import 'package:zhang_app/data/profiles/profile_providers.dart';
import 'package:zhang_app/data/profiles/profile_repository.dart';
import 'package:zhang_app/data/profiles/secret_store.dart';
import 'package:zhang_app/data/profiles/server_profile.dart';
import 'package:zhang_app/data/repositories/journal_repository.dart';
import 'package:zhang_app/data/repositories/ledger_data_providers.dart';
import 'package:zhang_app/features/account_picker/account_picker_data.dart';
import 'package:zhang_app/features/tally/tally_backend.dart';
import 'package:zhang_app/features/tally/tally_model_manager.dart';
import 'package:zhang_app/features/tally/tally_model_registry.dart';
import 'package:zhang_app/features/tally/tally_models.dart';
import 'package:zhang_app/features/tally/tally_receipt_ocr.dart';
import 'package:zhang_app/features/tally/tally_runtime_providers.dart';
import 'package:zhang_app/features/tally/tally_validator.dart';
import 'package:zhang_app/features/transaction_new/advanced_entry_screen.dart';
import 'package:zhang_app/features/transaction_new/new_transaction_screen.dart';
import 'package:zhang_app/features/transaction_new/transaction_history.dart';
import 'package:zhang_app/l10n/l10n.dart';
import 'package:zhang_app/ledger_session.dart';

import '../../helpers/fake_adapter.dart';
import '../../helpers/fixtures.dart';

const _profileA = ServerProfile(
  id: 'ledger-a',
  name: 'Personal Ledger',
  baseUrl: 'https://ledger-a.example.com',
);

const _profileB = ServerProfile(
  id: 'ledger-b',
  name: 'Travel Ledger',
  baseUrl: 'https://ledger-b.example.com',
);

Account _acc(
  String name, {
  String? alias,
  bool open = true,
  String balance = '500',
}) => Account(
  name: name,
  alias: alias,
  status: open ? AccountStatus.open : AccountStatus.close,
  amount: CalculatedAmount(calculated: Amount(Decimal.parse(balance), 'CNY')),
);

final _syntheticAccounts = <Account>[
  _acc('Assets:WeChat', alias: 'WeChat Pay'),
  _acc('Assets:Bank:Checking', alias: 'Checking'),
  _acc('Liabilities:Card:Visa', alias: 'Visa Card', balance: '-120'),
  _acc('Expenses:Food:Coffee', alias: 'Coffee'),
  _acc('Expenses:Food:Dining', alias: 'Dining'),
  _acc('Expenses:Tax:Sales', alias: 'Sales Tax'),
  _acc('Expenses:Transport:Transit', alias: 'Transit'),
  _acc('Income:Salary', alias: 'Salary'),
];

class _StubHistory extends TransactionHistory {
  @override
  Future<List<HistoryEntry>> build() async => const [];
}

class _TestTallyModelManager extends TallyModelManager {
  _TestTallyModelManager({
    required super.prefs,
    required TallyModelState initialState,
  }) : super(autoInitialize: false) {
    value = initialState;
  }

  @override
  Future<void> initialize({bool force = false}) async {}
}

class _ControllableOcrBackend extends FakeTallyBackend {
  _ControllableOcrBackend({this.ignoreCancel = false});

  final bool ignoreCancel;
  String? nextOutput;
  Object? nextInferError;
  Completer<String>? inferGate;
  final List<Completer<void>> warmUpGates = <Completer<void>>[];
  int cancelCalls = 0;
  final List<String> events = <String>[];

  @override
  Future<TallyWarmUpResult> warmUp(
    String systemPrefix, {
    String? prefixHash,
  }) async {
    events.add('warmUp');
    if (warmUpGates.isNotEmpty) {
      final gate = warmUpGates.removeAt(0);
      await gate.future;
    }
    return super.warmUp(systemPrefix, prefixHash: prefixHash);
  }

  @override
  Future<TallyInferenceResponse> infer(
    TallyInferenceRequest request, {
    void Function(String token)? onToken,
  }) async {
    events.add('infer:${request.channel.wire}');
    final err = nextInferError;
    if (err != null) {
      recordedRequests.add(request);
      throw err;
    }
    final gate = inferGate;
    if (gate != null) {
      recordedRequests.add(request);
      onToken?.call('{"date":');
      final out = await gate.future;
      if (!ignoreCancel && cancelCalls > 0) {
        return const TallyInferenceResponse(rawOutput: '', cancelled: true);
      }
      return TallyInferenceResponse(rawOutput: out, cancelled: false);
    }
    if (nextOutput != null) {
      recordedRequests.add(request);
      return TallyInferenceResponse(rawOutput: nextOutput!, cancelled: false);
    }
    return super.infer(request, onToken: onToken);
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    events.add('cancel');
    if (ignoreCancel) return;
    await super.cancel();
    if (inferGate != null && !inferGate!.isCompleted) {
      inferGate!.complete('');
    }
  }
}

TallyModelState _readyModelState({bool enabled = true}) => TallyModelState(
  spec: TallyModelRegistry.defaultModel,
  stage: TallyModelStage.ready,
  preferences: TallyModelPreferences(enabled: enabled),
  installedFilePath: '/tmp/tally-1-0.6b-v1.0.0-Q4_K_M.gguf',
  downloadedBytes: TallyModelRegistry.defaultModel.expectedBytes,
);

TallyModelState _notDownloadedModelState() => TallyModelState(
  spec: TallyModelRegistry.defaultModel,
  stage: TallyModelStage.notDownloaded,
  preferences: const TallyModelPreferences(),
);

String _simpleReceiptIrJson({
  String payee = 'Corner Cafe',
  String narration = 'Iced Latte',
  String amount = '32.00',
  String category = 'Expenses:Food:Coffee',
  String funding = 'Assets:WeChat',
}) => jsonEncode({
  'date': '2026-12-26',
  'time': '09:15',
  'flag': '*',
  'payee': payee,
  'narration': narration,
  'postings': [
    {'account': category, 'amount': amount, 'currency': 'CNY'},
    {'account': funding, 'amount': '-$amount', 'currency': 'CNY'},
  ],
  'tags': ['receipt'],
  'links': <String>[],
  'meta': <String, String>{},
  'confidence': 'high',
  'suggested_account': null,
  'note': null,
});

String _multiLegTaxSplitIrJson() => jsonEncode({
  'date': '2026-12-26',
  'time': '12:40',
  'flag': '*',
  'payee': 'Bistro Nine',
  'narration': 'Lunch + sales tax',
  'postings': [
    {'account': 'Expenses:Food:Dining', 'amount': '80.00', 'currency': 'CNY'},
    {'account': 'Expenses:Tax:Sales', 'amount': '6.40', 'currency': 'CNY'},
    {'account': 'Liabilities:Card:Visa', 'amount': '-86.40', 'currency': 'CNY'},
  ],
  'tags': <String>[],
  'links': <String>[],
  'meta': <String, String>{},
  'confidence': 'high',
  'suggested_account': null,
  'note': null,
});

Future<FakeAdapter> _pumpScreen(
  WidgetTester tester, {
  required TallyModelState modelState,
  required _ControllableOcrBackend backend,
  required FakeTallyReceiptOcrBridge ocrBridge,
  Future<List<Account>> Function()? accountsLoader,
  bool includeUsdCommodity = false,
  Locale locale = const Locale('en'),
  ThemeData? theme,
}) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);

  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final manager = _TestTallyModelManager(
    prefs: prefs,
    initialState: modelState,
  );
  addTearDown(manager.dispose);

  final adapter = FakeAdapter((options) {
    if (options.uri.path.endsWith('/api/transactions/preview')) {
      return jsonResponse({'data': fixtureData('transaction_preview.json')});
    }
    if (options.uri.path.endsWith('/api/transactions') &&
        options.method == 'POST') {
      return jsonResponse({
        'data': {'id': 'tx-100', 'version': 'v1'},
      });
    }
    return jsonResponse({'data': {}});
  });

  final dio = ZhangApiClient.createDio(_profileA)..httpClientAdapter = adapter;
  final client = ZhangApiClient(_profileA, dio: dio);
  final repo = JournalRepository(client);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        secretStoreProvider.overrideWithValue(InMemorySecretStore()),
        activeProfileProvider.overrideWithValue(_profileA),
        initialProfilesStateProvider.overrideWithValue(
          const ProfilesState(profiles: [_profileA], activeId: 'ledger-a'),
        ),
        journalRepositoryProvider.overrideWithValue(repo),
        ledgerClockProvider.overrideWithValue(
          () => DateTime(2026, 12, 26, 10, 0),
        ),
        pickerAccountsProvider.overrideWith(
          (ref) => accountsLoader != null
              ? accountsLoader()
              : Future.value(_syntheticAccounts),
        ),
        ledgerOptionsProvider.overrideWith(
          (ref) async => const LedgerOptions({'operating_currency': 'CNY'}),
        ),
        commoditiesProvider.overrideWith(
          (ref) async => {
            'CNY': Commodity(
              name: 'CNY',
              precision: 2,
              prefix: '¥',
              totalAmount: Decimal.zero,
            ),
            if (includeUsdCommodity)
              'USD': Commodity(
                name: 'USD',
                precision: 2,
                prefix: r'$',
                totalAmount: Decimal.zero,
              ),
          },
        ),
        transactionHistoryProvider.overrideWith(_StubHistory.new),
        forNewTransactionProvider.overrideWith(
          (ref) async => const ForNewTransaction(payees: [], accountNames: []),
        ),
        tallyModelManagerInstanceProvider.overrideWithValue(manager),
        tallyInferenceBackendProvider.overrideWithValue(backend),
        tallyReceiptOcrBridgeProvider.overrideWithValue(ocrBridge),
      ],
      child: MaterialApp(
        locale: locale,
        theme: theme ?? zhangLightTheme,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const NewTransactionScreen(),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return adapter;
}

void main() {
  group('normalizeReceiptOcrText', () {
    test('normalizes trilingual receipts while preserving line structure', () {
      const zhReceipt =
          '  \uFEFF瑞幸咖啡\u3000深圳南山店  \r\n'
          '\r\n'
          '  生椰拿铁\t\t¥16.50 \u200B \r\n'
          '  厚乳拿铁    ¥16.00\r'
          '\n\n'
          '  实付\u3000¥32.50  \n';
      expect(
        normalizeReceiptOcrText(zhReceipt),
        '瑞幸咖啡 深圳南山店\n'
        '生椰拿铁 ¥16.50\n'
        '厚乳拿铁 ¥16.00\n'
        '实付 ¥32.50',
      );

      const jaTransitReceipt =
          'JR東日本\u3000新宿駅\r\n'
          '\n'
          'Suica乗車   ¥210\r\n'
          '残高   ¥1,240\r\n';
      expect(
        normalizeReceiptOcrText(jaTransitReceipt),
        'JR東日本 新宿駅\n'
        'Suica乗車 ¥210\n'
        '残高 ¥1,240',
      );

      const enReceipt =
          '  BLUE BOTTLE COFFEE  \n\n'
          'Cappuccino     \$6.50\n'
          'Tax            \$0.59\n'
          'TOTAL          \$7.09\n';
      expect(
        normalizeReceiptOcrText(enReceipt),
        'BLUE BOTTLE COFFEE\n'
        'Cappuccino \$6.50\n'
        'Tax \$0.59\n'
        'TOTAL \$7.09',
      );
    });

    test('returns empty string for empty, whitespace, or control-only text', () {
      expect(normalizeReceiptOcrText(''), '');
      expect(normalizeReceiptOcrText('  \r\n\t\u3000\u200B\uFEFF  '), '');
      expect(normalizeReceiptOcrText('hello', maxChars: 0), '');
    });

    test('truncates long receipts safely while keeping header and total footer', () {
      final lines = <String>[
        'FRESH MART SUPERMARKET',
        '2026-12-26 18:22',
        for (var i = 1; i <= 120; i++)
          'Organic Item #${i.toString().padLeft(3, '0')} x1  ¥12.50',
        'Subtotal  ¥1500.00',
        'Discount  -¥50.00',
        'TOTAL PAID  ¥1450.00',
      ];
      final normalized = normalizeReceiptOcrText(
        lines.join('\n'),
        maxChars: 300,
      );
      expect(normalized.length, lessThanOrEqualTo(300));
      expect(normalized, startsWith('FRESH MART SUPERMARKET'));
      expect(normalized, contains('\n...\n'));
      expect(normalized, endsWith('TOTAL PAID ¥1450.00'));
    });

    test('never splits UTF-16 surrogate pairs during single-line truncation', () {
      final raw = List.filled(20, '☕️🍜').join();
      final truncated = normalizeReceiptOcrText(raw, maxChars: 11);
      expect(truncated.length, lessThanOrEqualTo(11));
      // Valid UTF-16 round-trips through UTF-8 without throwing or U+FFFD.
      expect(utf8.decode(utf8.encode(truncated)), truncated);
    });

    test('preserves multi-line structure for Gate 2 identifier masking', () {
      const rawReceipt =
          'Corner Cafe\r\n'
          '订单号: 20261226998877\r\n'
          '信用卡尾号 4821\r\n'
          '拿铁咖啡   32.00\r\n'
          '实付   32.00\r\n';
      final normalized = normalizeReceiptOcrText(rawReceipt);
      final report = parseAndValidateTallyOutput(
        _simpleReceiptIrJson(amount: '32.00'),
        openAccounts: [for (final a in _syntheticAccounts) a.name],
        sourceText: normalized,
      );
      expect(report.valid, isTrue);
      expect(report.gateResults['numeric_anchor'], isTrue);
    });
  });

  group('NewTransactionScreen offline receipt OCR UI', () {
    testWidgets('hides receipt scan icon when model is not downloaded', (
      tester,
    ) async {
      final backend = _ControllableOcrBackend();
      final ocrBridge = FakeTallyReceiptOcrBridge();
      await _pumpScreen(
        tester,
        modelState: _notDownloadedModelState(),
        backend: backend,
        ocrBridge: ocrBridge,
      );

      expect(find.byKey(const Key('tally.smartFill.bar')), findsNothing);
      expect(
        find.byKey(const Key('tally.smartFill.scanReceipt')),
        findsNothing,
      );
    });

    testWidgets(
      'camera scan triggers parallel warmUp, runs receipt_ocr channel, prefills draft with 100% undo and 0 auto-save',
      (tester) async {
        final ocrGate = Completer<TallyOcrResult>();
        final ocrBridge = FakeTallyReceiptOcrBridge()..pendingGate = ocrGate;
        final backend = _ControllableOcrBackend()
          ..nextOutput = _simpleReceiptIrJson();

        final adapter = await _pumpScreen(
          tester,
          modelState: _readyModelState(),
          backend: backend,
          ocrBridge: ocrBridge,
        );

        // Clear initial mount warmUp so we explicitly verify scan-triggered parallel warmUp.
        backend.events.clear();

        // Tap scan button -> M3 bottom sheet appears.
        expect(
          find.byKey(const Key('tally.smartFill.scanReceipt')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.receiptSheet')), findsOneWidget);
        expect(
          find.byKey(const Key('tally.receiptSheet.camera')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('tally.receiptSheet.gallery')),
          findsOneWidget,
        );

        // Select Camera -> OCR starts AND parallel warmUp fires immediately while OCR is still pending.
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(ocrBridge.cameraCalls, 1);
        expect(backend.events, contains('warmUp'));
        expect(
          find.byKey(const Key('tally.smartFill.inferringRow')),
          findsOneWidget,
        );
        expect(find.text('Scanning receipt offline…'), findsOneWidget);

        // Complete OCR with multi-line receipt text.
        ocrGate.complete(
          const TallyOcrResult(
            status: TallyOcrStatus.ok,
            text: 'Corner Cafe\r\nIced Latte   32.00\r\nTotal  32.00',
            lineCount: 3,
            elapsedMs: 120,
            engine: 'apple_vision',
          ),
        );
        await tester.pumpAndSettle();

        // Verify receipt_ocr channel used, draft prefilled, 0 automatic POST/PUT calls.
        expect(backend.recordedRequests, hasLength(1));
        expect(
          backend.recordedRequests.single.channel,
          TallyChannel.receiptOcr,
        );
        expect(
          backend.recordedRequests.single.prompt.userSuffix,
          contains('channel: receipt_ocr'),
        );
        expect(adapter.requests, isEmpty);

        expect(
          find.byKey(const Key('tally.prefill.summaryBanner')),
          findsOneWidget,
        );
        await tester.ensureVisible(find.byKey(const Key('add.payee')));
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.payee')))
              .controller
              ?.text,
          'Corner Cafe',
        );
        await tester.scrollUntilVisible(
          find.byKey(const Key('add.narration')),
          120,
          scrollable: find.byType(Scrollable).first,
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.narration')))
              .controller
              ?.text,
          'Iced Latte',
        );

        // 100% Undo restores prior empty draft.
        await tester.scrollUntilVisible(
          find.byKey(const Key('tally.prefill.undo')),
          -120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.byKey(const Key('tally.prefill.undo')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('tally.prefill.summaryBanner')),
          findsNothing,
        );
        expect(
          tester
              .widget<TextField>(
                find.byKey(const Key('add.payee'), skipOffstage: false),
              )
              .controller
              ?.text,
          isEmpty,
        );
        await tester.scrollUntilVisible(
          find.byKey(const Key('add.narration')),
          120,
          scrollable: find.byType(Scrollable).first,
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.narration')))
              .controller
              ?.text,
          isEmpty,
        );
        expect(adapter.requests, isEmpty);
      },
    );

    testWidgets(
      'multi-leg tax-split receipt routes to AdvancedEntryScreen preserving CreateIntent key',
      (tester) async {
        final ocrBridge = FakeTallyReceiptOcrBridge(
          nextGalleryResult: const TallyOcrResult(
            status: TallyOcrStatus.ok,
            text:
                'Bistro Nine\nLunch  80.00\nSales Tax  6.40\nVisa Total  86.40',
            lineCount: 4,
            elapsedMs: 95,
            engine: 'mlkit',
          ),
        );
        final backend = _ControllableOcrBackend()
          ..nextOutput = _multiLegTaxSplitIrJson();

        final adapter = await _pumpScreen(
          tester,
          modelState: _readyModelState(),
          backend: backend,
          ocrBridge: ocrBridge,
        );

        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.gallery')));
        await tester.pumpAndSettle();

        expect(ocrBridge.galleryCalls, 1);
        expect(find.byType(AdvancedEntryScreen), findsOneWidget);
        expect(
          find.byKey(const Key('tally.advanced.prefillBanner')),
          findsOneWidget,
        );
        // Zero automatic submits before user taps Save.
        expect(adapter.requests, isEmpty);

        // Verify the routed AdvancedEntryScreen carries a valid CreateIntent key.
        final advWidget = tester.widget<AdvancedEntryScreen>(
          find.byType(AdvancedEntryScreen),
        );
        final routedKey = advWidget.args?.intent?.key;
        expect(routedKey, isNotNull);
        expect(routedKey, isNotEmpty);

        // Manually save from AdvancedEntryScreen -> Idempotency-Key matches routed intent.
        await tester.tap(find.byKey(const Key('adv.save')));
        await tester.pumpAndSettle();

        final posts = adapter.requests
            .where((r) => r.method == 'POST' && r.uri.path.endsWith('/api/transactions'))
            .toList();
        expect(posts, hasLength(1));
        expect(posts.single.headers['Idempotency-Key'], routedKey);
      },
    );

    testWidgets(
      'gracefully degrades on cancel, no_text, camera_unavailable (guides to gallery), and permission_denied',
      (tester) async {
        final ocrBridge = FakeTallyReceiptOcrBridge(
          nextCameraResult: const TallyOcrResult.cancelled(engine: 'fake'),
        );
        final backend = _ControllableOcrBackend()
          ..nextOutput = _simpleReceiptIrJson();

        await _pumpScreen(
          tester,
          modelState: _readyModelState(),
          backend: backend,
          ocrBridge: ocrBridge,
        );

        // 1. User cancels camera -> silent idle, no error banner.
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tally.error.banner')), findsNothing);
        expect(backend.recordedRequests, isEmpty);

        // 2. Blank/blurry photo -> gentle tertiaryContainer banner with Retry.
        ocrBridge.nextGalleryResult = const TallyOcrResult.noText(
          engine: 'fake',
        );
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.gallery')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tally.error.banner')), findsOneWidget);
        expect(find.byKey(const Key('tally.error.retry')), findsOneWidget);
        expect(backend.recordedRequests, isEmpty);

        // 3. Camera unavailable -> guides user to Choose photo, tapping launches gallery.
        ocrBridge.nextError = const TallyOcrException(
          code: TallyOcrErrorCode.cameraUnavailable,
          message: 'No camera hardware',
        );
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tally.error.banner')), findsOneWidget);
        expect(
          find.byKey(const Key('tally.error.choosePhoto')),
          findsOneWidget,
        );

        // Switch error off and verify Choose photo action triggers gallery scan.
        ocrBridge.nextError = null;
        ocrBridge.nextGalleryResult = const TallyOcrResult(
          status: TallyOcrStatus.ok,
          text: 'Corner Cafe\nLatte 32.00',
          lineCount: 2,
          engine: 'fake',
        );
        await tester.tap(find.byKey(const Key('tally.error.choosePhoto')));
        await tester.pumpAndSettle();
        expect(ocrBridge.galleryCalls, 2);
        expect(
          find.byKey(const Key('tally.prefill.summaryBanner')),
          findsOneWidget,
        );

        // 4. Camera permission denied -> gentle banner with Choose photo, manual entry still works.
        ocrBridge.nextError = const TallyOcrException(
          code: TallyOcrErrorCode.permissionDenied,
          message: 'Denied',
        );
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tally.error.banner')), findsOneWidget);
        expect(
          find.byKey(const Key('tally.error.choosePhoto')),
          findsOneWidget,
        );

        // Dismiss banner and verify manual typing still works normally.
        await tester.tap(find.byKey(const Key('tally.error.dismiss')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tally.error.banner')), findsNothing);
        await tester.enterText(
          find.byKey(const Key('add.payee')),
          'Manual Cafe',
        );
        await tester.pump();
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.payee')))
              .controller
              ?.text,
          'Manual Cafe',
        );
      },
    );

    testWidgets(
      'cancel button, manual edit, and Save & add another all cancel in-flight OCR and discard late results',
      (tester) async {
        // 1. Cancel via × button during OCR (even with ignoreCancel: true).
        final gate1 = Completer<TallyOcrResult>();
        final ocrBridge = FakeTallyReceiptOcrBridge(ignoreCancel: true)
          ..pendingGate = gate1;
        final backend = _ControllableOcrBackend()
          ..nextOutput = _simpleReceiptIrJson();

        await _pumpScreen(
          tester,
          modelState: _readyModelState(),
          backend: backend,
          ocrBridge: ocrBridge,
        );

        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pump();

        expect(find.byKey(const Key('tally.smartFill.cancel')), findsOneWidget);
        await tester.tap(find.byKey(const Key('tally.smartFill.cancel')));
        await tester.pump();

        expect(ocrBridge.cancelCalls, 1);
        expect(
          find.byKey(const Key('tally.smartFill.inferringRow')),
          findsNothing,
        );

        // Late OCR result resolves after cancel -> must be discarded!
        gate1.complete(
          const TallyOcrResult(
            status: TallyOcrStatus.ok,
            text: 'Late Cafe 99.00',
            lineCount: 1,
            engine: 'fake',
          ),
        );
        await tester.pumpAndSettle();
        expect(backend.recordedRequests, isEmpty);
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.payee')))
              .controller
              ?.text,
          isEmpty,
        );

        // 2. Manual edit while OCR is running cancels OCR & discards late result.
        final gate2 = Completer<TallyOcrResult>();
        ocrBridge.pendingGate = gate2;
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.gallery')));
        await tester.pump();

        await tester.enterText(
          find.byKey(const Key('add.payee')),
          'My Manual Edit',
        );
        await tester.pump();
        expect(ocrBridge.cancelCalls, 2);

        gate2.complete(
          const TallyOcrResult(
            status: TallyOcrStatus.ok,
            text: 'Stale Receipt 50.00',
            lineCount: 1,
            engine: 'fake',
          ),
        );
        await tester.pumpAndSettle();
        expect(backend.recordedRequests, isEmpty);
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.payee')))
              .controller
              ?.text,
          'My Manual Edit',
        );

        // 3. Save & add another while OCR is running cancels OCR & keeps next entry clean.
        // Pick category + subcategory + amount so Save & add another is enabled.
        await tester.ensureVisible(
          find.byKey(const Key('add.category.Expenses:Food')),
        );
        await tester.tap(find.byKey(const Key('add.category.Expenses:Food')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Coffee'));
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.2')));
        await tester.tap(find.byKey(const Key('add.key.5')));
        await tester.pump();

        final gate3 = Completer<TallyOcrResult>();
        ocrBridge.pendingGate = gate3;
        await tester.ensureVisible(
          find.byKey(const Key('tally.smartFill.scanReceipt')),
        );
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pump();

        await tester.tap(find.byKey(const Key('add.key.again')));
        await tester.pumpAndSettle();
        expect(ocrBridge.cancelCalls, 3);

        gate3.complete(
          const TallyOcrResult(
            status: TallyOcrStatus.ok,
            text: 'Ghost Receipt 88.00',
            lineCount: 1,
            engine: 'fake',
          ),
        );
        await tester.pumpAndSettle();
        expect(backend.recordedRequests, isEmpty);
        expect(
          tester
              .widget<TextField>(
                find.byKey(const Key('add.payee'), skipOffstage: false),
              )
              .controller
              ?.text,
          isEmpty,
        );

        // 4. Save while OCR is running cancels OCR & pops cleanly without late pollution.
        ScaffoldMessenger.of(
          tester.element(find.byType(NewTransactionScreen)),
        ).hideCurrentSnackBar();
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const Key('add.category.Expenses:Food')),
        );
        await tester.tap(find.byKey(const Key('add.category.Expenses:Food')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Coffee'));
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.1')));
        await tester.tap(find.byKey(const Key('add.key.5')));
        await tester.pump();

        final gate4 = Completer<TallyOcrResult>();
        ocrBridge.pendingGate = gate4;
        await tester.ensureVisible(
          find.byKey(const Key('tally.smartFill.scanReceipt')),
        );
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pump();

        await tester.tap(find.byKey(const Key('add.key.save')));
        await tester.pumpAndSettle();
        expect(ocrBridge.cancelCalls, greaterThanOrEqualTo(4));
        expect(find.byType(NewTransactionScreen), findsNothing);

        gate4.complete(
          const TallyOcrResult(
            status: TallyOcrStatus.ok,
            text: 'Post-Save Ghost 66.00',
            lineCount: 1,
            engine: 'fake',
          ),
        );
        await tester.pumpAndSettle();
        expect(backend.recordedRequests, isEmpty);
      },
    );

    testWidgets(
      'switching ledger profile mid-OCR discards late OCR result with 0 requests and 0 pollution in ledger B',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final modelManager = _TestTallyModelManager(
          prefs: prefs,
          initialState: _readyModelState(),
        );
        addTearDown(modelManager.dispose);

        final ocrGate = Completer<TallyOcrResult>();
        final ocrBridge = FakeTallyReceiptOcrBridge(ignoreCancel: true)
          ..pendingGate = ocrGate;
        final backend = _ControllableOcrBackend(ignoreCancel: true)
          ..nextOutput = _simpleReceiptIrJson();

        final adapter = FakeAdapter((options) {
          if (options.uri.path.endsWith('/api/transactions/preview')) {
            return jsonResponse({
              'data': fixtureData('transaction_preview.json'),
            });
          }
          return jsonResponse({'data': {}});
        });
        final dio = ZhangApiClient.createDio(_profileA)
          ..httpClientAdapter = adapter;
        final repo = JournalRepository(ZhangApiClient(_profileA, dio: dio));

        final probeKey = GlobalKey();
        await tester.pumpWidget(
          LedgerSessionHost(
            initialProfiles: const ProfilesState(
              profiles: [_profileA, _profileB],
              activeId: 'ledger-a',
            ),
            overrides: [
              sharedPreferencesProvider.overrideWithValue(prefs),
              secretStoreProvider.overrideWithValue(InMemorySecretStore()),
              journalRepositoryProvider.overrideWithValue(repo),
              ledgerClockProvider.overrideWithValue(
                () => DateTime(2026, 12, 26, 10, 0),
              ),
              pickerAccountsProvider.overrideWith(
                (ref) => Future.value(_syntheticAccounts),
              ),
              ledgerOptionsProvider.overrideWith(
                (ref) async => const LedgerOptions({'operating_currency': 'CNY'}),
              ),
              commoditiesProvider.overrideWith(
                (ref) async => {
                  'CNY': Commodity(
                    name: 'CNY',
                    precision: 2,
                    prefix: '¥',
                    totalAmount: Decimal.zero,
                  ),
                },
              ),
              transactionHistoryProvider.overrideWith(_StubHistory.new),
              forNewTransactionProvider.overrideWith(
                (ref) async =>
                    const ForNewTransaction(payees: [], accountNames: []),
              ),
              tallyModelManagerInstanceProvider.overrideWithValue(modelManager),
              tallyBackendFactoryProvider.overrideWithValue(
                (_, _) => backend,
              ),
              tallyReceiptOcrBridgeProvider.overrideWithValue(ocrBridge),
            ],
            child: MaterialApp(
              theme: zhangLightTheme,
              localizationsDelegates: const [
                AppLocalizations.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              supportedLocales: AppLocalizations.supportedLocales,
              home: Builder(
                key: probeKey,
                builder: (context) => Scaffold(
                  body: Center(
                    child: FilledButton(
                      key: const Key('test.openNew'),
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const NewTransactionScreen(),
                        ),
                      ),
                      child: const Text('open'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Open NewTransactionScreen on Ledger A.
        await tester.tap(find.byKey(const Key('test.openNew')));
        await tester.pumpAndSettle();
        expect(find.byType(NewTransactionScreen), findsOneWidget);

        // Start receipt camera scan on Ledger A (stays pending on ocrGate).
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pump();
        expect(ocrBridge.cameraCalls, 1);

        // Switch active profile to Ledger B while Ledger A's OCR is still in flight.
        final containerA = ProviderScope.containerOf(probeKey.currentContext!);
        await containerA.read(profilesProvider.notifier).activate(_profileB.id);
        await tester.pumpAndSettle();

        expect(ocrBridge.cancelCalls, greaterThanOrEqualTo(1));
        expect(backend.clearKvCacheCount, greaterThanOrEqualTo(1));

        // Late OCR result from Ledger A arrives AFTER switch to Ledger B.
        ocrGate.complete(
          const TallyOcrResult(
            status: TallyOcrStatus.ok,
            text: 'Ledger A Secret Receipt 77.00',
            lineCount: 1,
            engine: 'apple_vision',
          ),
        );
        await tester.pumpAndSettle();

        // Zero inference calls triggered for Ledger B, zero form pollution.
        expect(backend.recordedRequests, isEmpty);

        // Open NewTransactionScreen on Ledger B and verify completely clean form.
        await tester.tap(find.byKey(const Key('test.openNew')));
        await tester.pumpAndSettle();
        expect(find.byType(NewTransactionScreen), findsOneWidget);
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.payee')))
              .controller
              ?.text,
          isEmpty,
        );
        expect(
          find.byKey(const Key('tally.prefill.summaryBanner')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'M5: clears scanning indicator on modal-covered early exit and accounts-closed early exit so user can re-scan immediately',
      (tester) async {
        // Path 1: DatePicker dialog covers NewTransactionScreen while OCR completes.
        final ocrGate1 = Completer<TallyOcrResult>();
        final ocrBridge = FakeTallyReceiptOcrBridge()..pendingGate = ocrGate1;
        final backend = _ControllableOcrBackend()
          ..nextOutput = _simpleReceiptIrJson();

        var accountsToReturn = List<Account>.of(_syntheticAccounts);
        await _pumpScreen(
          tester,
          modelState: _readyModelState(),
          backend: backend,
          ocrBridge: ocrBridge,
          accountsLoader: () async => accountsToReturn,
        );

        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pump();
        expect(find.text('Scanning receipt offline…'), findsOneWidget);

        // Open DatePicker modal over NewTransactionScreen (route no longer current).
        // Use bounded pump because LinearProgressIndicator is still animating underneath.
        await tester.tap(find.byKey(const Key('add.date')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // OCR completes while DatePicker covers the route -> early exit.
        ocrGate1.complete(
          const TallyOcrResult(
            status: TallyOcrStatus.ok,
            text: 'Covered Cafe 32.00',
            lineCount: 1,
            engine: 'fake',
          ),
        );
        await tester.pump();

        // Dismiss DatePicker without modifying form.
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();

        // Scanning indicator MUST be cleared and scan button immediately usable!
        expect(
          find.byKey(const Key('tally.smartFill.inferringRow')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('tally.smartFill.scanReceipt')),
          findsOneWidget,
        );
        expect(backend.recordedRequests, isEmpty);

        // Path 2: Accounts refresh to all-closed while OCR is pending -> early exit in inference guard.
        final ocrGate2 = Completer<TallyOcrResult>();
        ocrBridge.pendingGate = ocrGate2;
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.gallery')));
        await tester.pump();
        expect(find.text('Scanning receipt offline…'), findsOneWidget);

        // Refresh pickerAccountsProvider to all-closed accounts before OCR completes.
        accountsToReturn = [
          for (final a in _syntheticAccounts) _acc(a.name, open: false),
        ];
        final container = ProviderScope.containerOf(
          tester.element(find.byType(NewTransactionScreen)),
        );
        container.invalidate(pickerAccountsProvider);
        await container.read(pickerAccountsProvider.future);
        await tester.pump();

        ocrGate2.complete(
          const TallyOcrResult(
            status: TallyOcrStatus.ok,
            text: 'Closed Accounts Cafe 32.00',
            lineCount: 1,
            engine: 'fake',
          ),
        );
        await tester.pumpAndSettle();

        // Scanning progress MUST be cleared even though inference guard exited early.
        expect(
          find.byKey(const Key('tally.smartFill.inferringRow')),
          findsNothing,
        );
        expect(backend.recordedRequests, isEmpty);

        // Reload open accounts and verify immediate re-scan succeeds.
        accountsToReturn = List<Account>.of(_syntheticAccounts);
        container.invalidate(pickerAccountsProvider);
        await tester.pumpAndSettle();

        ocrBridge.pendingGate = null;
        ocrBridge.nextCameraResult = const TallyOcrResult(
          status: TallyOcrStatus.ok,
          text: 'Corner Cafe\nIced Latte 32.00',
          lineCount: 2,
          engine: 'fake',
        );
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('tally.prefill.summaryBanner')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'M6: deduplicates identical in-flight warmUp and cancels remaining warmUp on × after first completes',
      (tester) async {
        final warmUpGate1 = Completer<void>();
        final warmUpGate2 = Completer<void>();
        final ocrGate = Completer<TallyOcrResult>();

        final backend = _ControllableOcrBackend()
          ..warmUpGates.addAll([warmUpGate1, warmUpGate2]);
        final ocrBridge = FakeTallyReceiptOcrBridge()..pendingGate = ocrGate;

        await _pumpScreen(
          tester,
          modelState: _readyModelState(),
          backend: backend,
          ocrBridge: ocrBridge,
          includeUsdCommodity: true,
        );

        // Initial mount started warmUp #1 (CNY prefix), still pending on warmUpGate1.
        expect(backend.events.where((e) => e == 'warmUp'), hasLength(1));

        // Switch commodity to USD -> triggers warmUp #2 (USD prefix), still pending on warmUpGate2.
        await tester.tap(find.byKey(const Key('add.commodity')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('add.commodity.USD')));
        await tester.pump();
        await tester.pump();
        expect(backend.events.where((e) => e == 'warmUp'), hasLength(2));

        // Start receipt scan with USD still active -> same USD prefix dedupes (still 2 warmUp calls).
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pump();
        expect(backend.events.where((e) => e == 'warmUp'), hasLength(2));

        // Complete warmUp #1 FIRST while warmUp #2 is STILL in flight!
        warmUpGate1.complete();
        await tester.pump();

        // Tap × -> activeWarmUpCount is still 1 (warmUp #2 running), so backend.cancel() MUST be called!
        await tester.tap(find.byKey(const Key('tally.smartFill.cancel')));
        await tester.pump();

        expect(ocrBridge.cancelCalls, 1);
        expect(backend.cancelCalls, greaterThanOrEqualTo(1));
        warmUpGate2.complete();
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'M11: preserves typed bank SMS channel after scan cancel and retries failed receipt inference with receiptOcr channel',
      (tester) async {
        const smsText = '【招商银行】您尾号4821信用卡消费人民币32.00元，可用额度9000元';
        final ocrBridge = FakeTallyReceiptOcrBridge(
          nextCameraResult: const TallyOcrResult.cancelled(engine: 'fake'),
        );
        final backend = _ControllableOcrBackend()
          ..nextOutput = _simpleReceiptIrJson();

        await _pumpScreen(
          tester,
          modelState: _readyModelState(),
          backend: backend,
          ocrBridge: ocrBridge,
        );

        // Enter bank SMS -> SMS badge appears.
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          smsText,
        );
        await tester.pump();
        expect(find.byKey(const Key('tally.smartFill.smsBadge')), findsOneWidget);

        // Open receipt scan and cancel -> SMS badge & emailSms channel MUST remain untouched!
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.camera')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tally.smartFill.smsBadge')), findsOneWidget);

        // Submitting typed text still uses emailSms (not receiptOcr).
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();
        expect(backend.recordedRequests, hasLength(1));
        expect(backend.recordedRequests.single.channel, TallyChannel.emailSms);

        // Now trigger receipt scan whose inference fails while SMS text is still in input bar.
        backend.recordedRequests.clear();
        backend.nextInferError = const TallyNativeException(
          TallyErrorCode.decode,
          'Simulated transient failure',
        );
        ocrBridge.nextGalleryResult = const TallyOcrResult(
          status: TallyOcrStatus.ok,
          text: 'Corner Cafe\nIced Latte 32.00',
          lineCount: 2,
          engine: 'fake',
        );
        await tester.tap(find.byKey(const Key('tally.smartFill.scanReceipt')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('tally.receiptSheet.gallery')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tally.error.retry')), findsOneWidget);
        expect(backend.recordedRequests, hasLength(1));
        expect(backend.recordedRequests.single.channel, TallyChannel.receiptOcr);

        // Clear error and tap Retry -> MUST retry the failed receiptOcr text, NOT the SMS in input bar!
        backend.nextInferError = null;
        await tester.tap(find.byKey(const Key('tally.error.retry')));
        await tester.pumpAndSettle();
        expect(backend.recordedRequests, hasLength(2));
        expect(backend.recordedRequests.last.channel, TallyChannel.receiptOcr);
        expect(
          backend.recordedRequests.last.prompt.userSuffix,
          contains('Corner Cafe'),
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('tally.smartFill.input')))
              .controller
              ?.text,
          smsText,
        );
      },
    );
  });
}
