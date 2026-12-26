import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zhang_app/core/theme/app_theme.dart';
import 'package:zhang_app/data/profiles/profile_providers.dart';
import 'package:zhang_app/data/profiles/profile_repository.dart';
import 'package:zhang_app/data/profiles/secret_store.dart';
import 'package:zhang_app/data/profiles/server_profile.dart';
import 'package:zhang_app/features/settings/settings_screen.dart';
import 'package:zhang_app/features/tally/tally_model_manager.dart';
import 'package:zhang_app/features/tally/tally_model_registry.dart';
import 'package:zhang_app/l10n/l10n.dart';
import 'package:zhang_app/ledger_session.dart';

class _TestTallyModelManager extends TallyModelManager {
  _TestTallyModelManager({
    required super.prefs,
    super.prefsStore,
    required TallyModelState initialState,
    this.onStartDownload,
    this.onPause,
    this.onCancel,
    this.onImport,
    this.onDelete,
    this.deleteSucceeds = true,
  }) : super(autoInitialize: false) {
    value = initialState;
  }

  final VoidCallback? onStartDownload;
  final VoidCallback? onPause;
  final VoidCallback? onCancel;
  final VoidCallback? onImport;
  final VoidCallback? onDelete;
  final bool deleteSucceeds;

  void setTestState(TallyModelState next) => value = next;

  @override
  Future<void> initialize({bool force = false}) async {}

  @override
  Future<void> startDownload() async {
    onStartDownload?.call();
  }

  @override
  Future<void> resumeDownload() async {
    onStartDownload?.call();
  }

  @override
  Future<void> pause() async {
    onPause?.call();
  }

  @override
  Future<void> cancelAndDiscard() async {
    onCancel?.call();
  }

  @override
  Future<void> importLocalFile() async {
    onImport?.call();
  }

  @override
  Future<bool> deleteModel() async {
    onDelete?.call();
    if (!deleteSucceeds) {
      value = value.copyWith(
        stage: TallyModelStage.error,
        errorKind: TallyModelErrorKind.storageError,
      );
      return false;
    }
    value = value.copyWith(
      stage: TallyModelStage.notDownloaded,
      downloadedBytes: 0,
      installedFilePath: null,
      preferences: value.preferences.copyWith(installedSource: null),
    );
    return true;
  }
}

const _sampleProfile = ServerProfile(
  id: 'ledger-home',
  name: 'Home Ledger',
  baseUrl: 'https://ledger.example.com',
);

Future<_TestTallyModelManager> _pumpSettings(
  WidgetTester tester, {
  required TallyModelState initialState,
  Locale locale = const Locale('en'),
  ThemeData? theme,
  TallyModelPreferencesStore Function(SharedPreferences prefs)?
  prefsStoreBuilder,
  VoidCallback? onStartDownload,
  VoidCallback? onPause,
  VoidCallback? onCancel,
  VoidCallback? onImport,
  VoidCallback? onDelete,
  bool deleteSucceeds = true,
}) async {
  tester.view.physicalSize = const Size(780, 1688);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.reset);

  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final manager = _TestTallyModelManager(
    prefs: prefs,
    prefsStore: prefsStoreBuilder?.call(prefs),
    initialState: initialState,
    onStartDownload: onStartDownload,
    onPause: onPause,
    onCancel: onCancel,
    onImport: onImport,
    onDelete: onDelete,
    deleteSucceeds: deleteSucceeds,
  );
  addTearDown(manager.dispose);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        secretStoreProvider.overrideWithValue(InMemorySecretStore()),
        initialProfilesStateProvider.overrideWithValue(
          const ProfilesState(
            profiles: [_sampleProfile],
            activeId: 'ledger-home',
          ),
        ),
        appVersionProvider.overrideWith((ref) async => '1.1.0 (115)'),
        tallyModelManagerInstanceProvider.overrideWithValue(manager),
      ],
      child: MaterialApp(
        theme: theme ?? zhangLightTheme,
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const SettingsScreen(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return manager;
}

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

  group('SettingsScreen On-device AI section', () {
    testWidgets(
      'renders notDownloaded state, source selector, and strict custom URL validation',
      (tester) async {
        var downloadCalls = 0;
        var importCalls = 0;

        await _pumpSettings(
          tester,
          initialState: TallyModelState(
            spec: TallyModelRegistry.defaultModel,
            stage: TallyModelStage.notDownloaded,
            preferences: const TallyModelPreferences(),
          ),
          onStartDownload: () => downloadCalls++,
          onImport: () => importCalls++,
        );

        expect(find.byKey(const Key('settings.tally.section')), findsOneWidget);
        expect(find.text('On-device AI'), findsOneWidget);
        expect(find.text('Tally-1 0.6B'), findsOneWidget);
        expect(find.text('v1.0.0 · 271.5 MB · 100% offline'), findsOneWidget);
        expect(find.text('Not downloaded'), findsOneWidget);

        // Switch to Custom source and validate malformed URLs before download.
        await tester.tap(find.text('Custom'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('settings.tally.customUrlField')),
          findsOneWidget,
        );

        // Empty URL rejected when tapping Download.
        await tester.tap(
          find.byKey(const Key('settings.tally.downloadButton')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Enter a model download URL.'), findsOneWidget);
        expect(downloadCalls, 0);

        // Non-HTTP(S) scheme rejected.
        await tester.enterText(
          find.byKey(const Key('settings.tally.customUrlField')),
          'file:///tmp/model.gguf',
        );
        await tester.pumpAndSettle();
        expect(
          find.text('Only http:// and https:// URLs are supported.'),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const Key('settings.tally.downloadButton')),
        );
        await tester.pumpAndSettle();
        expect(downloadCalls, 0);

        // Valid HTTPS URL passes and triggers download.
        await tester.enterText(
          find.byKey(const Key('settings.tally.customUrlField')),
          'https://cdn.example.com/tally.gguf',
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('settings.tally.downloadButton')),
        );
        await tester.pumpAndSettle();
        expect(downloadCalls, 1);

        // Import button triggers local GGUF import.
        await tester.tap(find.byKey(const Key('settings.tally.importButton')));
        await tester.pumpAndSettle();
        expect(importCalls, 1);
      },
    );

    testWidgets(
      'renders downloading, paused, and verifying states with controls',
      (tester) async {
        var pauseCalls = 0;
        var resumeCalls = 0;
        var cancelCalls = 0;

        final manager = await _pumpSettings(
          tester,
          initialState: TallyModelState(
            spec: TallyModelRegistry.defaultModel,
            stage: TallyModelStage.downloading,
            preferences: const TallyModelPreferences(),
            downloadedBytes: 119537664, // ~114.0 MB (42%)
            bytesPerSecond: 4.8 * 1024 * 1024,
          ),
          onPause: () => pauseCalls++,
          onStartDownload: () => resumeCalls++,
          onCancel: () => cancelCalls++,
        );

        expect(
          find.byKey(const Key('settings.tally.progressBar')),
          findsOneWidget,
        );
        expect(find.text('Downloading'), findsOneWidget);
        expect(find.text('42% · 114.0 MB / 271.5 MB'), findsOneWidget);
        expect(find.text('4.8 MB/s'), findsOneWidget);

        await tester.tap(find.byKey(const Key('settings.tally.pauseButton')));
        await tester.pumpAndSettle();
        expect(pauseCalls, 1);

        // Transition to paused state.
        manager.setTestState(
          manager.state.copyWith(
            stage: TallyModelStage.paused,
            bytesPerSecond: 0.0,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('settings.tally.resumeButton')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('settings.tally.resumeButton')));
        await tester.pumpAndSettle();
        expect(resumeCalls, 1);

        await tester.tap(find.byKey(const Key('settings.tally.cancelButton')));
        await tester.pumpAndSettle();
        expect(cancelCalls, 1);

        // Transition to verifying state.
        manager.setTestState(
          manager.state.copyWith(
            stage: TallyModelStage.verifying,
            downloadedBytes: TallyModelRegistry.defaultModel.expectedBytes,
          ),
        );
        await tester.pump();
        expect(
          find.byKey(const Key('settings.tally.verifyingBar')),
          findsOneWidget,
        );
        expect(find.text('Verifying SHA-256 checksum…'), findsOneWidget);
      },
    );

    testWidgets(
      'renders ready state, toggles switch, and requires delete confirmation dialog',
      (tester) async {
        var deleteCalls = 0;

        final manager = await _pumpSettings(
          tester,
          initialState: TallyModelState(
            spec: TallyModelRegistry.defaultModel,
            stage: TallyModelStage.ready,
            preferences: const TallyModelPreferences(
              enabled: true,
              installedSource: TallyInstalledSource.mirror,
            ),
            downloadedBytes: TallyModelRegistry.defaultModel.expectedBytes,
            installedFilePath: '/tmp/tally-1-0.6b-v1.0.0-Q4_K_M.gguf',
          ),
          onDelete: () => deleteCalls++,
        );

        expect(find.text('Ready'), findsOneWidget);
        expect(find.text('Source: Mirror · 271.5 MB'), findsOneWidget);

        // Toggle smart-fill switch off and confirm state updates.
        await tester.tap(find.byKey(const Key('settings.tally.enableSwitch')));
        await tester.pumpAndSettle();
        expect(manager.state.preferences.enabled, isFalse);

        // Tap Delete -> Cancel dialog -> model stays intact.
        await tester.tap(find.byKey(const Key('settings.tally.deleteButton')));
        await tester.pumpAndSettle();
        expect(find.text('Delete on-device model?'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(deleteCalls, 0);
        expect(manager.state.stage, TallyModelStage.ready);

        // Tap Delete -> Confirm -> deletes model and shows snackbar.
        await tester.tap(find.byKey(const Key('settings.tally.deleteButton')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('settings.tally.deleteConfirmButton')),
        );
        await tester.pumpAndSettle();
        expect(deleteCalls, 1);
        expect(manager.state.stage, TallyModelStage.notDownloaded);
        expect(find.text('Model deleted'), findsOneWidget);
      },
    );

    testWidgets(
      'renders error and unsupported device states in Chinese and Dark theme',
      (tester) async {
        final manager = await _pumpSettings(
          tester,
          locale: const Locale('zh'),
          theme: zhangDarkTheme,
          initialState: TallyModelState(
            spec: TallyModelRegistry.defaultModel,
            stage: TallyModelStage.error,
            preferences: const TallyModelPreferences(),
            errorKind: TallyModelErrorKind.checksumMismatch,
          ),
        );

        expect(find.text('本地 AI 记账'), findsOneWidget);
        expect(find.text('v1.0.0 · 271.5 MB · 100% 离线运行'), findsOneWidget);
        expect(
          find.byKey(const Key('settings.tally.errorBanner')),
          findsOneWidget,
        );
        expect(find.text('SHA-256 校验未通过，文件可能已损坏或被篡改，已自动清理。'), findsOneWidget);
        expect(find.text('重试下载'), findsOneWidget);

        // Switch to unsupported state.
        manager.setTestState(
          manager.state.copyWith(
            stage: TallyModelStage.unsupported,
            unsupportedReason: '32-bit Android',
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('settings.tally.unsupportedBanner')),
          findsOneWidget,
        );
        expect(find.text('当前设备不支持本地 AI'), findsOneWidget);
      },
    );

    testWidgets(
      'shares a single TallyModelManager instance across LedgerSessionHost profile switches',
      (tester) async {
        tester.view.physicalSize = const Size(780, 1688);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.reset);

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();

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
            ],
            child: MaterialApp(home: SizedBox(key: probeKey)),
          ),
        );
        await tester.pump();

        final containerBefore = ProviderScope.containerOf(
          probeKey.currentContext!,
        );
        final managerBefore = containerBefore.read(
          tallyModelManagerInstanceProvider,
        );
        await managerBefore.setSourceMode(TallyDownloadSource.mirror);

        // Switch active ledger profile (destroys old ProviderContainer, opens new one).
        await containerBefore.read(profilesProvider.notifier).activate('p2');
        await tester.pump();
        await tester.pump();

        final containerAfter = ProviderScope.containerOf(
          probeKey.currentContext!,
        );
        expect(identical(containerAfter, containerBefore), isFalse);
        final managerAfter = containerAfter.read(
          tallyModelManagerInstanceProvider,
        );
        expect(identical(managerAfter, managerBefore), isTrue);
        expect(
          managerAfter.state.preferences.sourceMode,
          TallyDownloadSource.mirror,
        );
      },
    );

    testWidgets(
      'M2: does not show Model deleted snackbar when deleteModel returns false',
      (tester) async {
        await _pumpSettings(
          tester,
          deleteSucceeds: false,
          initialState: TallyModelState(
            spec: TallyModelRegistry.defaultModel,
            stage: TallyModelStage.ready,
            preferences: const TallyModelPreferences(enabled: true),
            downloadedBytes: TallyModelRegistry.defaultModel.expectedBytes,
            installedFilePath: '/tmp/tally.gguf',
          ),
        );

        await tester.tap(find.byKey(const Key('settings.tally.deleteButton')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('settings.tally.deleteConfirmButton')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Model deleted'), findsNothing);
        expect(
          find.byKey(const Key('settings.tally.errorBanner')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'L1: editing custom URL while focused keeps local text and cursor intact during state updates',
      (tester) async {
        final manager = await _pumpSettings(
          tester,
          initialState: TallyModelState(
            spec: TallyModelRegistry.defaultModel,
            stage: TallyModelStage.notDownloaded,
            preferences: const TallyModelPreferences(
              sourceMode: TallyDownloadSource.custom,
            ),
          ),
        );

        final fieldFinder = find.byKey(
          const Key('settings.tally.customUrlField'),
        );
        await tester.tap(fieldFinder);
        await tester.pump();
        await tester.enterText(fieldFinder, 'https://example.com/a.gguf');
        await tester.pump();

        final editable = tester.widget<TextField>(fieldFinder);
        // Place cursor in the middle of the URL.
        editable.controller!.selection = const TextSelection.collapsed(
          offset: 12,
        );
        await tester.pump();

        // Simulate an older persisted state re-emission while user is still focused.
        manager.setTestState(
          manager.state.copyWith(
            preferences: manager.state.preferences.copyWith(
              customUrl: 'https://old',
            ),
          ),
        );
        await tester.pump();

        expect(editable.controller!.text, 'https://example.com/a.gguf');
        expect(editable.controller!.selection.baseOffset, 12);
      },
    );
  });
}
