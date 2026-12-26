import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tally_llm/tally_llm.dart';
import 'package:zhang_app/core/theme/app_theme.dart';
import 'package:zhang_app/core/utils/device_clock.dart';
import 'package:zhang_app/data/api/zhang_api_client.dart';
import 'package:zhang_app/data/models/account.dart';
import 'package:zhang_app/data/models/amount.dart';
import 'package:zhang_app/data/models/commodity.dart';
import 'package:zhang_app/data/models/for_new_transaction.dart';
import 'package:zhang_app/data/models/journal.dart';
import 'package:zhang_app/data/models/options.dart';
import 'package:zhang_app/data/profiles/profile_providers.dart';
import 'package:zhang_app/data/profiles/profile_repository.dart';
import 'package:zhang_app/data/profiles/secret_store.dart';
import 'package:zhang_app/data/profiles/server_profile.dart';
import 'package:zhang_app/data/repositories/journal_repository.dart';
import 'package:zhang_app/data/repositories/ledger_data_providers.dart';
import 'package:zhang_app/features/account_picker/account_picker_data.dart';
import 'package:zhang_app/features/settings/settings_screen.dart';
import 'package:zhang_app/features/tally/tally_backend.dart';
import 'package:zhang_app/features/tally/tally_model_manager.dart';
import 'package:zhang_app/features/tally/tally_model_registry.dart';
import 'package:zhang_app/features/tally/tally_models.dart';
import 'package:zhang_app/features/tally/tally_native_backend.dart';
import 'package:zhang_app/features/tally/tally_prompt.dart';
import 'package:zhang_app/features/tally/tally_runtime_providers.dart';
import 'package:zhang_app/features/tally/tally_settings_section.dart';
import 'package:zhang_app/features/tally/tally_smart_fill_bar.dart';
import 'package:zhang_app/features/transaction_new/advanced_draft.dart';
import 'package:zhang_app/features/transaction_new/advanced_entry_screen.dart';
import 'package:zhang_app/features/transaction_new/entry_form.dart';
import 'package:zhang_app/features/transaction_new/entry_mode.dart';
import 'package:zhang_app/features/transaction_new/new_transaction_screen.dart';
import 'package:zhang_app/features/transaction_new/transaction_edit.dart';
import 'package:zhang_app/features/transaction_new/transaction_history.dart';
import 'package:zhang_app/l10n/l10n.dart';
import 'package:zhang_app/ledger_session.dart';
import 'package:zhang_app/main.dart' show zhangRetryPolicy;
import 'package:zhang_app/router.dart';

import '../../helpers/app_host.dart';
import '../../helpers/fake_adapter.dart';
import '../../helpers/fixtures.dart';

const _profile = ServerProfile(
  id: 'ledger-home',
  name: 'Home Ledger',
  baseUrl: 'https://ledger.example.com',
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
  _acc('Expenses:Transport:Transit', alias: 'Transit'),
  _acc('Expenses:Shopping', alias: 'Shopping'),
  _acc('Income:Salary', alias: 'Salary'),
];

class _StubHistory extends TransactionHistory {
  @override
  Future<List<HistoryEntry>> build() async => [
    HistoryEntry(
      datetime: deviceNow().subtract(const Duration(days: 1)),
      payee: 'Corner Cafe',
      narration: 'Morning latte',
      postings: [
        HistoryPosting('Expenses:Food:Coffee', Decimal.parse('32.00'), 'CNY'),
        HistoryPosting('Assets:WeChat', Decimal.parse('-32.00'), 'CNY'),
      ],
    ),
  ];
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

class _FakeBackupExcluder implements TallyBackupExcluder {
  @override
  Future<bool> excludeFromBackup(String path) async => true;
}

class _AlwaysSupportedChecker implements TallyDeviceSupportChecker {
  @override
  Future<TallyDeviceSupportResult> checkSupport() async =>
      const TallyDeviceSupportResult.supported();
}

class _StaticFilePicker implements TallyFilePicker {
  _StaticFilePicker(this.picked);

  final TallyPickedFile? picked;

  @override
  Future<TallyPickedFile?> pickGgufFile({int? maxBytes}) async => picked;
}

/// Custom [FakeTallyBackend] that can pause `warmUp` or `infer` on a
/// [Completer] to test mid-flight cancellation deterministically.
class _ControllableFakeBackend extends FakeTallyBackend {
  _ControllableFakeBackend({this.ignoreCancel = false});

  /// When `true`, simulates a late worker completion that arrives even after
  /// cooperative `cancel()` was requested.
  final bool ignoreCancel;

  Completer<void>? warmUpGate;
  Completer<String>? inferGate;
  String? nextOutput;
  int cancelCalls = 0;

  @override
  Future<TallyWarmUpResult> warmUp(
    String systemPrefix, {
    String? prefixHash,
  }) async {
    final gate = warmUpGate;
    if (gate != null) {
      await gate.future;
    }
    return super.warmUp(systemPrefix, prefixHash: prefixHash);
  }

  @override
  Future<TallyInferenceResponse> infer(
    TallyInferenceRequest request, {
    void Function(String token)? onToken,
  }) async {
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
    if (ignoreCancel) {
      // Do NOT advance FakeTallyBackend's operationGeneration so the pipeline
      // layer still yields the late result and tests genuinely exercise the UI
      // state guards (_parseRunId, _draftRevision, _intent, _openingAdvanced).
      return;
    }
    await super.cancel();
    if (warmUpGate != null && !warmUpGate!.isCompleted) {
      warmUpGate!.complete();
    }
    if (inferGate != null && !inferGate!.isCompleted) {
      inferGate!.complete('');
    }
  }
}

class _CountingExecutor implements TallyRuntimeExecutor {
  @override
  void Function()? onWorkerExited;

  int loadCount = 0;
  int setPrefixCount = 0;
  int inferCount = 0;
  int unloadCount = 0;
  int cancelCount = 0;

  @override
  Future<int> availableMemoryBytes() async => 4 * 1024 * 1024 * 1024;

  @override
  Future<TallyMemoryQueryResult> queryAvailableMemory() async =>
      const TallyMemoryQueryResult(known: true, bytes: 4 * 1024 * 1024 * 1024);

  @override
  Future<TallyRuntimeInfo> runtimeInfo() async => const TallyRuntimeInfo(
    abiVersion: 2,
    backendName: 'metal',
    archAbi: 'arm64',
    metalSupported: true,
    flashAttnSupported: true,
    kvQ8Supported: true,
    isSimulator: false,
    availableMemoryBytes: 4 * 1024 * 1024 * 1024,
    recommendedThreads: 4,
    recommendedThreadsBatch: 4,
    recommendedGpuLayers: 99,
    llamaCppTag: 'b5000',
  );

  @override
  Future<void> load(TallyEngineConfig config) async {
    loadCount++;
  }

  @override
  Future<TallyPrefixStats> setPrefix(
    String systemPrefix,
    String prefixHash,
  ) async {
    setPrefixCount++;
    return const TallyPrefixStats(
      promptTokens: 32,
      cacheHit: false,
      prefillMs: 5,
    );
  }

  @override
  Future<TallyGenerationResult> infer({
    required String systemPrefix,
    required String prefixHash,
    required String userSuffix,
    String? gbnfGrammar,
    required int maxTokens,
    void Function(String token)? onToken,
  }) async {
    inferCount++;
    return const TallyGenerationResult(
      text: '{}',
      backendName: 'metal',
      ttftMs: 5,
      prefillMs: 5,
      decodeMs: 5,
      promptTokens: 40,
      cachedPrefixTokens: 32,
      generatedTokens: 2,
      cancelled: false,
      peakRssBytes: 128 * 1024 * 1024,
      stopReason: TallyStopReason.eog,
    );
  }

  @override
  Future<void> cancel() async {
    cancelCount++;
  }

  @override
  Future<void> clearKv() async {}

  @override
  Future<void> unload() async {
    unloadCount++;
  }

  @override
  Future<void> dispose() async {}
}

class _ThrowingClearKvBackend extends FakeTallyBackend {
  @override
  Future<void> clearKvCache() async {
    clearKvCacheCount++;
    throw StateError('worker clear_kv failed');
  }
}

class _FailingExecutor implements TallyRuntimeExecutor {
  _FailingExecutor(this.loadError);

  final TallyNativeException loadError;

  @override
  VoidCallback? onWorkerExited;

  @override
  Future<TallyMemoryQueryResult> queryAvailableMemory() async =>
      const TallyMemoryQueryResult(known: true, bytes: 1024 * 1024 * 1024);

  @override
  Future<int> availableMemoryBytes() async => 1024 * 1024 * 1024;

  @override
  Future<TallyRuntimeInfo> runtimeInfo() async => const TallyRuntimeInfo(
    abiVersion: 2,
    backendName: 'metal',
    archAbi: 'arm64',
    metalSupported: true,
    flashAttnSupported: true,
    kvQ8Supported: true,
    isSimulator: false,
    availableMemoryBytes: 1024 * 1024 * 1024,
    recommendedThreads: 4,
    recommendedThreadsBatch: 4,
    recommendedGpuLayers: 99,
    llamaCppTag: 'b5000',
  );

  @override
  Future<void> load(TallyEngineConfig config) async {
    throw loadError;
  }

  @override
  Future<TallyPrefixStats> setPrefix(
    String systemPrefix,
    String prefixHash,
  ) async =>
      const TallyPrefixStats(promptTokens: 0, cacheHit: false, prefillMs: 0);

  @override
  Future<TallyGenerationResult> infer({
    required String systemPrefix,
    required String prefixHash,
    required String userSuffix,
    String? gbnfGrammar,
    int maxTokens = 512,
    void Function(String token)? onToken,
  }) async {
    throw loadError;
  }

  @override
  Future<void> cancel() async {}

  @override
  Future<void> clearKv() async {}

  @override
  Future<void> unload() async {}

  @override
  Future<void> dispose() async {}
}

class _Harness {
  _Harness({
    required this.prefs,
    required this.manager,
    required this.backend,
    required this.adapter,
  });

  final SharedPreferences prefs;
  final _TestTallyModelManager manager;
  final FakeTallyBackend backend;
  final FakeAdapter adapter;
}

Future<_Harness> _pumpEntryScreen(
  WidgetTester tester, {
  required TallyModelState modelState,
  FakeTallyBackend? backend,
  Future<List<Account>> Function()? accountsLoader,
  Locale locale = const Locale('en'),
  ThemeData? theme,
  bool failFirstCreate = false,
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

  final effectiveBackend = backend ?? FakeTallyBackend();
  var createAttempts = 0;
  final adapter = FakeAdapter((options) {
    if (options.uri.path.endsWith('/api/transactions/preview')) {
      return jsonResponse({'data': fixtureData('transaction_preview.json')});
    }
    if (options.uri.path.endsWith('/api/transactions') &&
        options.method == 'POST') {
      createAttempts++;
      if (failFirstCreate && createAttempts == 1) {
        return jsonResponse({'message': 'temporary error'}, status: 500);
      }
      return jsonResponse({
        'data': {'id': 'tx-100', 'version': 'v1'},
      });
    }
    return jsonResponse({'data': {}});
  });

  final dio = ZhangApiClient.createDio(_profile)..httpClientAdapter = adapter;
  final client = ZhangApiClient(_profile, dio: dio);
  final repo = JournalRepository(client);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        secretStoreProvider.overrideWithValue(InMemorySecretStore()),
        activeProfileProvider.overrideWithValue(_profile),
        initialProfilesStateProvider.overrideWithValue(
          const ProfilesState(profiles: [_profile], activeId: 'ledger-home'),
        ),
        appVersionProvider.overrideWith((ref) async => '1.1.0 (115)'),
        journalRepositoryProvider.overrideWithValue(repo),
        ledgerClockOffsetProvider.overrideWith((ref) async => Duration.zero),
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
            'USD': Commodity(
              name: 'USD',
              precision: 2,
              prefix: r'$',
              totalAmount: Decimal.zero,
            ),
            'JPY': Commodity(
              name: 'JPY',
              precision: 0,
              prefix: '¥',
              totalAmount: Decimal.zero,
            ),
          },
        ),
        transactionHistoryProvider.overrideWith(_StubHistory.new),
        forNewTransactionProvider.overrideWith(
          (ref) async => const ForNewTransaction(payees: [], accountNames: []),
        ),
        tallyModelManagerInstanceProvider.overrideWithValue(manager),
        tallyInferenceBackendProvider.overrideWithValue(effectiveBackend),
      ],
      child: MaterialApp(
        theme: theme ?? zhangLightTheme,
        locale: locale,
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
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  if (accountsLoader == null) {
    await tester.pumpAndSettle();
  }
  return _Harness(
    prefs: prefs,
    manager: manager,
    backend: effectiveBackend,
    adapter: adapter,
  );
}

TallyModelState _readyState({bool enabled = true}) => TallyModelState(
  spec: TallyModelRegistry.defaultModel,
  stage: TallyModelStage.ready,
  preferences: TallyModelPreferences(
    enabled: enabled,
    installedSource: TallyInstalledSource.huggingFace,
  ),
  downloadedBytes: TallyModelRegistry.defaultModel.expectedBytes,
  installedFilePath: '/tmp/tally-1-0.6b-v1.0.0-Q4_K_M.gguf',
);

TallyModelState _notDownloadedState({bool dismissed = false}) =>
    TallyModelState(
      spec: TallyModelRegistry.defaultModel,
      stage: TallyModelStage.notDownloaded,
      preferences: TallyModelPreferences(dismissedOnboardingBanner: dismissed),
    );

void main() {
  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'zhang_app',
      packageName: 'com.zhangaccounting.app',
      version: '1.1.0',
      buildNumber: '115',
      buildSignature: '',
    );
  });

  group('detectTallyChannel', () {
    test('classifies bank SMS and bill alerts as emailSms', () {
      expect(
        detectTallyChannel('【招商银行】您尾号8842信用卡消费人民币128.00元，可用额度19872.00元。'),
        TallyChannel.emailSms,
      );
      expect(
        detectTallyChannel(
          'Transaction alert: Your card ending in 4242 was charged 18.50 USD at Coffee Shop.',
        ),
        TallyChannel.emailSms,
      );
      expect(
        detectTallyChannel('カード利用のご利用通知：ご利用金額 1,280円'),
        TallyChannel.emailSms,
      );
      expect(
        detectTallyChannel('Coffee 32 CNY with WeChat'),
        TallyChannel.freeform,
      );
    });
  });

  group('NewTransactionScreen smart fill UI', () {
    testWidgets(
      '1. not downloaded: zero-footprint form + AppBar sparkle -> sheet -> dismiss forever persists',
      (tester) async {
        final h = await _pumpEntryScreen(
          tester,
          modelState: _notDownloadedState(),
        );

        // Zero footprint in form body; sparkle icon in AppBar.
        expect(find.byKey(const Key('tally.smartFill.bar')), findsNothing);
        expect(
          find.byKey(const Key('tally.onboarding.action')),
          findsOneWidget,
        );

        // Open onboarding bottom sheet.
        await tester.tap(find.byKey(const Key('tally.onboarding.action')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.onboarding.sheet')), findsOneWidget);
        expect(
          find.text('Tally-1 0.6B · 271.5 MB · 100% offline'),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('tally.onboarding.openSettings')),
          findsOneWidget,
        );

        // Tap "Don't show again" -> persists dismissedOnboardingBanner and hides sparkle.
        await tester.tap(find.byKey(const Key('tally.onboarding.dismiss')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.onboarding.action')), findsNothing);
        expect(
          h.prefs.getBool(
            TallyModelPreferencesStore.keyDismissedOnboardingBanner,
          ),
          isTrue,
        );
      },
    );

    testWidgets(
      '1b. not downloaded: Open model settings navigates to focused TallyModelSettingsScreen; unsupported hides sparkle',
      (tester) async {
        final h = await _pumpEntryScreen(
          tester,
          modelState: _notDownloadedState(),
        );

        await tester.tap(find.byKey(const Key('tally.onboarding.action')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('tally.onboarding.openSettings')),
        );
        await tester.pumpAndSettle();

        expect(find.byType(TallyModelSettingsScreen), findsOneWidget);
        expect(find.byType(TallySettingsSection), findsOneWidget);
        expect(find.byType(SettingsScreen), findsNothing);
        expect(find.byKey(const Key('settings.addServer')), findsNothing);

        // Return to entry screen and switch to unsupported -> zero footprint, no sparkle.
        Navigator.of(tester.element(find.byType(TallyModelSettingsScreen)))
            .pop();
        await tester.pumpAndSettle();
        h.manager.value = TallyModelState(
          spec: TallyModelRegistry.defaultModel,
          stage: TallyModelStage.unsupported,
          preferences: const TallyModelPreferences(),
          unsupportedReason: '32-bit Android',
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.smartFill.bar')), findsNothing);
        expect(find.byKey(const Key('tally.onboarding.action')), findsNothing);
      },
    );

    testWidgets(
      '2. model ready: renders single-line smart fill bar, auto warms up KV prefix, cancels warmUp on leave',
      (tester) async {
        final backend = _ControllableFakeBackend();
        backend.warmUpGate = Completer<void>();

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        expect(find.byKey(const Key('tally.smartFill.bar')), findsOneWidget);
        expect(find.byKey(const Key('tally.smartFill.paste')), findsOneWidget);
        expect(find.byKey(const Key('tally.onboarding.action')), findsNothing);

        // Pop screen while silent warm-up is still in flight -> cancels cleanly with no error.
        await tester.tap(find.byKey(const Key('add.close')));
        await tester.pumpAndSettle();
        expect(backend.cancelCalls, greaterThanOrEqualTo(1));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '2b. model ready: completes silent warmUp with ledger system prefix when accounts are loaded',
      (tester) async {
        final backend = FakeTallyBackend();

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        expect(backend.warmUpCount, 1);
        expect(backend.lastWarmedPrefix, contains('Expenses:Food:Coffee'));
        expect(backend.lastWarmedPrefix, contains('Assets:WeChat'));
      },
    );

    testWidgets(
      '3. simple two-leg expense prefill + summary banner + one-tap Undo restores 100% of prior manual draft',
      (tester) async {
        final backend = FakeTallyBackend(
          queuedResponses: [
            jsonEncode({
              'date': '2026-12-26',
              'time': null,
              'flag': '*',
              'payee': 'Corner Cafe',
              'narration': 'Iced latte',
              'postings': [
                {
                  'account': 'Expenses:Food:Coffee',
                  'amount': '32.50',
                  'currency': 'CNY',
                },
                {
                  'account': 'Assets:WeChat',
                  'amount': '-32.50',
                  'currency': 'CNY',
                },
              ],
              'tags': ['coffee'],
              'links': [],
              'meta': {},
              'confidence': 'high',
              'suggested_account': null,
              'note': null,
            }),
          ],
        );

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        // Pre-populate manual draft first to verify Undo restores everything.
        await tester.tap(
          find.byKey(const Key('add.category.Expenses:Shopping')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.9')));
        await tester.tap(find.byKey(const Key('add.key.9')));
        await tester.pump();
        await tester.scrollUntilVisible(
          find.byKey(const Key('add.payee')),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.enterText(
          find.byKey(const Key('add.payee')),
          'Manual Shop',
        );
        await tester.pump();
        await tester.ensureVisible(find.byKey(const Key('add.narration')));
        await tester.pump();
        await tester.enterText(
          find.byKey(const Key('add.narration')),
          'Manual note',
        );
        await tester.pump();

        expect(
          tester.widget<Text>(find.byKey(const Key('add.amount'))).data,
          '¥99',
        );

        // Scroll back to smart fill bar and submit.
        await tester.scrollUntilVisible(
          find.byKey(const Key('tally.smartFill.input')),
          -200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Corner Cafe iced latte 32.50 CNY via WeChat',
        );
        await tester.pump();
        expect(find.byKey(const Key('tally.smartFill.submit')), findsOneWidget);

        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();

        // Prefilled fields & M3 secondaryContainer summary banner + highlights.
        expect(
          find.byKey(const Key('tally.prefill.summaryBanner')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('tally.highlight.category')),
          findsOneWidget,
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('add.amount'))).data,
          '¥32.5',
        );
        // Tags chip is at the right end of the horizontal chip strip.
        await tester.scrollUntilVisible(
          find.byKey(const Key('add.tags')),
          150,
          scrollable: find.ancestor(
            of: find.byKey(const Key('add.date')),
            matching: find.byType(Scrollable),
          ),
        );
        expect(find.text('#coffee'), findsOneWidget);

        await tester.scrollUntilVisible(
          find.byKey(const Key('add.narration')),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.payee')))
              .controller!
              .text,
          'Corner Cafe',
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.narration')))
              .controller!
              .text,
          'Iced latte',
        );

        // Scroll back to top and tap Undo -> 100% restores prior manual draft.
        await tester.scrollUntilVisible(
          find.byKey(const Key('tally.prefill.undo')),
          -200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.byKey(const Key('tally.prefill.undo')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('tally.prefill.summaryBanner')),
          findsNothing,
        );
        expect(find.byKey(const Key('tally.highlight.category')), findsNothing);
        expect(
          tester.widget<Text>(find.byKey(const Key('add.amount'))).data,
          '¥99',
        );
        expect(find.text('#coffee'), findsNothing);
        await tester.scrollUntilVisible(
          find.byKey(const Key('add.narration')),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.payee')))
              .controller!
              .text,
          'Manual Shop',
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.narration')))
              .controller!
              .text,
          'Manual note',
        );
      },
    );

    testWidgets(
      '4. multi-leg split & cross-currency route to AdvancedEntryScreen with the exact same CreateIntent.key',
      (tester) async {
        final backend = FakeTallyBackend(
          queuedResponses: [
            // Cross-currency + 3-leg split
            jsonEncode({
              'date': '2026-12-26',
              'time': null,
              'flag': '*',
              'payee': 'Airport Duty Free',
              'narration': 'Coffee and snacks split',
              'postings': [
                {
                  'account': 'Expenses:Food:Coffee',
                  'amount': '10.00',
                  'currency': 'USD',
                  'unit_price': {'amount': '7.20', 'currency': 'CNY'},
                },
                {
                  'account': 'Expenses:Food:Dining',
                  'amount': '5.00',
                  'currency': 'USD',
                  'unit_price': {'amount': '7.20', 'currency': 'CNY'},
                },
                {
                  'account': 'Liabilities:Card:Visa',
                  'amount': '-108.00',
                  'currency': 'CNY',
                },
              ],
              'tags': ['travel'],
              'links': [],
              'meta': {},
              'confidence': 'high',
              'suggested_account': null,
              'note': null,
            }),
          ],
        );

        final h = await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
          failFirstCreate: true,
        );

        // Trigger one failed manual save first so NewTransactionScreen's CreateIntent
        // exposes its exact Idempotency-Key over the wire.
        await tester.tap(
          find.byKey(const Key('add.category.Expenses:Shopping')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.1')));
        await tester.tap(find.byKey(const Key('add.key.0')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.save')));
        await tester.pumpAndSettle();

        final simpleCreateReq = h.adapter.requests.firstWhere(
          (r) => r.uri.path.endsWith('/api/transactions') && r.method == 'POST',
        );
        final simpleIdempotencyKey =
            simpleCreateReq.headers['Idempotency-Key'] as String?;
        expect(simpleIdempotencyKey, isNotNull);

        // Now run smart fill returning a 3-leg cross-currency split.
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Airport Duty Free 10 USD coffee + 5 USD dining @ 7.20 CNY on Visa 108 CNY',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();

        // Routed to AdvancedEntryScreen with exact same CreateIntent.key.
        final advWidget = tester.widget<AdvancedEntryScreen>(
          find.byType(AdvancedEntryScreen),
        );
        expect(advWidget.args?.intent?.key, simpleIdempotencyKey);
        expect(
          find.byKey(const Key('tally.advanced.prefillBanner')),
          findsOneWidget,
        );
        expect(find.text('Expenses:Food:Coffee'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('Liabilities:Card:Visa'),
          250,
          scrollable: find
              .descendant(
                of: find.byKey(const Key('adv.body')),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        expect(find.text('Expenses:Food:Dining'), findsOneWidget);
        expect(find.text('Liabilities:Card:Visa'), findsOneWidget);

        // Tap Save on AdvancedEntryScreen -> sends the exact same Idempotency-Key!
        await tester.tap(find.byKey(const Key('adv.save')));
        await tester.pumpAndSettle();

        final postRequests = h.adapter.requests
            .where(
              (r) =>
                  r.uri.path.endsWith('/api/transactions') &&
                  r.method == 'POST',
            )
            .toList();
        expect(postRequests.length, 2);
        expect(
          postRequests.last.headers['Idempotency-Key'],
          simpleIdempotencyKey,
        );
      },
    );

    testWidgets(
      '5. __UNCERTAIN__ and __PROPOSE_NEW__ sentinel banners + one-tap AccountPickerSheet with prefilled query',
      (tester) async {
        final backend = FakeTallyBackend(
          queuedResponses: [
            // First response: __UNCERTAIN__
            jsonEncode({
              'date': '2026-12-26',
              'time': null,
              'flag': '!',
              'payee': '7-Eleven',
              'narration': 'Quick stop',
              'postings': [
                {
                  'account': '__UNCERTAIN__',
                  'amount': '28.00',
                  'currency': 'CNY',
                },
                {
                  'account': 'Assets:WeChat',
                  'amount': '-28.00',
                  'currency': 'CNY',
                },
              ],
              'tags': [],
              'links': [],
              'meta': {},
              'confidence': 'low',
              'suggested_account': null,
              'note': 'Convenience store',
            }),
            // Second response: __PROPOSE_NEW__
            jsonEncode({
              'date': '2026-12-26',
              'time': null,
              'flag': '!',
              'payee': 'Artisan Roasters',
              'narration': 'Beans',
              'postings': [
                {
                  'account': '__PROPOSE_NEW__',
                  'amount': '68.00',
                  'currency': 'CNY',
                },
                {
                  'account': 'Assets:WeChat',
                  'amount': '-68.00',
                  'currency': 'CNY',
                },
              ],
              'tags': [],
              'links': [],
              'meta': {},
              'confidence': 'medium',
              'suggested_account': 'Expenses:Food:Roastery',
              'note': null,
            }),
          ],
        );

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        // 1) __UNCERTAIN__
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          '7-Eleven 28 CNY WeChat',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.sentinel.banner')), findsOneWidget);
        expect(
          find.text(
            'Category is ambiguous for this merchant. Please pick a category.',
          ),
          findsOneWidget,
        );
        // Save button remains disabled because category is intentionally null.
        final saveInkWell = tester.widget<InkWell>(
          find.descendant(
            of: find.byKey(const Key('add.key.save')),
            matching: find.byType(InkWell),
          ),
        );
        expect(saveInkWell.onTap, isNull);

        // 2) __PROPOSE_NEW__
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Artisan Roasters beans 68 CNY WeChat',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.sentinel.banner')), findsOneWidget);
        expect(find.textContaining('Expenses:Food:Roastery'), findsOneWidget);
        expect(
          find.byKey(const Key('tally.sentinel.pickAccount')),
          findsOneWidget,
        );

        // Tap "Choose account" -> opens AccountPickerSheet prefilled with "Food".
        await tester.tap(find.byKey(const Key('tally.sentinel.pickAccount')));
        await tester.pumpAndSettle();

        final searchField = tester.widget<TextField>(
          find.byKey(const Key('picker.search')),
        );
        expect(searchField.controller!.text, 'Food');
        expect(
          find.byKey(const Key('picker.account.Expenses:Food:Coffee')),
          findsOneWidget,
        );

        // Pick an existing account -> fills category and dismisses sentinel banner.
        await tester.tap(
          find.byKey(const Key('picker.account.Expenses:Food:Coffee')),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.sentinel.banner')), findsNothing);
      },
    );

    testWidgets(
      '6. cancelling during inference calls backend.cancel() and leaves form unpolluted',
      (tester) async {
        final backend = _ControllableFakeBackend();
        backend.inferGate = Completer<String>();

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        // Enter a manual payee first.
        await tester.enterText(find.byKey(const Key('add.payee')), 'Keep Me');
        await tester.pump();

        // Start inference (stays pending on inferGate).
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Coffee 25 CNY',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pump();

        expect(
          find.byKey(const Key('tally.smartFill.progress')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('tally.smartFill.cancel')), findsOneWidget);

        // Tap cancel.
        await tester.tap(find.byKey(const Key('tally.smartFill.cancel')));
        await tester.pumpAndSettle();

        expect(backend.cancelCalls, 1);
        expect(find.byKey(const Key('tally.smartFill.progress')), findsNothing);
        expect(
          find.byKey(const Key('tally.prefill.summaryBanner')),
          findsNothing,
        );
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('add.payee')))
              .controller!
              .text,
          'Keep Me',
        );
      },
    );

    testWidgets(
      '7. LedgerSessionHost profile switch clears KV cache immediately without disposing model manager',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final fakeBackend = FakeTallyBackend();

        const p1 = ServerProfile(
          id: 'p1',
          name: 'Home Ledger',
          baseUrl: 'https://a.example.com',
        );
        const p2 = ServerProfile(
          id: 'p2',
          name: 'Side Project',
          baseUrl: 'https://b.example.com',
        );

        final probeKey = GlobalKey();
        await tester.pumpWidget(
          LedgerSessionHost(
            initialProfiles: const ProfilesState(
              profiles: [p1, p2],
              activeId: 'p1',
            ),
            overrides: [
              sharedPreferencesProvider.overrideWithValue(prefs),
              secretStoreProvider.overrideWithValue(InMemorySecretStore()),
              tallyBackendFactoryProvider.overrideWithValue(
                (_, _) => fakeBackend,
              ),
            ],
            child: MaterialApp(home: SizedBox(key: probeKey)),
          ),
        );
        await tester.pump();

        final containerA = ProviderScope.containerOf(probeKey.currentContext!);
        final managerA = containerA.read(tallyModelManagerInstanceProvider);
        final runtimeA = containerA.read(tallyRuntimeProvider);
        await runtimeA.backend.warmUp(
          '<|im_start|>system\nLedger A<|im_end|>\n',
        );
        expect(fakeBackend.lastWarmedPrefix, contains('Ledger A'));
        expect(fakeBackend.clearKvCacheCount, 0);
        expect(fakeBackend.unloadCount, 0);

        // Switch ServerProfile to Ledger B.
        await containerA.read(profilesProvider.notifier).activate('p2');
        await tester.pump();
        await tester.pump();

        final containerB = ProviderScope.containerOf(probeKey.currentContext!);
        expect(identical(containerA, containerB), isFalse);

        // Same model manager & same runtime/backend (no 272 MB weight reload),
        // but KV cache was immediately evicted!
        final managerB = containerB.read(tallyModelManagerInstanceProvider);
        final runtimeB = containerB.read(tallyRuntimeProvider);
        expect(identical(managerA, managerB), isTrue);
        expect(identical(runtimeA, runtimeB), isTrue);
        expect(fakeBackend.clearKvCacheCount, 1);
        expect(fakeBackend.lastWarmedPrefix, isNull);
        expect(fakeBackend.unloadCount, 0);
      },
    );

    test('8. TallyModelManager.deleteModel() runs beforeDeleteHook to unload backend before unlinking file', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'tally_runtime_delete_test_',
      );
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      // Create a tiny valid GGUF test file & matching spec.
      final payload = Uint8List.fromList([
        ...TallyModelRegistry.ggufMagicBytes,
        ...utf8.encode('synthetic-gguf-payload-for-delete-hook'),
      ]);
      final digest = sha256.convert(payload).toString();
      final testSpec = TallyModelSpec(
        id: 'test-model',
        displayName: 'Test Model',
        quantization: 'Q4_K_M',
        repo: 'test/model',
        revision: 'v1.0.0',
        fileName: 'test-model.gguf',
        expectedBytes: payload.length,
        expectedSha256: digest,
        huggingFaceUrl: 'https://example.com/test-model.gguf',
        mirrorUrl: 'https://mirror.example.com/test-model.gguf',
      );

      final modelDir = Directory(
        '${tempDir.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      );
      await modelDir.create(recursive: true);
      final modelFile = File(
        '${modelDir.path}${Platform.pathSeparator}${testSpec.fileName}',
      );
      await modelFile.writeAsBytes(payload, flush: true);

      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();

      var unloadCalledBeforeUnlink = false;
      final fakeBackend = FakeTallyBackend();
      final manager = TallyModelManager(
        prefs: prefs,
        spec: testSpec,
        supportDirectoryProvider: () async => tempDir,
        backupExcluder: _FakeBackupExcluder(),
        deviceSupportChecker: _AlwaysSupportedChecker(),
        verifier: (req) async => verifyGgufFileSync(req),
        fileUnlinker: (file) async {
          if (file.path == modelFile.path) {
            unloadCalledBeforeUnlink = fakeBackend.unloadCount > 0;
          }
          await file.delete();
        },
      );
      addTearDown(manager.dispose);

      final runtime = TallyRuntime(
        backend: fakeBackend,
        modelManager: manager,
        attachLifecycle: false,
      );

      await manager.initialize();
      expect(manager.value.isReady, isTrue);
      await fakeBackend.warmUp('<|im_start|>system\nTest<|im_end|>\n');
      expect(fakeBackend.status, TallyBackendStatus.ready);

      final deleted = await manager.deleteModel();
      expect(deleted, isTrue);
      expect(fakeBackend.unloadCount, 1);
      expect(unloadCalledBeforeUnlink, isTrue);
      expect(fakeBackend.status, TallyBackendStatus.unloaded);
      expect(await modelFile.exists(), isFalse);

      // Disposing runtime unregisters the hook cleanly.
      runtime.dispose();
      await manager.deleteModel();
      expect(fakeBackend.unloadCount, 1);
    });

    testWidgets(
      '9. zero auto-submit guard: FakeAdapter receives 0 POST /api/transactions until user taps Save',
      (tester) async {
        final backend = FakeTallyBackend(
          queuedResponses: [
            jsonEncode({
              'date': '2026-12-26',
              'time': null,
              'flag': '*',
              'payee': 'Corner Cafe',
              'narration': 'Americano',
              'postings': [
                {
                  'account': 'Expenses:Food:Coffee',
                  'amount': '24.00',
                  'currency': 'CNY',
                },
                {
                  'account': 'Assets:WeChat',
                  'amount': '-24.00',
                  'currency': 'CNY',
                },
              ],
              'tags': [],
              'links': [],
              'meta': {},
              'confidence': 'high',
              'suggested_account': null,
              'note': null,
            }),
          ],
        );

        final h = await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Corner Cafe Americano 24 CNY WeChat',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();

        // Prefill completed and visible — ZERO network writes!
        expect(
          find.byKey(const Key('tally.prefill.summaryBanner')),
          findsOneWidget,
        );
        expect(
          h.adapter.requests
              .where(
                (r) =>
                    r.uri.path.endsWith('/api/transactions') &&
                    r.method == 'POST',
              )
              .length,
          0,
        );
        expect(
          h.adapter.requests
              .where((r) => r.uri.path.endsWith('/api/transactions/preview'))
              .length,
          0,
        );

        // Only after user manually taps Save does preview -> create execute.
        await tester.tap(find.byKey(const Key('add.key.save')));
        await tester.pumpAndSettle();

        final paths = h.adapter.requests
            .map((r) => '${r.method} ${r.uri.path}')
            .toList();
        expect(
          paths,
          containsAllInOrder([
            'POST /api/transactions/preview',
            'POST /api/transactions',
          ]),
        );
        final createReq = h.adapter.requests.last;
        expect(createReq.headers['Idempotency-Key'], isNotEmpty);
      },
    );

    testWidgets(
      '10. clipboard paste auto-detects bank SMS channel and passes emailSms to backend',
      (tester) async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.getData') {
                return <String, dynamic>{
                  'text': '【招商银行】您尾号8842信用卡消费人民币36.00元，商户星巴克，可用额度19800.00元。',
                };
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
        });

        final backend = FakeTallyBackend(
          queuedResponses: [
            jsonEncode({
              'date': '2026-12-26',
              'time': null,
              'flag': '*',
              'payee': '星巴克',
              'narration': '',
              'postings': [
                {
                  'account': 'Expenses:Food:Coffee',
                  'amount': '36.00',
                  'currency': 'CNY',
                },
                {
                  'account': 'Liabilities:Card:Visa',
                  'amount': '-36.00',
                  'currency': 'CNY',
                },
              ],
              'tags': [],
              'links': [],
              'meta': {},
              'confidence': 'high',
              'suggested_account': null,
              'note': null,
            }),
          ],
        );

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        await tester.tap(find.byKey(const Key('tally.smartFill.paste')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('tally.smartFill.smsBadge')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();

        expect(backend.recordedRequests.last.channel, TallyChannel.emailSms);
      },
    );

    testWidgets(
      '11. ledger accounts loading disables parse button with gentle hint and keeps UI unblocked',
      (tester) async {
        final accountsCompleter = Completer<List<Account>>();
        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          accountsLoader: () => accountsCompleter.future,
        );

        expect(
          find.byKey(const Key('tally.smartFill.waitingAccounts')),
          findsOneWidget,
        );

        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Coffee 32 CNY',
        );
        await tester.pump();

        final submitButton = tester.widget<IconButton>(
          find.byKey(const Key('tally.smartFill.submit')),
        );
        expect(submitButton.onPressed, isNull);

        // Once accounts arrive, button enables and waiting hint disappears.
        accountsCompleter.complete(_syntheticAccounts);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('tally.smartFill.waitingAccounts')),
          findsNothing,
        );
        final enabledButton = tester.widget<IconButton>(
          find.byKey(const Key('tally.smartFill.submit')),
        );
        expect(enabledButton.onPressed, isNotNull);
      },
    );

    testWidgets(
      '12. low-memory and parse errors show dismissible inline M3 banner without modal dialog',
      (tester) async {
        var throwOom = true;
        final backend = FakeTallyBackend(
          handler: (_) {
            if (throwOom) {
              throw const TallyNativeException(
                TallyErrorCode.insufficientMemory,
                'Insufficient available memory',
              );
            }
            return 'not valid json at all';
          },
        );

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Lunch 45 CNY',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();

        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byKey(const Key('tally.error.banner')), findsOneWidget);
        expect(
          find.textContaining('Not enough available memory'),
          findsOneWidget,
        );

        // Retry with malformed output -> switches to generic error banner, dismissible.
        throwOom = false;
        await tester.tap(find.byKey(const Key('tally.error.retry')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.error.banner')), findsOneWidget);
        expect(find.textContaining('Could not parse'), findsOneWidget);

        await tester.tap(find.byKey(const Key('tally.error.dismiss')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tally.error.banner')), findsNothing);
      },
    );

    testWidgets(
      '13. transfer mode prefill and Gate 2 numeric-anchor review warning banner',
      (tester) async {
        final backend = FakeTallyBackend(
          queuedResponses: [
            // Transfer where amount 500.00 is not anchored in rawText -> Gate 2 warning
            jsonEncode({
              'date': '2026-12-26',
              'time': null,
              'flag': '*',
              'payee': 'Self Transfer',
              'narration': 'Top up WeChat',
              'postings': [
                {
                  'account': 'Assets:Bank:Checking',
                  'amount': '-500.00',
                  'currency': 'CNY',
                },
                {
                  'account': 'Assets:WeChat',
                  'amount': '500.00',
                  'currency': 'CNY',
                },
              ],
              'tags': [],
              'links': [],
              'meta': {},
              'confidence': 'high',
              'suggested_account': null,
              'note': null,
            }),
          ],
        );

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Move money from Checking to WeChat',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('add.from')), findsOneWidget);
        expect(find.byKey(const Key('add.to')), findsOneWidget);
        expect(find.byKey(const Key('tally.warning.banner')), findsOneWidget);
        expect(
          find.byKey(const Key('tally.amount.warningIcon')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      '14. H1: switching ledger via Settings opened from entry screen closes stale draft and sends 0 requests to ledger B',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();

        const ledgerA = ServerProfile(
          id: 'ledger-a',
          name: 'Ledger A',
          baseUrl: 'https://ledger-a.example.com',
        );
        const ledgerB = ServerProfile(
          id: 'ledger-b',
          name: 'Ledger B',
          baseUrl: 'https://ledger-b.example.com',
        );

        final requestsToB = <String>[];
        final adapter = FakeAdapter((options) {
          if (options.uri.host == 'ledger-b.example.com') {
            requestsToB.add('${options.method} ${options.uri.path}');
          }
          if (options.uri.path.endsWith('/api/info')) {
            return jsonResponse({
              'data': {
                'title': options.uri.host == 'ledger-a.example.com'
                    ? 'Ledger A'
                    : 'Ledger B',
                'version': '0.3.0',
                'buildDate': '2026-10-15',
                'format': 'zhang',
              },
            });
          }
          if (options.uri.path.endsWith('/api/transactions/preview')) {
            return jsonResponse({
              'data': fixtureData('transaction_preview.json'),
            });
          }
          if (options.uri.path.endsWith('/api/transactions') &&
              options.method == 'POST') {
            return jsonResponse({
              'data': {'id': 'tx-leaked', 'version': 'v1'},
            });
          }
          return jsonResponse({'data': {}});
        });

        final manager = _TestTallyModelManager(
          prefs: prefs,
          initialState: _notDownloadedState(),
        );
        addTearDown(manager.dispose);

        final host = await pumpAppHost(
          tester,
          initial: const ProfilesState(
            profiles: [ledgerA, ledgerB],
            activeId: 'ledger-a',
          ),
          retry: zhangRetryPolicy,
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            secretStoreProvider.overrideWithValue(InMemorySecretStore()),
            appVersionProvider.overrideWith((ref) async => '1.1.0 (115)'),
            journalRepositoryProvider.overrideWith((ref) {
              final p = ref.watch(activeProfileProvider) ?? ledgerA;
              final dio = ZhangApiClient.createDio(p)
                ..httpClientAdapter = adapter;
              return JournalRepository(ZhangApiClient(p, dio: dio));
            }),
            ledgerClockOffsetProvider.overrideWith(
              (ref) async => Duration.zero,
            ),
            pickerAccountsProvider.overrideWith(
              (ref) async => _syntheticAccounts,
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
            tallyModelManagerInstanceProvider.overrideWithValue(manager),
          ],
        );

        // Open NewTransactionScreen from the shell FAB under Ledger A.
        await tester.tap(find.byType(FloatingActionButton));
        await tester.pumpAndSettle();
        expect(find.byType(NewTransactionScreen), findsOneWidget);

        // Fill a Ledger A draft.
        await tester.tap(
          find.byKey(const Key('add.category.Expenses:Shopping')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.8')));
        await tester.tap(find.byKey(const Key('add.key.8')));
        await tester.pump();
        await tester.enterText(
          find.byKey(const Key('add.payee')),
          'Ledger A Secret Cafe',
        );
        await tester.pump();

        // Tap AppBar sparkle -> Open model settings pushes focused
        // TallyModelSettingsScreen (NO server switcher, NO full SettingsScreen).
        await tester.tap(find.byKey(const Key('tally.onboarding.action')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('tally.onboarding.openSettings')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(TallyModelSettingsScreen), findsOneWidget);
        expect(find.byType(SettingsScreen), findsNothing);
        expect(find.byKey(const Key('settings.addServer')), findsNothing);

        // Even if Ledger B is activated externally while on model settings,
        // popping returns cleanly with the stale Ledger A entry auto-closed!
        await host.container
            .read(profilesProvider.notifier)
            .activate('ledger-b');
        await tester.pumpAndSettle();

        Navigator.of(tester.element(find.byType(TallyModelSettingsScreen)))
            .pop();
        await tester.pumpAndSettle();

        expect(find.byType(NewTransactionScreen), findsNothing);
        expect(find.text('Ledger A Secret Cafe'), findsNothing);
        expect(
          requestsToB.where(
            (r) =>
                r.contains('/api/transactions/preview') ||
                r.endsWith('/api/transactions'),
          ),
          isEmpty,
        );
      },
    );

    testWidgets(
      '15. H2a: delayed simple result arriving after Save & add another is discarded and next entry uses K2',
      (tester) async {
        final backend = _ControllableFakeBackend(ignoreCancel: true);
        backend.inferGate = Completer<String>();

        final h = await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        // Build valid first manual draft.
        await tester.tap(
          find.byKey(const Key('add.category.Expenses:Shopping')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.5')));
        await tester.tap(find.byKey(const Key('add.key.0')));
        await tester.pump();
        await tester.enterText(
          find.byKey(const Key('add.payee')),
          'First Shop',
        );
        await tester.pump();

        // Start in-flight smart-fill parse.
        await tester.scrollUntilVisible(
          find.byKey(const Key('tally.smartFill.input')),
          -200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Corner Cafe 32 CNY WeChat',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pump();
        expect(
          find.byKey(const Key('tally.smartFill.progress')),
          findsOneWidget,
        );

        // Tap Save & add another while inference is still in flight.
        await tester.tap(find.byKey(const Key('add.key.again')));
        await tester.pumpAndSettle();

        expect(backend.cancelCalls, greaterThanOrEqualTo(1));
        final firstKey = h.adapter.requests
            .lastWhere(
              (r) =>
                  r.uri.path.endsWith('/api/transactions') &&
                  r.method == 'POST',
            )
            .headers['Idempotency-Key'];
        expect(firstKey, isNotNull);

        // Now resolve the delayed backend with a simple result -> must be ignored!
        backend.inferGate!.complete(
          jsonEncode({
            'date': '2026-12-26',
            'time': null,
            'flag': '*',
            'payee': 'Stale Late Cafe',
            'narration': 'Should not overwrite',
            'postings': [
              {
                'account': 'Expenses:Food:Coffee',
                'amount': '32.00',
                'currency': 'CNY',
              },
              {
                'account': 'Assets:WeChat',
                'amount': '-32.00',
                'currency': 'CNY',
              },
            ],
            'tags': [],
            'links': [],
            'meta': {},
            'confidence': 'high',
            'suggested_account': null,
            'note': null,
          }),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('tally.prefill.summaryBanner')),
          findsNothing,
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('add.amount'))).data,
          '¥0',
        );
        expect(find.text('Stale Late Cafe'), findsNothing);

        // Dismiss the "Saved" snackbar covering the bottom keypad row.
        ScaffoldMessenger.of(tester.element(find.byType(NewTransactionScreen)))
            .hideCurrentSnackBar();
        await tester.pumpAndSettle();

        // Save second manual entry -> must use a brand new Idempotency-Key K2 != K1.
        await tester.tap(
          find.byKey(const Key('add.category.Expenses:Shopping')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.2')));
        await tester.tap(find.byKey(const Key('add.key.0')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.save')));
        await tester.pumpAndSettle();

        final createKeys = h.adapter.requests
            .where(
              (r) =>
                  r.uri.path.endsWith('/api/transactions') &&
                  r.method == 'POST',
            )
            .map((r) => r.headers['Idempotency-Key'])
            .toList();
        expect(createKeys.length, 2);
        expect(createKeys[1], isNot(equals(createKeys[0])));
      },
    );

    testWidgets(
      '16. H2b: delayed multi-leg result arriving after Save & add another does not push AdvancedEntryScreen or reuse consumed key',
      (tester) async {
        final backend = _ControllableFakeBackend(ignoreCancel: true);
        backend.inferGate = Completer<String>();

        final h = await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        await tester.tap(
          find.byKey(const Key('add.category.Expenses:Shopping')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.4')));
        await tester.tap(find.byKey(const Key('add.key.0')));
        await tester.pump();

        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Split dinner 100 CNY',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pump();

        // Save & add another consumes key K1 and rotates to K2.
        await tester.tap(find.byKey(const Key('add.key.again')));
        await tester.pumpAndSettle();

        // Late multi-leg completion arrives -> must NOT open AdvancedEntryScreen!
        backend.inferGate!.complete(
          jsonEncode({
            'date': '2026-12-26',
            'time': null,
            'flag': '*',
            'payee': 'Late Split',
            'narration': '',
            'postings': [
              {
                'account': 'Expenses:Food:Coffee',
                'amount': '40.00',
                'currency': 'CNY',
              },
              {
                'account': 'Expenses:Food:Dining',
                'amount': '60.00',
                'currency': 'CNY',
              },
              {
                'account': 'Assets:WeChat',
                'amount': '-100.00',
                'currency': 'CNY',
              },
            ],
            'tags': [],
            'links': [],
            'meta': {},
            'confidence': 'high',
            'suggested_account': null,
            'note': null,
          }),
        );
        await tester.pumpAndSettle();

        expect(find.byType(AdvancedEntryScreen), findsNothing);
        expect(find.byType(NewTransactionScreen), findsOneWidget);

        // Dismiss the "Saved" snackbar covering the bottom keypad row.
        ScaffoldMessenger.of(tester.element(find.byType(NewTransactionScreen)))
            .hideCurrentSnackBar();
        await tester.pumpAndSettle();

        // Next save uses K2 != K1.
        await tester.tap(
          find.byKey(const Key('add.category.Expenses:Shopping')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.1')));
        await tester.tap(find.byKey(const Key('add.key.5')));
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.save')));
        await tester.pumpAndSettle();

        final createKeys = h.adapter.requests
            .where(
              (r) =>
                  r.uri.path.endsWith('/api/transactions') &&
                  r.method == 'POST',
            )
            .map((r) => r.headers['Idempotency-Key'])
            .toList();
        expect(createKeys.length, 2);
        expect(createKeys[1], isNot(equals(createKeys[0])));
      },
    );

    testWidgets(
      '17. H2c: delayed multi-leg result arriving after manually opening Advanced does not stack a second AdvancedEntryScreen',
      (tester) async {
        final backend = _ControllableFakeBackend(ignoreCancel: true);
        backend.inferGate = Completer<String>();

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Split 3 ways 90 CNY',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pump();

        // Manually navigate to Advanced while inference is pending.
        await tester.tap(find.byKey(const Key('add.mode.advanced')));
        await tester.pumpAndSettle();
        expect(find.byType(AdvancedEntryScreen), findsOneWidget);

        // Release delayed multi-leg result -> must NOT push a second editor.
        backend.inferGate!.complete(
          jsonEncode({
            'date': '2026-12-26',
            'time': null,
            'flag': '*',
            'payee': 'Stacked Split',
            'narration': '',
            'postings': [
              {
                'account': 'Expenses:Food:Coffee',
                'amount': '30.00',
                'currency': 'CNY',
              },
              {
                'account': 'Expenses:Food:Dining',
                'amount': '60.00',
                'currency': 'CNY',
              },
              {
                'account': 'Assets:WeChat',
                'amount': '-90.00',
                'currency': 'CNY',
              },
            ],
            'tags': [],
            'links': [],
            'meta': {},
            'confidence': 'high',
            'suggested_account': null,
            'note': null,
          }),
        );
        await tester.pumpAndSettle();

        expect(find.byType(AdvancedEntryScreen), findsOneWidget);
        expect(find.text('Stacked Split'), findsNothing);
      },
    );

    testWidgets(
      '18. M1: consecutive prefill Undo preserves prior sentinel + Gate 2 warning, and clear/history edits clear highlights',
      (tester) async {
        final backend = FakeTallyBackend(
          queuedResponses: [
            // Prefill 1: __UNCERTAIN__ + unanchored amount 500.00 (Gate 2 warning)
            jsonEncode({
              'date': '2026-12-26',
              'time': null,
              'flag': '!',
              'payee': 'Mystery Mart',
              'narration': 'Items',
              'postings': [
                {
                  'account': '__UNCERTAIN__',
                  'amount': '500.00',
                  'currency': 'CNY',
                },
                {
                  'account': 'Assets:WeChat',
                  'amount': '-500.00',
                  'currency': 'CNY',
                },
              ],
              'tags': [],
              'links': [],
              'meta': {},
              'confidence': 'low',
              'suggested_account': null,
              'note': null,
            }),
            // Prefill 2: clean expense
            jsonEncode({
              'date': '2026-12-26',
              'time': null,
              'flag': '*',
              'payee': 'Corner Cafe',
              'narration': 'Latte',
              'postings': [
                {
                  'account': 'Expenses:Food:Coffee',
                  'amount': '32.00',
                  'currency': 'CNY',
                },
                {
                  'account': 'Assets:WeChat',
                  'amount': '-32.00',
                  'currency': 'CNY',
                },
              ],
              'tags': [],
              'links': [],
              'meta': {},
              'confidence': 'high',
              'suggested_account': null,
              'note': null,
            }),
          ],
        );

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        // Prefill 1 -> shows both sentinel banner and Gate 2 numeric-anchor warning.
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Mystery Mart via WeChat',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.sentinel.banner')), findsOneWidget);
        expect(
          find.byKey(const Key('tally.warning.numericAnchor')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('tally.amount.warningIcon')),
          findsOneWidget,
        );

        // Prefill 2 -> replaces with clean coffee entry (no sentinel/warning).
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Corner Cafe 32 CNY via WeChat',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.sentinel.banner')), findsNothing);
        expect(find.byKey(const Key('tally.amount.warningIcon')), findsNothing);

        // Undo Prefill 2 -> restores Prefill 1's sentinel AND Gate 2 warning!
        await tester.tap(find.byKey(const Key('tally.prefill.undo')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.sentinel.banner')), findsOneWidget);
        expect(
          find.byKey(const Key('tally.warning.numericAnchor')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('tally.amount.warningIcon')),
          findsOneWidget,
        );

        // Long-pressing backspace (clear amount) clears amount warning & highlight.
        await tester.longPress(find.byKey(const Key('add.key.backspace')));
        await tester.pumpAndSettle();

        expect(
          tester.widget<Text>(find.byKey(const Key('add.amount'))).data,
          '¥0',
        );
        expect(find.byKey(const Key('tally.amount.warningIcon')), findsNothing);
      },
    );

    testWidgets(
      '19. M2: clearKvCache() error during LedgerSessionHost profile switch is caught and falls back to unload()',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final throwingBackend = _ThrowingClearKvBackend();

        const p1 = ServerProfile(
          id: 'p1',
          name: 'Ledger A',
          baseUrl: 'https://a.example.com',
        );
        const p2 = ServerProfile(
          id: 'p2',
          name: 'Ledger B',
          baseUrl: 'https://b.example.com',
        );

        final probeKey = GlobalKey();
        await tester.pumpWidget(
          LedgerSessionHost(
            initialProfiles: const ProfilesState(
              profiles: [p1, p2],
              activeId: 'p1',
            ),
            overrides: [
              sharedPreferencesProvider.overrideWithValue(prefs),
              secretStoreProvider.overrideWithValue(InMemorySecretStore()),
              tallyBackendFactoryProvider.overrideWithValue(
                (_, _) => throwingBackend,
              ),
            ],
            child: MaterialApp(home: SizedBox(key: probeKey)),
          ),
        );
        await tester.pump();

        final containerA = ProviderScope.containerOf(probeKey.currentContext!);
        final runtime = containerA.read(tallyRuntimeProvider);
        await runtime.backend.warmUp('<|im_start|>system\nA<|im_end|>\n');

        // Switch profile -> clearKvCache throws, caught cleanly, falls back to unload()!
        await containerA.read(profilesProvider.notifier).activate('p2');
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(throwingBackend.clearKvCacheCount, 1);
        expect(throwingBackend.unloadCount, 1);
      },
    );

    testWidgets(
      '20. M3: NativeTallyBackend circuit-breaker on contextInit syncs TallyModelManager to unsupported in current session',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final circuitStore = SharedPrefsTallyCircuitBreakerStore(prefs);
        final failingBackend = NativeTallyBackend(
          configProvider: () =>
              const TallyEngineConfig(modelPath: '/tmp/m.gguf'),
          executor: _FailingExecutor(
            const TallyNativeException(
              TallyErrorCode.contextInit,
              'Metal context init failed',
            ),
          ),
          circuitBreakerStore: circuitStore,
        );
        addTearDown(failingBackend.dispose);

        final manager = TallyModelManager(
          prefs: prefs,
          deviceSupportChecker: DefaultTallyDeviceSupportChecker(
            circuitBreakerStore: circuitStore,
          ),
          autoInitialize: false,
        );
        manager.value = _readyState();
        addTearDown(manager.dispose);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sharedPreferencesProvider.overrideWithValue(prefs),
              activeProfileProvider.overrideWithValue(_profile),
              ledgerClockOffsetProvider.overrideWith(
                (ref) async => Duration.zero,
              ),
              pickerAccountsProvider.overrideWith(
                (ref) async => _syntheticAccounts,
              ),
              ledgerOptionsProvider.overrideWith(
                (ref) async =>
                    const LedgerOptions({'operating_currency': 'CNY'}),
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
              tallyModelManagerInstanceProvider.overrideWithValue(manager),
              tallyBackendFactoryProvider.overrideWithValue(
                (_, _) => failingBackend,
              ),
            ],
            child: MaterialApp(
              theme: zhangLightTheme,
              locale: const Locale('en'),
              localizationsDelegates: const [
                AppLocalizations.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              supportedLocales: AppLocalizations.supportedLocales,
              home: const NewTransactionScreen(),
            ),
          ),
        );
        // Post-frame silent warm-up triggers contextInit -> trips circuit breaker
        // -> syncs TallyModelManager to unsupported in the current session!
        await tester.pumpAndSettle();

        expect(failingBackend.isCircuitBroken, isTrue);
        expect(circuitStore.readReason(), 'Metal context init failed');
        expect(manager.value.stage, TallyModelStage.unsupported);
        expect(find.byKey(const Key('tally.smartFill.bar')), findsNothing);
      },
    );

    testWidgets(
      '21. H1b: copy transaction route -> sparkle -> focused model settings has no server switcher and zero cross-ledger leakage',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final manager = _TestTallyModelManager(
          prefs: prefs,
          initialState: _notDownloadedState(),
        );
        addTearDown(manager.dispose);

        const profileA = ServerProfile(
          id: 'ledger-a',
          name: 'Ledger A',
          baseUrl: 'https://ledger-a.example.com',
        );
        const profileB = ServerProfile(
          id: 'ledger-b',
          name: 'Ledger B',
          baseUrl: 'https://ledger-b.example.com',
        );
        final requestsToB = <String>[];
        final adapter = FakeAdapter((options) {
          if (options.uri.host == 'ledger-b.example.com') {
            requestsToB.add('${options.method} ${options.uri.path}');
          }
          if (options.uri.path.endsWith('/api/transactions/preview')) {
            return jsonResponse({
              'data': fixtureData('transaction_preview.json'),
            });
          }
          if (options.uri.path.endsWith('/api/transactions') &&
              options.method == 'POST') {
            return jsonResponse({
              'data': {'id': 'tx-100', 'version': 'v1'},
            });
          }
          return jsonResponse({'data': {}});
        });

        final host = await pumpAppHost(
          tester,
          initial: const ProfilesState(
            profiles: [profileA, profileB],
            activeId: 'ledger-a',
          ),
          retry: zhangRetryPolicy,
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            secretStoreProvider.overrideWithValue(InMemorySecretStore()),
            appVersionProvider.overrideWith((ref) async => '1.1.0 (115)'),
            journalRepositoryProvider.overrideWith((ref) {
              final p = ref.watch(activeProfileProvider) ?? profileA;
              final dio = ZhangApiClient.createDio(p)
                ..httpClientAdapter = adapter;
              return JournalRepository(ZhangApiClient(p, dio: dio));
            }),
            ledgerClockOffsetProvider.overrideWith(
              (ref) async => Duration.zero,
            ),
            pickerAccountsProvider.overrideWith(
              (ref) async => _syntheticAccounts,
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
            tallyModelManagerInstanceProvider.overrideWithValue(manager),
          ],
        );

        // Build a copied transaction prefill just as JournalDetailScreen does.
        final copiedTx = JournalTransaction(
          id: 'tx-copy-1',
          sequence: 1,
          datetime: DateTime(2026, 12, 26, 10),
          payee: 'Copied Ledger A Cafe',
          narration: 'Oat latte',
          postings: [
            JournalPosting(
              account: 'Expenses:Food:Coffee',
              unit: Amount(Decimal.parse('32'), 'CNY'),
              inferredUnit: Amount(Decimal.parse('32'), 'CNY'),
              accountBefore: Amount(Decimal.zero, 'CNY'),
              accountAfter: Amount(Decimal.parse('32'), 'CNY'),
            ),
            JournalPosting(
              account: 'Assets:WeChat',
              unit: Amount(Decimal.parse('-32'), 'CNY'),
              inferredUnit: Amount(Decimal.parse('-32'), 'CNY'),
              accountBefore: Amount(Decimal.parse('500'), 'CNY'),
              accountAfter: Amount(Decimal.parse('468'), 'CNY'),
            ),
          ],
        );
        final tokenA = ProviderScope.containerOf(
          tester.element(find.byType(FloatingActionButton)),
        ).read(ledgerSessionTokenProvider);
        final fit = simpleFitFor(copiedTx, _syntheticAccounts)!;
        final prefill = EntryPrefill.copy(copiedTx, fit, sessionToken: tokenA);

        unawaited(
          host.container
              .read(routerProvider)
              .push(AppRoutes.newTransactionPrefilled, extra: prefill),
        );
        await tester.pumpAndSettle();

        expect(find.byType(NewTransactionScreen), findsOneWidget);
        expect(find.text('Copied Ledger A Cafe'), findsOneWidget);

        // Open sparkle -> model settings: must be focused screen without server switcher.
        await tester.tap(find.byKey(const Key('tally.onboarding.action')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('tally.onboarding.openSettings')),
        );
        await tester.pumpAndSettle();

        expect(find.byType(TallyModelSettingsScreen), findsOneWidget);
        expect(find.byType(TallySettingsSection), findsOneWidget);
        expect(find.byType(SettingsScreen), findsNothing);
        expect(find.byKey(const Key('settings.addServer')), findsNothing);

        // Return to the copied transaction screen cleanly; Ledger B never touched.
        Navigator.of(tester.element(find.byType(TallyModelSettingsScreen)))
            .pop();
        await tester.pumpAndSettle();

        expect(find.byType(NewTransactionScreen), findsOneWidget);
        expect(find.text('Copied Ledger A Cafe'), findsOneWidget);
        expect(requestsToB, isEmpty);
      },
    );

    testWidgets(
      '22. H2: pushing AdvancedEntryScreen with Ledger A token and switching to B before first pump closes route with zero leakage',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final manager = _TestTallyModelManager(
          prefs: prefs,
          initialState: _notDownloadedState(),
        );
        addTearDown(manager.dispose);

        const profileA = ServerProfile(
          id: 'ledger-a',
          name: 'Ledger A',
          baseUrl: 'https://ledger-a.example.com',
        );
        const profileB = ServerProfile(
          id: 'ledger-b',
          name: 'Ledger B',
          baseUrl: 'https://ledger-b.example.com',
        );
        final requestsToB = <String>[];
        final adapter = FakeAdapter((options) {
          if (options.uri.host == 'ledger-b.example.com') {
            requestsToB.add('${options.method} ${options.uri.path}');
          }
          if (options.uri.path.endsWith('/api/info')) {
            return jsonResponse({
              'data': {
                'title': options.uri.host == 'ledger-a.example.com'
                    ? 'Ledger A'
                    : 'Ledger B',
                'version': '0.3.0',
                'buildDate': '2026-10-15',
                'format': 'zhang',
              },
            });
          }
          if (options.uri.path.endsWith('/api/transactions/preview')) {
            return jsonResponse({
              'data': fixtureData('transaction_preview.json'),
            });
          }
          if (options.uri.path.endsWith('/api/transactions') &&
              options.method == 'POST') {
            return jsonResponse({
              'data': {'id': 'tx-100', 'version': 'v1'},
            });
          }
          return jsonResponse({'data': {}});
        });

        final host = await pumpAppHost(
          tester,
          initial: const ProfilesState(
            profiles: [profileA, profileB],
            activeId: 'ledger-a',
          ),
          retry: zhangRetryPolicy,
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            secretStoreProvider.overrideWithValue(InMemorySecretStore()),
            appVersionProvider.overrideWith((ref) async => '1.1.0 (115)'),
            journalRepositoryProvider.overrideWith((ref) {
              final p = ref.watch(activeProfileProvider) ?? profileA;
              final dio = ZhangApiClient.createDio(p)
                ..httpClientAdapter = adapter;
              return JournalRepository(ZhangApiClient(p, dio: dio));
            }),
            ledgerClockOffsetProvider.overrideWith(
              (ref) async => Duration.zero,
            ),
            pickerAccountsProvider.overrideWith(
              (ref) async => _syntheticAccounts,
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
            tallyModelManagerInstanceProvider.overrideWithValue(manager),
          ],
        );

        // Capture Ledger A's session token at push time (as NewTransactionScreen
        // and copyTransaction do).
        final tokenA = ProviderScope.containerOf(
          tester.element(find.byType(FloatingActionButton)),
        ).read(ledgerSessionTokenProvider);
        expect(tokenA.isActive, isTrue);

        final draftA = AdvancedDraft(
          datetime: DateTime(2026, 12, 26, 12),
          payee: 'Ledger A Secret Draft',
          narration: 'Must never show on B',
          postings: const [
            PostingDraft(
              key: 0,
              account: 'Expenses:Food:Coffee',
              amount: '32',
              commodity: 'CNY',
            ),
            PostingDraft(
              key: 1,
              account: 'Assets:WeChat',
              amount: '-32',
              commodity: 'CNY',
            ),
          ],
        );

        // 1. Push via GoRouter, then switch to Ledger B BEFORE pumping the
        // new route's first frame.
        final router = host.container.read(routerProvider);
        unawaited(
          router.push(
            AppRoutes.advancedTransaction,
            extra: AdvancedEntryArgs(draft: draftA, sessionToken: tokenA),
          ),
        );
        await host.container
            .read(profilesProvider.notifier)
            .activate('ledger-b');

        expect(tokenA.isActive, isFalse);
        await tester.pumpAndSettle();

        expect(find.byType(AdvancedEntryScreen), findsNothing);
        expect(find.text('Ledger A Secret Draft'), findsNothing);

        // 2. Also verify direct MaterialPageRoute push carrying the already-
        // revoked tokenA: AdvancedEntryScreen's first build immediately wipes
        // fields and pops itself with zero leakage.
        unawaited(
          Navigator.of(rootNavigatorKey.currentContext!).push<void>(
            MaterialPageRoute(
              builder: (_) => AdvancedEntryScreen(
                args: AdvancedEntryArgs(draft: draftA, sessionToken: tokenA),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(AdvancedEntryScreen), findsNothing);
        expect(find.text('Ledger A Secret Draft'), findsNothing);
        expect(
          requestsToB.where(
            (r) =>
                r.contains('/api/transactions/preview') ||
                r.endsWith('/api/transactions'),
          ),
          isEmpty,
        );
      },
    );

    testWidgets(
      '23. M3: switching to Ledger B while A preview is in flight aborts create so 0 POSTs hit A or B',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final manager = _TestTallyModelManager(
          prefs: prefs,
          initialState: _notDownloadedState(),
        );
        addTearDown(manager.dispose);

        const profileA = ServerProfile(
          id: 'ledger-a',
          name: 'Ledger A',
          baseUrl: 'https://ledger-a.example.com',
        );
        const profileB = ServerProfile(
          id: 'ledger-b',
          name: 'Ledger B',
          baseUrl: 'https://ledger-b.example.com',
        );
        final previewReached = Completer<void>();
        final releasePreview = Completer<void>();
        var createsToA = 0;
        var requestsToB = 0;

        final adapter = FakeAdapter((options) async {
          if (options.uri.host == 'ledger-b.example.com') {
            if (options.uri.path.contains('/api/transactions')) {
              requestsToB++;
            }
            if (options.uri.path.endsWith('/api/info')) {
              return jsonResponse({
                'data': {
                  'title': 'Ledger B',
                  'version': '0.3.0',
                  'buildDate': '2026-10-15',
                  'format': 'zhang',
                },
              });
            }
            return jsonResponse({'data': {}});
          }
          if (options.uri.path.endsWith('/api/info')) {
            return jsonResponse({
              'data': {
                'title': 'Ledger A',
                'version': '0.3.0',
                'buildDate': '2026-10-15',
                'format': 'zhang',
              },
            });
          }
          if (options.uri.path.endsWith('/api/transactions/preview') &&
              options.method == 'POST') {
            if (!previewReached.isCompleted) previewReached.complete();
            await releasePreview.future;
            return jsonResponse({
              'data': fixtureData('transaction_preview.json'),
            });
          }
          if (options.uri.path.endsWith('/api/transactions') &&
              options.method == 'POST') {
            createsToA++;
            return jsonResponse({
              'data': {'id': 'tx-100', 'version': 'v1'},
            });
          }
          return jsonResponse({'data': {}});
        });

        final host = await pumpAppHost(
          tester,
          initial: const ProfilesState(
            profiles: [profileA, profileB],
            activeId: 'ledger-a',
          ),
          retry: zhangRetryPolicy,
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            secretStoreProvider.overrideWithValue(InMemorySecretStore()),
            appVersionProvider.overrideWith((ref) async => '1.1.0 (115)'),
            journalRepositoryProvider.overrideWith((ref) {
              final p = ref.watch(activeProfileProvider) ?? profileA;
              final dio = ZhangApiClient.createDio(p)
                ..httpClientAdapter = adapter;
              return JournalRepository(ZhangApiClient(p, dio: dio));
            }),
            ledgerClockOffsetProvider.overrideWith(
              (ref) async => Duration.zero,
            ),
            pickerAccountsProvider.overrideWith(
              (ref) async => _syntheticAccounts,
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
            tallyModelManagerInstanceProvider.overrideWithValue(manager),
          ],
        );

        await tester.tap(find.byType(FloatingActionButton));
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const Key('add.category.Expenses:Shopping')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.5')));
        await tester.tap(find.byKey(const Key('add.key.0')));
        await tester.pump();

        // Tap Save -> hits Ledger A preview and pauses before create.
        await tester.tap(find.byKey(const Key('add.key.save')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(previewReached.isCompleted, isTrue);

        // Switch to Ledger B while Ledger A's preview is pending.
        await host.container
            .read(profilesProvider.notifier)
            .activate('ledger-b');
        await tester.pump();

        // Release Ledger A's preview -> saveEntry must detect revoked token
        // and abort BEFORE POST /api/transactions!
        releasePreview.complete();
        await tester.pumpAndSettle();

        expect(createsToA, 0);
        expect(requestsToB, 0);
      },
    );

    testWidgets(
      '24. H3: stale Save / Save & add another callback captured before smart-fill completion is rejected; fresh Save sends consistent draft',
      (tester) async {
        final backend = _ControllableFakeBackend(ignoreCancel: true);
        backend.inferGate = Completer<String>();

        final h = await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        // Build valid initial draft (Shopping, 50 CNY).
        await tester.tap(
          find.byKey(const Key('add.category.Expenses:Shopping')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.5')));
        await tester.tap(find.byKey(const Key('add.key.0')));
        await tester.pump();

        // Start in-flight smart-fill that will change currency to USD, amount
        // to 10, and category to Expenses:Food:Coffee.
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Corner Cafe 10 USD',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pump();

        // Capture the Save & Save-and-add-another callbacks rendered for the
        // pre-prefill draft revision (simulating finger down before completion).
        final staleSaveTap = tester
            .widget<InkWell>(
              find.descendant(
                of: find.byKey(const Key('add.key.save')),
                matching: find.byType(InkWell),
              ),
            )
            .onTap!;
        final staleAgainTap = tester
            .widget<InkWell>(
              find.descendant(
                of: find.byKey(const Key('add.key.again')),
                matching: find.byType(InkWell),
              ),
            )
            .onTap!;

        // Complete smart-fill and drain microtasks WITHOUT pumping a rebuild so
        // the captured callbacks still hold the previous frame's revision.
        backend.inferGate!.complete(
          jsonEncode({
            'date': '2026-12-26',
            'time': null,
            'flag': '*',
            'payee': 'Corner Cafe',
            'narration': 'Cold brew',
            'postings': [
              {
                'account': 'Expenses:Food:Coffee',
                'amount': '10.00',
                'currency': 'USD',
              },
              {
                'account': 'Assets:WeChat',
                'amount': '-10.00',
                'currency': 'USD',
              },
            ],
            'tags': [],
            'links': [],
            'meta': {},
            'confidence': 'high',
            'suggested_account': null,
            'note': null,
          }),
        );
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        });

        // Fire the stale callbacks from the pre-prefill frame -> must be ignored!
        staleSaveTap();
        staleAgainTap();
        await tester.pumpAndSettle();

        expect(
          h.adapter.requests.where(
            (r) => r.uri.path.contains('/api/transactions'),
          ),
          isEmpty,
        );

        // After the UI has repainted with the updated USD 10 draft, tapping Save
        // submits the consistent new draft (no old CNY + new 10 mix!).
        await tester.tap(find.byKey(const Key('add.key.save')));
        await tester.pumpAndSettle();

        final createReq = h.adapter.requests.singleWhere(
          (r) => r.uri.path.endsWith('/api/transactions') && r.method == 'POST',
        );
        final body = createReq.data as Map<String, dynamic>;
        final postings = (body['postings'] as List)
            .cast<Map<String, dynamic>>();
        expect(
          postings.any(
            (p) =>
                p['account'] == 'Expenses:Food:Coffee' &&
                Decimal.parse((p['unit'] as Map)['number'] as String) ==
                    Decimal.fromInt(10) &&
                (p['unit'] as Map)['commodity'] == 'USD',
          ),
          isTrue,
        );
        expect(
          postings.every((p) => (p['unit'] as Map)['commodity'] == 'USD'),
          isTrue,
        );
      },
    );

    testWidgets(
      '25. M1 reverse ordering: auto-route to AdvancedEntryScreen blocks simultaneous Save & add another and manual Advanced tap',
      (tester) async {
        final backend = _ControllableFakeBackend(ignoreCancel: true);
        backend.inferGate = Completer<String>();

        final h = await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        // Valid draft so Save & add another is enabled.
        await tester.tap(
          find.byKey(const Key('add.category.Expenses:Shopping')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.5')));
        await tester.tap(find.byKey(const Key('add.key.0')));
        await tester.pump();

        // Start multi-leg smart-fill parse.
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Split dinner 100 CNY',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pump();

        final capturedAgainTap = tester
            .widget<InkWell>(
              find.descendant(
                of: find.byKey(const Key('add.key.again')),
                matching: find.byType(InkWell),
              ),
            )
            .onTap!;
        final modeSegment = tester.widget<SegmentedButton<EntryMode?>>(
          find.byType(SegmentedButton<EntryMode?>),
        );

        // Complete multi-leg inference so auto-route acquires `_openingAdvanced`.
        backend.inferGate!.complete(
          jsonEncode({
            'date': '2026-12-26',
            'time': null,
            'flag': '*',
            'payee': 'Split Bistro',
            'narration': '',
            'postings': [
              {
                'account': 'Expenses:Food:Coffee',
                'amount': '40.00',
                'currency': 'CNY',
              },
              {
                'account': 'Expenses:Food:Dining',
                'amount': '60.00',
                'currency': 'CNY',
              },
              {
                'account': 'Assets:WeChat',
                'amount': '-100.00',
                'currency': 'CNY',
              },
            ],
            'tags': [],
            'links': [],
            'meta': {},
            'confidence': 'high',
            'suggested_account': null,
            'note': null,
          }),
        );
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        });

        // Immediately race with Save & add another AND manual Advanced switch.
        capturedAgainTap();
        modeSegment.onSelectionChanged?.call({null});
        await tester.pumpAndSettle();

        expect(
          find.byType(AdvancedEntryScreen, skipOffstage: false),
          findsOneWidget,
        );
        expect(
          h.adapter.requests.where(
            (r) => r.uri.path.contains('/api/transactions'),
          ),
          isEmpty,
        );
      },
    );

    testWidgets(
      '26. M2: manual edit during identical re-parse cancels and discards late completion without overwriting user amount',
      (tester) async {
        final backend = _ControllableFakeBackend(ignoreCancel: true);
        final payload32 = jsonEncode({
          'date': '2026-12-26',
          'time': null,
          'flag': '*',
          'payee': 'Corner Cafe',
          'narration': 'Latte',
          'postings': [
            {
              'account': 'Expenses:Food:Coffee',
              'amount': '32.00',
              'currency': 'CNY',
            },
            {'account': 'Assets:WeChat', 'amount': '-32.00', 'currency': 'CNY'},
          ],
          'tags': [],
          'links': [],
          'meta': {},
          'confidence': 'high',
          'suggested_account': null,
          'note': null,
        });
        backend.nextOutput = payload32;

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        // First parse prefills ¥32.
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Corner Cafe 32 CNY',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();
        expect(
          tester.widget<Text>(find.byKey(const Key('add.amount'))).data,
          '¥32',
        );

        // Second parse is delayed with the exact same 32 payload.
        backend.inferGate = Completer<String>();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pump();
        expect(
          find.byKey(const Key('tally.smartFill.progress')),
          findsOneWidget,
        );

        // User manually changes amount from 32 -> 35 while inference is running.
        await tester.tap(find.byKey(const Key('add.key.backspace')));
        await tester.tap(find.byKey(const Key('add.key.5')));
        await tester.pump();
        expect(
          tester.widget<Text>(find.byKey(const Key('add.amount'))).data,
          '¥35',
        );

        // Late identical 32 completion arrives -> must be discarded!
        backend.inferGate!.complete(payload32);
        await tester.pumpAndSettle();

        expect(
          tester.widget<Text>(find.byKey(const Key('add.amount'))).data,
          '¥35',
        );
      },
    );

    testWidgets(
      '27. M4: funding account closed during in-flight inference is re-validated on completion and never silently falls back to another account',
      (tester) async {
        final backend = _ControllableFakeBackend();
        backend.inferGate = Completer<String>();

        var liveAccounts = List<Account>.from(_syntheticAccounts);
        final h = await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
          accountsLoader: () async => liveAccounts,
        );
        await tester.pumpAndSettle();

        // Start inference referencing Assets:WeChat while it is still open.
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Coffee 32 CNY with WeChat',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pump();

        // Close Assets:WeChat mid-flight (Assets:Bank:Checking stays open) and
        // reload pickerAccountsProvider (simulating SSE reload).
        liveAccounts = [
          for (final a in _syntheticAccounts)
            if (a.name == 'Assets:WeChat')
              _acc('Assets:WeChat', alias: 'WeChat Pay', open: false)
            else
              a,
        ];
        final container = ProviderScope.containerOf(
          tester.element(find.byType(NewTransactionScreen)),
        );
        container.invalidate(pickerAccountsProvider);
        await container.read(pickerAccountsProvider.future);
        await tester.pump();

        // Complete inference still naming closed Assets:WeChat.
        backend.inferGate!.complete(
          jsonEncode({
            'date': '2026-12-26',
            'time': null,
            'flag': '*',
            'payee': 'Corner Cafe',
            'narration': 'Latte',
            'postings': [
              {
                'account': 'Expenses:Food:Coffee',
                'amount': '32.00',
                'currency': 'CNY',
              },
              {
                'account': 'Assets:WeChat',
                'amount': '-32.00',
                'currency': 'CNY',
              },
            ],
            'tags': [],
            'links': [],
            'meta': {},
            'confidence': 'high',
            'suggested_account': null,
            'note': null,
          }),
        );
        await tester.pumpAndSettle();

        // Must route to AdvancedEntryScreen with unresolved funding leg instead
        // of silently substituting Assets:Bank:Checking!
        expect(find.byType(AdvancedEntryScreen), findsOneWidget);
        final advWidget = tester.widget<AdvancedEntryScreen>(
          find.byType(AdvancedEntryScreen),
        );
        expect(advWidget.args?.draft.postings.length, 2);
        expect(
          advWidget.args?.draft.postings[0].account,
          'Expenses:Food:Coffee',
        );
        expect(advWidget.args?.draft.postings[1].account, isNull);
        expect(
          h.adapter.requests.where(
            (r) => r.uri.path.contains('/api/transactions'),
          ),
          isEmpty,
        );
      },
    );

    test('28. M5: deleting model suspends warmUp/infer/load across the entire unload-to-unlink window and resumes in finally', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'tally_delete_gate_test_',
      );
      addTearDown(() async {
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });

      final modelDir = Directory(
        '${tempDir.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      )..createSync(recursive: true);
      final payload = Uint8List.fromList([
        ...TallyModelRegistry.ggufMagicBytes,
        ...utf8.encode('synthetic-gguf-payload-for-delete-gate-test'),
      ]);
      final digest = sha256.convert(payload).toString();
      final spec = TallyModelSpec(
        id: 'tally-gate-test',
        displayName: 'Tally Gate Test',
        quantization: 'Q4_K_M',
        repo: 'test/model',
        revision: 'v1.0.0',
        fileName: 'tally-gate.gguf',
        expectedBytes: payload.length,
        expectedSha256: digest,
        huggingFaceUrl: 'https://models.example.com/tally-gate.gguf',
        mirrorUrl: 'https://mirror.example.com/tally-gate.gguf',
      );
      final modelFile = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      )..writeAsBytesSync(payload);

      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();

      final unlinkStarted = Completer<void>();
      final releaseUnlink = Completer<void>();

      final manager = TallyModelManager(
        prefs: prefs,
        spec: spec,
        supportDirectoryProvider: () async => tempDir,
        backupExcluder: _FakeBackupExcluder(),
        deviceSupportChecker: _AlwaysSupportedChecker(),
        fileUnlinker: (file) async {
          if (!unlinkStarted.isCompleted) unlinkStarted.complete();
          await releaseUnlink.future;
          await file.delete();
        },
        autoInitialize: false,
      );
      addTearDown(manager.dispose);

      await manager.initialize();
      expect(manager.value.stage, TallyModelStage.ready);

      final executor = _CountingExecutor();
      final backend = NativeTallyBackend(
        configProvider: () => TallyEngineConfig(
          modelPath: modelFile.path,
          nCtx: 2048,
          minAvailableMemoryBytes: 0,
        ),
        executor: executor,
      );
      final runtime = TallyRuntime(
        modelManager: manager,
        backend: backend,
        attachLifecycle: false,
      );
      addTearDown(runtime.dispose);

      // Warm up once so weights are loaded.
      final initialWarm = await backend.warmUp('SYSTEM_PREFIX');
      expect(initialWarm.cancelled, isFalse);
      expect(executor.loadCount, 1);

      // Start deletion: it runs beforeDelete (suspends gate + unloads) then
      // pauses inside fileUnlinker BEFORE the file is removed from disk.
      final deleteFuture = manager.deleteModel();
      await unlinkStarted.future;

      expect(backend.isDeletionSuspended, isTrue);
      expect(executor.unloadCount, greaterThanOrEqualTo(1));

      // Concurrent warmUp & infer during the delete window must be blocked
      // immediately without reopening the model file!
      final blockedWarm = await backend.warmUp('SYSTEM_PREFIX');
      expect(blockedWarm.cancelled, isTrue);
      final blockedInfer = await backend.infer(
        const TallyInferenceRequest(
          prompt: TallyChatMlPrompt(
            systemPrompt: 'SYSTEM',
            userPrompt: 'Coffee 32 CNY',
            systemPrefix: 'SYSTEM_PREFIX',
            userSuffix: 'Coffee 32 CNY',
            systemPrefixHash: 'abc123',
          ),
        ),
      );
      expect(blockedInfer.cancelled, isTrue);
      expect(executor.loadCount, 1);
      expect(executor.inferCount, 0);

      // Release unlink -> delete completes and gate is restored in finally.
      releaseUnlink.complete();
      final deleted = await deleteFuture;
      expect(deleted, isTrue);
      expect(modelFile.existsSync(), isFalse);
      expect(backend.isDeletionSuspended, isFalse);
    });

    testWidgets(
      '29. L3 & L4: error while covered by dialog clears progress indicator, and manual Advanced carries unresolved sentinel notice',
      (tester) async {
        final backend = _ControllableFakeBackend();
        backend.inferGate = Completer<String>();

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        // L3: Start inference, push an AlertDialog overlay on top, then fail
        // inference -> progress indicator must NOT stay stuck when dialog closes.
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Coffee 32 CNY',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pump();
        expect(
          find.byKey(const Key('tally.smartFill.progress')),
          findsOneWidget,
        );

        final ctx = tester.element(find.byType(NewTransactionScreen));
        unawaited(
          showDialog<void>(
            context: ctx,
            builder: (dCtx) => AlertDialog(
              title: const Text('Overlay'),
              actions: [
                TextButton(
                  key: const Key('test.closeOverlay'),
                  onPressed: () => Navigator.of(dCtx).pop(),
                  child: const Text('Close'),
                ),
              ],
            ),
          ),
        );
        // Note: indeterminate LinearProgressIndicator is animating, so pump
        // fixed frames instead of pumpAndSettle while dialog opens.
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        backend.inferGate!.completeError(
          const TallyNativeException(
            TallyErrorCode.decode,
            'Simulated failure behind dialog',
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('test.closeOverlay')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('tally.smartFill.progress')), findsNothing);

        // L4: Trigger __UNCERTAIN__ sentinel notice, then manually tap Advanced
        // segment -> AdvancedEntryScreen must carry and display the notice!
        backend.inferGate = null;
        backend.nextOutput = jsonEncode({
          'date': '2026-12-26',
          'time': null,
          'flag': '!',
          'payee': 'Ambiguous Store',
          'narration': 'Misc',
          'postings': [
            {'account': '__UNCERTAIN__', 'amount': '45.00', 'currency': 'CNY'},
            {'account': 'Assets:WeChat', 'amount': '-45.00', 'currency': 'CNY'},
          ],
          'tags': [],
          'links': [],
          'meta': {},
          'confidence': 'low',
          'suggested_account': null,
          'note': null,
        });

        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('tally.sentinel.banner')), findsOneWidget);

        await tester.tap(find.text('Advanced'));
        await tester.pumpAndSettle();

        expect(find.byType(AdvancedEntryScreen), findsOneWidget);
        expect(find.byKey(const Key('tally.sentinel.banner')), findsOneWidget);
      },
    );

    testWidgets(
      '30. H2: simple copy & edit pre-first-frame ledger switch and missing sessionToken show zero A fields and send 0 requests to B',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final manager = _TestTallyModelManager(
          prefs: prefs,
          initialState: _notDownloadedState(),
        );
        addTearDown(manager.dispose);

        const profileA = ServerProfile(
          id: 'ledger-a',
          name: 'Ledger A',
          baseUrl: 'https://ledger-a.example.com',
        );
        const profileB = ServerProfile(
          id: 'ledger-b',
          name: 'Ledger B',
          baseUrl: 'https://ledger-b.example.com',
        );
        final requestsToB = <String>[];
        final adapter = FakeAdapter((options) {
          if (options.uri.host == 'ledger-b.example.com') {
            requestsToB.add('${options.method} ${options.uri.path}');
          }
          if (options.uri.path.endsWith('/api/info')) {
            return jsonResponse({
              'data': {
                'title': options.uri.host == 'ledger-a.example.com'
                    ? 'Ledger A'
                    : 'Ledger B',
                'version': '0.3.0',
                'buildDate': '2026-10-15',
                'format': 'zhang',
              },
            });
          }
          if (options.uri.path.endsWith('/api/transactions/preview')) {
            return jsonResponse({
              'data': fixtureData('transaction_preview.json'),
            });
          }
          if (options.uri.path.contains('/api/transactions') &&
              (options.method == 'POST' || options.method == 'PUT')) {
            return jsonResponse({
              'data': {'id': 'tx-100', 'version': 'v1'},
            });
          }
          return jsonResponse({'data': {}});
        });

        final host = await pumpAppHost(
          tester,
          initial: const ProfilesState(
            profiles: [profileA, profileB],
            activeId: 'ledger-a',
          ),
          retry: zhangRetryPolicy,
          overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            secretStoreProvider.overrideWithValue(InMemorySecretStore()),
            appVersionProvider.overrideWith((ref) async => '1.1.0 (115)'),
            journalRepositoryProvider.overrideWith((ref) {
              final p = ref.watch(activeProfileProvider) ?? profileA;
              final dio = ZhangApiClient.createDio(p)
                ..httpClientAdapter = adapter;
              return JournalRepository(ZhangApiClient(p, dio: dio));
            }),
            ledgerClockOffsetProvider.overrideWith(
              (ref) async => Duration.zero,
            ),
            pickerAccountsProvider.overrideWith(
              (ref) async => _syntheticAccounts,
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
            tallyModelManagerInstanceProvider.overrideWithValue(manager),
          ],
        );

        final txA = JournalTransaction(
          id: 'tx-ledger-a-1',
          sequence: 1,
          datetime: DateTime(2026, 12, 26, 10),
          payee: 'Secret Ledger A Bakery',
          narration: 'Croissant',
          version: 'v-a1',
          postings: [
            JournalPosting(
              account: 'Expenses:Food:Coffee',
              unit: Amount(Decimal.parse('32'), 'CNY'),
              inferredUnit: Amount(Decimal.parse('32'), 'CNY'),
              accountBefore: Amount(Decimal.zero, 'CNY'),
              accountAfter: Amount(Decimal.parse('32'), 'CNY'),
            ),
            JournalPosting(
              account: 'Assets:WeChat',
              unit: Amount(Decimal.parse('-32'), 'CNY'),
              inferredUnit: Amount(Decimal.parse('-32'), 'CNY'),
              accountBefore: Amount(Decimal.parse('500'), 'CNY'),
              accountAfter: Amount(Decimal.parse('468'), 'CNY'),
            ),
          ],
        );
        final fitA = simpleFitFor(txA, _syntheticAccounts)!;

        // 1. Simple copy: push under Ledger A, then switch to Ledger B BEFORE
        // the first pump.
        final tokenA = ProviderScope.containerOf(
          tester.element(find.byType(FloatingActionButton)),
        ).read(ledgerSessionTokenProvider);
        final router = host.container.read(routerProvider);
        unawaited(
          router.push(
            AppRoutes.newTransactionPrefilled,
            extra: EntryPrefill.copy(txA, fitA, sessionToken: tokenA),
          ),
        );
        await host.container
            .read(profilesProvider.notifier)
            .activate('ledger-b');
        expect(tokenA.isActive, isFalse);
        await tester.pumpAndSettle();

        expect(find.byType(NewTransactionScreen), findsNothing);
        expect(find.text('Secret Ledger A Bakery'), findsNothing);

        // 2. Simple edit via GoRouter AND direct MaterialPageRoute with revoked
        // tokenA: must reject immediately without rendering A's fields.
        unawaited(
          router.push(
            AppRoutes.newTransactionPrefilled,
            extra: EntryPrefill.edit(
              EditTarget(txA),
              fitA,
              sessionToken: tokenA,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(NewTransactionScreen), findsNothing);
        expect(find.text('Secret Ledger A Bakery'), findsNothing);

        unawaited(
          Navigator.of(rootNavigatorKey.currentContext!).push<void>(
            MaterialPageRoute(
              builder: (_) => NewTransactionScreen(
                prefill: EntryPrefill.edit(
                  EditTarget(txA),
                  fitA,
                  sessionToken: tokenA,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(NewTransactionScreen), findsNothing);
        expect(find.text('Secret Ledger A Bakery'), findsNothing);

        // 3. Missing sessionToken on both simple prefill and advanced args:
        // rejected before displaying any carried fields.
        unawaited(
          Navigator.of(rootNavigatorKey.currentContext!).push<void>(
            MaterialPageRoute(
              builder: (_) =>
                  NewTransactionScreen(prefill: EntryPrefill.copy(txA, fitA)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(NewTransactionScreen), findsNothing);
        expect(find.text('Secret Ledger A Bakery'), findsNothing);

        unawaited(
          Navigator.of(rootNavigatorKey.currentContext!).push<void>(
            MaterialPageRoute(
              builder: (_) =>
                  AdvancedEntryScreen(args: AdvancedEntryArgs.copy(txA)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AdvancedEntryScreen), findsNothing);
        expect(find.text('Secret Ledger A Bakery'), findsNothing);

        expect(
          requestsToB.where((r) => r.contains('/api/transactions')),
          isEmpty,
        );
      },
    );

    testWidgets(
      '31. H3-Advanced: stale manual Advanced callback captured before simple smart-fill completion is rejected and never creates a mixed draft',
      (tester) async {
        final backend = _ControllableFakeBackend(ignoreCancel: true);
        backend.inferGate = Completer<String>();

        await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
        );

        // Build initial manual draft (Shopping, 50 CNY).
        await tester.tap(
          find.byKey(const Key('add.category.Expenses:Shopping')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('add.key.5')));
        await tester.tap(find.byKey(const Key('add.key.0')));
        await tester.pump();

        // Start in-flight smart-fill returning Coffee 10 USD.
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Corner Cafe 10 USD',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pump();

        // Capture pre-prefill manual Advanced callback (bound to old revision).
        final staleModeBar = tester.widget<SegmentedButton<EntryMode?>>(
          find.byType(SegmentedButton<EntryMode?>),
        );
        final staleOnSelectionChanged = staleModeBar.onSelectionChanged!;

        // Complete smart-fill and drain microtasks WITHOUT pumping a rebuild so
        // the captured callback still holds old `r` (Shopping, CNY) while
        // `_form` now holds new (Coffee, 10, USD).
        backend.inferGate!.complete(
          jsonEncode({
            'date': '2026-12-26',
            'time': null,
            'flag': '*',
            'payee': 'Corner Cafe',
            'narration': 'Cold brew',
            'postings': [
              {
                'account': 'Expenses:Food:Coffee',
                'amount': '10.00',
                'currency': 'USD',
              },
              {
                'account': 'Assets:WeChat',
                'amount': '-10.00',
                'currency': 'USD',
              },
            ],
            'tags': [],
            'links': [],
            'meta': {},
            'confidence': 'high',
            'suggested_account': null,
            'note': null,
          }),
        );
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        });

        // Trigger stale manual Advanced callback -> MUST be rejected!
        staleOnSelectionChanged({null});
        await tester.pumpAndSettle();

        expect(find.byType(AdvancedEntryScreen), findsNothing);
        expect(find.byType(NewTransactionScreen), findsOneWidget);

        // Once repainted with the fresh revision, tapping Advanced opens a
        // consistent Coffee 10 USD draft (no Shopping / CNY mix).
        await tester.tap(find.text('Advanced'));
        await tester.pumpAndSettle();

        expect(find.byType(AdvancedEntryScreen), findsOneWidget);
        final adv = tester.widget<AdvancedEntryScreen>(
          find.byType(AdvancedEntryScreen),
        );
        final postings = adv.args!.draft.postings;
        expect(
          postings.any(
            (p) =>
                p.account == 'Expenses:Food:Coffee' &&
                p.commodity == 'USD' &&
                Decimal.parse(p.amount) == Decimal.fromInt(10),
          ),
          isTrue,
        );
        expect(postings.every((p) => p.commodity == 'USD'), isTrue);
      },
    );

    testWidgets(
      '32. M4 reverse ordering: inference completing while SSE account refresh is in flight waits for fresh accounts, and closed explicit funding never falls back to default Y',
      (tester) async {
        final backend = _ControllableFakeBackend();
        backend.inferGate = Completer<String>();

        Completer<List<Account>>? accountsRefreshGate;
        final h = await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
          accountsLoader: () {
            final gate = accountsRefreshGate;
            if (gate != null) return gate.future;
            return Future.value(_syntheticAccounts);
          },
        );
        await tester.pumpAndSettle();

        // Start inference referencing Assets:WeChat while it is open.
        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Coffee 32 CNY with WeChat',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pump();

        // Trigger an SSE-style account refresh that is STILL IN FLIGHT (so
        // Riverpod `.value` still holds the stale list with Assets:WeChat open).
        accountsRefreshGate = Completer<List<Account>>();
        final container = ProviderScope.containerOf(
          tester.element(find.byType(NewTransactionScreen)),
        );
        container.invalidate(pickerAccountsProvider);
        await tester.pump();

        // Reverse ordering: inference finishes BEFORE the account refresh!
        backend.inferGate!.complete(
          jsonEncode({
            'date': '2026-12-26',
            'time': null,
            'flag': '*',
            'payee': 'Corner Cafe',
            'narration': 'Latte',
            'postings': [
              {
                'account': 'Expenses:Food:Coffee',
                'amount': '32.00',
                'currency': 'CNY',
              },
              {
                'account': 'Assets:WeChat',
                'amount': '-32.00',
                'currency': 'CNY',
              },
            ],
            'tags': [],
            'links': [],
            'meta': {},
            'confidence': 'high',
            'suggested_account': null,
            'note': null,
          }),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));

        // Must still be waiting for the in-flight account refresh rather than
        // prefilling from the stale cached open list.
        expect(
          find.byKey(const Key('tally.prefill.summaryBanner')),
          findsNothing,
        );
        expect(find.byType(AdvancedEntryScreen), findsNothing);

        // Now complete the account refresh closing Assets:WeChat (keeping
        // Assets:Bank:Checking open).
        accountsRefreshGate.complete([
          for (final a in _syntheticAccounts)
            if (a.name == 'Assets:WeChat')
              _acc('Assets:WeChat', alias: 'WeChat Pay', open: false)
            else
              a,
        ]);
        await tester.pumpAndSettle();

        // Must route to AdvancedEntryScreen with unresolved funding leg instead
        // of silently substituting Assets:Bank:Checking!
        expect(find.byType(AdvancedEntryScreen), findsOneWidget);
        final adv = tester.widget<AdvancedEntryScreen>(
          find.byType(AdvancedEntryScreen),
        );
        expect(adv.args?.draft.postings.length, 2);
        expect(adv.args?.draft.postings[0].account, 'Expenses:Food:Coffee');
        expect(adv.args?.draft.postings[1].account, isNull);
        expect(
          h.adapter.requests.where(
            (r) => r.uri.path.contains('/api/transactions'),
          ),
          isEmpty,
        );

        // Also assert directly that `resolveFunding` forbids default fallback
        // whenever an explicitly chosen funding account becomes closed.
        final explicitClosedForm = const EntryForm().withFunding(
          'Assets:WeChat',
        );
        expect(
          resolveFunding(
            explicitClosedForm,
            isOpen: (a) => a == 'Assets:Bank:Checking',
            index: SuggestionIndex.empty,
            openAccounts: const ['Assets:Bank:Checking'],
          ),
          isNull,
        );
      },
    );

    testWidgets(
      '33. M4 transfer: two-leg transfer with one closed account routes to AdvancedDraft with closed leg account null',
      (tester) async {
        final backend = FakeTallyBackend(
          queuedResponses: [
            jsonEncode({
              'date': '2026-12-26',
              'time': null,
              'flag': '*',
              'payee': 'Self Transfer',
              'narration': 'Top up closed card',
              'postings': [
                {
                  'account': 'Assets:WeChat',
                  'amount': '-500.00',
                  'currency': 'CNY',
                },
                {
                  'account': 'Assets:Bank:Closed',
                  'amount': '500.00',
                  'currency': 'CNY',
                },
              ],
              'tags': [],
              'links': [],
              'meta': {},
              'confidence': 'high',
              'suggested_account': null,
              'note': null,
            }),
          ],
        );

        final accountsWithClosedBank = <Account>[
          ..._syntheticAccounts,
          _acc('Assets:Bank:Closed', alias: 'Old Bank', open: false),
        ];

        final h = await _pumpEntryScreen(
          tester,
          modelState: _readyState(),
          backend: backend,
          accountsLoader: () async => accountsWithClosedBank,
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('tally.smartFill.input')),
          'Transfer 500 CNY from WeChat to Old Bank',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('tally.smartFill.submit')));
        await tester.pumpAndSettle();

        // Must route to AdvancedEntryScreen rather than misclassifying the
        // transfer as an Expense with a missing category!
        expect(find.byType(AdvancedEntryScreen), findsOneWidget);
        final adv = tester.widget<AdvancedEntryScreen>(
          find.byType(AdvancedEntryScreen),
        );
        expect(adv.args?.draft.postings.length, 2);
        expect(adv.args?.draft.postings[0].account, 'Assets:WeChat');
        expect(adv.args?.draft.postings[1].account, isNull);
        expect(
          h.adapter.requests.where(
            (r) => r.uri.path.contains('/api/transactions'),
          ),
          isEmpty,
        );
      },
    );

    test('34. M5: runtime constructed mid-delete, during replacement, or during failed cleanup synchronously inherits suspension gate with 0 executor calls and restores in finally', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'tally_late_runtime_gate_test_',
      );
      addTearDown(() async {
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });

      final modelDir = Directory(
        '${tempDir.path}${Platform.pathSeparator}${TallyModelRegistry.relativeModelDir}',
      )..createSync(recursive: true);
      final payload = Uint8List.fromList([
        ...TallyModelRegistry.ggufMagicBytes,
        ...utf8.encode('synthetic-gguf-payload-for-late-runtime-gate-test'),
      ]);
      final digest = sha256.convert(payload).toString();
      final spec = TallyModelSpec(
        id: 'tally-late-gate-test',
        displayName: 'Tally Late Gate Test',
        quantization: 'Q4_K_M',
        repo: 'test/model',
        revision: 'v1.0.0',
        fileName: 'tally-late-gate.gguf',
        expectedBytes: payload.length,
        expectedSha256: digest,
        huggingFaceUrl: 'https://models.example.com/tally-late-gate.gguf',
        mirrorUrl: 'https://mirror.example.com/tally-late-gate.gguf',
      );
      final modelFile = File(
        '${modelDir.path}${Platform.pathSeparator}${spec.fileName}',
      )..writeAsBytesSync(payload);

      // --- Subcase A: Cold-start delete, runtime constructed AFTER unlinkStarted ---
      SharedPreferences.setMockInitialValues({});
      final prefsA = await SharedPreferences.getInstance();
      final unlinkStartedA = Completer<void>();
      final releaseUnlinkA = Completer<void>();

      final managerA = TallyModelManager(
        prefs: prefsA,
        spec: spec,
        supportDirectoryProvider: () async => tempDir,
        backupExcluder: _FakeBackupExcluder(),
        deviceSupportChecker: _AlwaysSupportedChecker(),
        fileUnlinker: (file) async {
          if (!unlinkStartedA.isCompleted) unlinkStartedA.complete();
          await releaseUnlinkA.future;
          await file.delete();
        },
        autoInitialize: false,
      );
      addTearDown(managerA.dispose);

      await managerA.initialize();
      expect(managerA.value.stage, TallyModelStage.ready);

      // Start deleteModel BEFORE any TallyRuntime exists!
      final deleteFutureA = managerA.deleteModel();
      await unlinkStartedA.future;
      expect(managerA.isModelAccessSuspended, isTrue);

      // Construct TallyRuntime AFTER deletion is already paused at unlink.
      final executorA = _CountingExecutor();
      final backendA = NativeTallyBackend(
        configProvider: () => TallyEngineConfig(
          modelPath: modelFile.path,
          nCtx: 2048,
          minAvailableMemoryBytes: 0,
        ),
        executor: executorA,
      );
      final runtimeA = TallyRuntime(
        modelManager: managerA,
        backend: backendA,
        attachLifecycle: false,
      );
      addTearDown(runtimeA.dispose);

      expect(backendA.isDeletionSuspended, isTrue);
      await expectLater(
        backendA.ensureLoaded(),
        throwsA(
          isA<TallyNativeException>().having(
            (e) => e.code,
            'code',
            TallyErrorCode.cancelled,
          ),
        ),
      );
      expect((await backendA.warmUp('SYS')).cancelled, isTrue);
      expect(
        (await backendA.infer(
          const TallyInferenceRequest(
            prompt: TallyChatMlPrompt(
              systemPrompt: 'SYS',
              userPrompt: 'Coffee 32 CNY',
              systemPrefix: 'SYS',
              userSuffix: 'Coffee 32 CNY',
              systemPrefixHash: 'h1',
            ),
          ),
        )).cancelled,
        isTrue,
      );
      expect(executorA.loadCount, 0);
      expect(executorA.setPrefixCount, 0);
      expect(executorA.inferCount, 0);

      // Release unlink -> final state published, THEN gate restored!
      releaseUnlinkA.complete();
      expect(await deleteFutureA, isTrue);
      expect(managerA.value.stage, TallyModelStage.notDownloaded);
      expect(managerA.isModelAccessSuspended, isFalse);
      expect(backendA.isDeletionSuspended, isFalse);

      // --- Subcase B: Failed unlink cleanup restores gate in finally ---
      modelFile.writeAsBytesSync(payload);
      final unlinkStartedB = Completer<void>();
      final releaseFailB = Completer<void>();
      final managerB = TallyModelManager(
        prefs: prefsA,
        spec: spec,
        supportDirectoryProvider: () async => tempDir,
        backupExcluder: _FakeBackupExcluder(),
        deviceSupportChecker: _AlwaysSupportedChecker(),
        fileUnlinker: (file) async {
          if (!unlinkStartedB.isCompleted) unlinkStartedB.complete();
          await releaseFailB.future;
          throw const FileSystemException('simulated permission denied');
        },
        autoInitialize: false,
      );
      addTearDown(managerB.dispose);

      await managerB.initialize();
      expect(managerB.value.stage, TallyModelStage.ready);

      final deleteFutureB = managerB.deleteModel();
      await unlinkStartedB.future;
      expect(managerB.isModelAccessSuspended, isTrue);

      final executorB = _CountingExecutor();
      final backendB = NativeTallyBackend(
        configProvider: () => TallyEngineConfig(
          modelPath: modelFile.path,
          nCtx: 2048,
          minAvailableMemoryBytes: 0,
        ),
        executor: executorB,
      );
      final runtimeB = TallyRuntime(
        modelManager: managerB,
        backend: backendB,
        attachLifecycle: false,
      );
      addTearDown(runtimeB.dispose);
      expect(backendB.isDeletionSuspended, isTrue);
      expect((await backendB.warmUp('SYS')).cancelled, isTrue);
      expect(executorB.loadCount, 0);

      releaseFailB.complete();
      expect(await deleteFutureB, isFalse);
      expect(managerB.value.stage, TallyModelStage.error);
      expect(managerB.isModelAccessSuspended, isFalse);
      expect(backendB.isDeletionSuspended, isFalse);

      // --- Subcase C: Local import replacing an existing model suspends late runtime ---
      final sourceFile = File(
        '${tempDir.path}${Platform.pathSeparator}replacement-source.gguf',
      )..writeAsBytesSync(payload);
      final replacePaused = Completer<void>();
      final releaseReplace = Completer<void>();

      final managerC = TallyModelManager(
        prefs: prefsA,
        spec: spec,
        supportDirectoryProvider: () async => tempDir,
        filePicker: _StaticFilePicker(
          TallyPickedFile(
            path: sourceFile.path,
            displayName: 'replacement-source.gguf',
          ),
        ),
        backupExcluder: _FakeBackupExcluder(),
        deviceSupportChecker: _AlwaysSupportedChecker(),
        onBeforeDeleteModel: () async {
          if (!replacePaused.isCompleted) replacePaused.complete();
          await releaseReplace.future;
        },
        autoInitialize: false,
      );
      addTearDown(managerC.dispose);

      await managerC.initialize();
      expect(managerC.value.stage, TallyModelStage.ready);

      final importFuture = managerC.importLocalFile();
      await replacePaused.future;
      expect(managerC.isModelAccessSuspended, isTrue);

      final executorC = _CountingExecutor();
      final backendC = NativeTallyBackend(
        configProvider: () => TallyEngineConfig(
          modelPath: modelFile.path,
          nCtx: 2048,
          minAvailableMemoryBytes: 0,
        ),
        executor: executorC,
      );
      final runtimeC = TallyRuntime(
        modelManager: managerC,
        backend: backendC,
        attachLifecycle: false,
      );
      addTearDown(runtimeC.dispose);

      expect(backendC.isDeletionSuspended, isTrue);
      await expectLater(
        backendC.ensureLoaded(),
        throwsA(
          isA<TallyNativeException>().having(
            (e) => e.code,
            'code',
            TallyErrorCode.cancelled,
          ),
        ),
      );
      expect((await backendC.warmUp('SYS')).cancelled, isTrue);
      expect(executorC.loadCount, 0);

      releaseReplace.complete();
      await importFuture;
      expect(managerC.value.stage, TallyModelStage.ready);
      expect(managerC.isModelAccessSuspended, isFalse);
      expect(backendC.isDeletionSuspended, isFalse);
    });
  });
}
