import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_theme.dart';
import '../../l10n/l10n.dart';
import 'tally_model_manager.dart';
import 'tally_model_registry.dart';

/// Focused on-device model management screen opened from the entry screen's
/// onboarding sheet. Intentionally contains only [TallySettingsSection] (with
/// no server/ledger switcher) so managing the model can never switch the
/// active ledger underneath open entry or transaction-detail routes.
class TallyModelSettingsScreen extends StatelessWidget {
  const TallyModelSettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      key: const Key('tally.modelSettings.screen'),
      appBar: AppBar(title: Text(context.l10n.tallySectionTitle)),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: const [TallySettingsSection()],
      ),
    );
  }
}

/// Material 3 settings section for managing the on-device Tally-1 0.6B model.
///
/// Strictly uses M3 [ColorScheme] container roles derived from the app seed
/// colour (`#1F6F8B`), never borrowing income/expense semantic colours.
class TallySettingsSection extends ConsumerStatefulWidget {
  const TallySettingsSection({super.key});

  @override
  ConsumerState<TallySettingsSection> createState() =>
      _TallySettingsSectionState();
}

class _TallySettingsSectionState extends ConsumerState<TallySettingsSection> {
  late final TextEditingController _customUrlController;
  late final FocusNode _customUrlFocusNode;
  bool _showCustomUrlValidation = false;

  @override
  void initState() {
    super.initState();
    final initialUrl = ref
        .read(tallyModelManagerProvider)
        .preferences
        .customUrl;
    _customUrlController = TextEditingController(text: initialUrl);
    _customUrlFocusNode = FocusNode();
  }

  @override
  void dispose() {
    _customUrlFocusNode.dispose();
    _customUrlController.dispose();
    super.dispose();
  }

  void _syncCustomUrlController(String persistedUrl) {
    // L1: Never clobber local text or jump cursor while editing.
    if (_customUrlFocusNode.hasFocus) return;
    if (_customUrlController.text != persistedUrl) {
      _customUrlController.value = TextEditingValue(
        text: persistedUrl,
        selection: TextSelection.collapsed(offset: persistedUrl.length),
      );
    }
  }

  String? _customUrlErrorText(AppLocalizations l10n, TallyModelState state) {
    if (state.preferences.sourceMode != TallyDownloadSource.custom) {
      return null;
    }
    final raw = _customUrlController.text;
    final shouldValidate =
        _showCustomUrlValidation ||
        raw.trim().isNotEmpty ||
        (state.stage == TallyModelStage.error &&
            state.errorKind == TallyModelErrorKind.invalidCustomUrl);
    if (!shouldValidate) return null;

    final err = validateTallyCustomUrl(raw);
    return switch (err) {
      null => null,
      TallyCustomUrlValidationError.empty => l10n.tallyCustomUrlErrorEmpty,
      TallyCustomUrlValidationError.invalidUri =>
        l10n.tallyCustomUrlErrorInvalid,
      TallyCustomUrlValidationError.unsupportedScheme =>
        l10n.tallyCustomUrlErrorScheme,
      TallyCustomUrlValidationError.missingHost => l10n.tallyCustomUrlErrorHost,
    };
  }

  Future<void> _onStartDownload(TallyModelState state) async {
    final notifier = ref.read(tallyModelManagerProvider.notifier);
    if (state.preferences.sourceMode == TallyDownloadSource.custom) {
      setState(() => _showCustomUrlValidation = true);
      final raw = _customUrlController.text.trim();
      await notifier.setCustomUrl(raw);
      if (validateTallyCustomUrl(raw) != null) {
        return;
      }
    }
    await notifier.startDownload();
  }

  Future<void> _onConfirmDelete(TallyModelState state) async {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    final size = state.spec.formattedSize;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.tallyDeleteDialogTitle),
        content: Text(l10n.tallyDeleteDialogMessage(size)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            key: const Key('settings.tally.deleteConfirmButton'),
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.delete),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      final deleted = await ref
          .read(tallyModelManagerProvider.notifier)
          .deleteModel();
      if (deleted && mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(l10n.tallyModelDeletedSnack)));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final state = ref.watch(tallyModelManagerProvider);
    _syncCustomUrlController(state.preferences.customUrl);

    return Column(
      key: const Key('settings.tally.section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Text(
            l10n.tallySectionTitle,
            style: theme.textTheme.titleSmall?.copyWith(color: scheme.primary),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: Material(
            color: scheme.surfaceContainerLow,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: scheme.outlineVariant),
            ),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _ModelHeader(state: state),
                  const SizedBox(height: 14),
                  _buildBody(context, state),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildBody(BuildContext context, TallyModelState state) {
    return switch (state.stage) {
      TallyModelStage.unsupported => _UnsupportedBanner(
        reason: state.unsupportedReason,
      ),
      TallyModelStage.downloading ||
      TallyModelStage.paused => _TransferProgressBody(state: state),
      TallyModelStage.verifying => const _VerifyingBody(),
      TallyModelStage.ready => _ReadyBody(
        state: state,
        onToggleEnabled: (value) =>
            ref.read(tallyModelManagerProvider.notifier).setEnabled(value),
        onDeletePressed: () => _onConfirmDelete(state),
      ),
      TallyModelStage.notDownloaded ||
      TallyModelStage.error => _DownloadSetupBody(
        state: state,
        customUrlController: _customUrlController,
        customUrlFocusNode: _customUrlFocusNode,
        customUrlErrorText: _customUrlErrorText(context.l10n, state),
        onSourceChanged: (source) {
          setState(() => _showCustomUrlValidation = false);
          ref.read(tallyModelManagerProvider.notifier).setSourceMode(source);
        },
        onCustomUrlChanged: (text) {
          setState(() {});
          ref.read(tallyModelManagerProvider.notifier).setCustomUrl(text);
        },
        onDownloadPressed: () => _onStartDownload(state),
        onImportPressed: () =>
            ref.read(tallyModelManagerProvider.notifier).importLocalFile(),
      ),
    };
  }
}

class _ModelHeader extends StatelessWidget {
  const _ModelHeader({required this.state});

  final TallyModelState state;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    final (iconBg, iconFg) = switch (state.stage) {
      TallyModelStage.error => (scheme.errorContainer, scheme.onErrorContainer),
      TallyModelStage.unsupported => (
        scheme.surfaceContainerHighest,
        scheme.onSurfaceVariant,
      ),
      TallyModelStage.verifying => (
        scheme.tertiaryContainer,
        scheme.onTertiaryContainer,
      ),
      TallyModelStage.paused => (
        scheme.secondaryContainer,
        scheme.onSecondaryContainer,
      ),
      TallyModelStage.notDownloaded ||
      TallyModelStage.downloading ||
      TallyModelStage.ready => (
        scheme.primaryContainer,
        scheme.onPrimaryContainer,
      ),
    };

    final (badgeBg, badgeFg, badgeLabel) = switch (state.stage) {
      TallyModelStage.notDownloaded => (
        scheme.surfaceContainerHighest,
        scheme.onSurfaceVariant,
        l10n.tallyStatusNotDownloaded,
      ),
      TallyModelStage.downloading => (
        scheme.primaryContainer,
        scheme.onPrimaryContainer,
        l10n.tallyStatusDownloading,
      ),
      TallyModelStage.paused => (
        scheme.secondaryContainer,
        scheme.onSecondaryContainer,
        l10n.tallyStatusPaused,
      ),
      TallyModelStage.verifying => (
        scheme.tertiaryContainer,
        scheme.onTertiaryContainer,
        l10n.tallyStatusVerifying,
      ),
      TallyModelStage.ready => (
        scheme.primaryContainer,
        scheme.onPrimaryContainer,
        l10n.tallyStatusReady,
      ),
      TallyModelStage.error => (
        scheme.errorContainer,
        scheme.onErrorContainer,
        l10n.tallyStatusError,
      ),
      TallyModelStage.unsupported => (
        scheme.surfaceContainerHighest,
        scheme.onSurfaceVariant,
        l10n.tallyStatusUnsupported,
      ),
    };

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: iconBg,
            borderRadius: BorderRadius.circular(12),
          ),
          alignment: Alignment.center,
          child: Icon(Icons.auto_awesome, size: 20, color: iconFg),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      state.spec.displayName,
                      style: theme.textTheme.titleMedium,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    key: const Key('settings.tally.statusBadge'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      badgeLabel,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: badgeFg,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                l10n.tallyModelSubtitle(
                  state.spec.revision,
                  state.spec.formattedSize,
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _DownloadSetupBody extends StatelessWidget {
  const _DownloadSetupBody({
    required this.state,
    required this.customUrlController,
    required this.customUrlFocusNode,
    required this.customUrlErrorText,
    required this.onSourceChanged,
    required this.onCustomUrlChanged,
    required this.onDownloadPressed,
    required this.onImportPressed,
  });

  final TallyModelState state;
  final TextEditingController customUrlController;
  final FocusNode customUrlFocusNode;
  final String? customUrlErrorText;
  final ValueChanged<TallyDownloadSource> onSourceChanged;
  final ValueChanged<String> onCustomUrlChanged;
  final VoidCallback onDownloadPressed;
  final VoidCallback onImportPressed;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final source = state.preferences.sourceMode;
    final isError = state.stage == TallyModelStage.error;

    final downloadLabel = isError
        ? (state.downloadedBytes > 0
              ? l10n.tallyResumeDownloadButton
              : l10n.tallyRetryDownloadButton)
        : l10n.tallyDownloadButton;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (isError) ...[
          _ErrorBanner(state: state),
          const SizedBox(height: 12),
        ],
        Text(
          l10n.tallySourceLabel,
          style: theme.textTheme.labelMedium?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
        SegmentedButton<TallyDownloadSource>(
          key: const Key('settings.tally.sourceSelector'),
          showSelectedIcon: false,
          style: const ButtonStyle(
            padding: WidgetStatePropertyAll(
              EdgeInsets.symmetric(horizontal: 8),
            ),
          ),
          segments: [
            ButtonSegment(
              value: TallyDownloadSource.huggingFace,
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(l10n.tallySourceHuggingFace, maxLines: 1),
              ),
            ),
            ButtonSegment(
              value: TallyDownloadSource.mirror,
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(l10n.tallySourceMirror, maxLines: 1),
              ),
            ),
            ButtonSegment(
              value: TallyDownloadSource.custom,
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(l10n.tallySourceCustom, maxLines: 1),
              ),
            ),
          ],
          selected: {source},
          onSelectionChanged: (selection) {
            if (selection.isNotEmpty) {
              onSourceChanged(selection.first);
            }
          },
        ),
        if (source == TallyDownloadSource.custom) ...[
          const SizedBox(height: 12),
          TextField(
            key: const Key('settings.tally.customUrlField'),
            controller: customUrlController,
            focusNode: customUrlFocusNode,
            keyboardType: TextInputType.url,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: onCustomUrlChanged,
            decoration: InputDecoration(
              labelText: l10n.tallyCustomUrlLabel,
              hintText: l10n.tallyCustomUrlHint,
              errorText: customUrlErrorText,
              isDense: true,
            ),
          ),
        ],
        const SizedBox(height: 14),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              key: const Key('settings.tally.downloadButton'),
              onPressed: onDownloadPressed,
              icon: Icon(
                isError ? Icons.refresh : Icons.download_outlined,
                size: 18,
              ),
              label: Text(downloadLabel),
            ),
            OutlinedButton.icon(
              key: const Key('settings.tally.importButton'),
              onPressed: onImportPressed,
              icon: const Icon(Icons.folder_open_outlined, size: 18),
              label: Text(l10n.tallyImportButton),
            ),
          ],
        ),
      ],
    );
  }
}

class _TransferProgressBody extends ConsumerWidget {
  const _TransferProgressBody({required this.state});

  final TallyModelState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final notifier = ref.read(tallyModelManagerProvider.notifier);
    final isPaused = state.stage == TallyModelStage.paused;

    final downloadedLabel = formatTallySizeMb(state.downloadedBytes);
    final totalLabel = formatTallySizeMb(state.totalBytes);
    final speedLabel = isPaused
        ? l10n.tallyStatusPaused
        : (state.bytesPerSecond > 0
              ? formatTallyTransferSpeed(state.bytesPerSecond)
              : '');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            key: const Key('settings.tally.progressBar'),
            value: state.progress,
            minHeight: 6,
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: Text(
                l10n.tallyProgressSummary(
                  state.progressPercent,
                  downloadedLabel,
                  totalLabel,
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontFeatures: kAmountFontFeatures,
                ),
              ),
            ),
            if (speedLabel.isNotEmpty)
              Text(
                speedLabel,
                key: const Key('settings.tally.speedLabel'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontFeatures: kAmountFontFeatures,
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (isPaused)
              FilledButton.icon(
                key: const Key('settings.tally.resumeButton'),
                onPressed: notifier.resumeDownload,
                icon: const Icon(Icons.play_arrow, size: 18),
                label: Text(l10n.tallyResumeButton),
              )
            else
              FilledButton.tonalIcon(
                key: const Key('settings.tally.pauseButton'),
                onPressed: notifier.pause,
                icon: const Icon(Icons.pause, size: 18),
                label: Text(l10n.tallyPauseButton),
              ),
            TextButton.icon(
              key: const Key('settings.tally.cancelButton'),
              onPressed: notifier.cancelAndDiscard,
              icon: const Icon(Icons.close, size: 18),
              label: Text(l10n.tallyCancelButton),
            ),
          ],
        ),
      ],
    );
  }
}

class _VerifyingBody extends StatelessWidget {
  const _VerifyingBody();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: const LinearProgressIndicator(
            key: Key('settings.tally.verifyingBar'),
            minHeight: 6,
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Icon(
              Icons.verified_user_outlined,
              size: 16,
              color: scheme.tertiary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                l10n.tallyVerifyingMessage,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _ReadyBody extends StatelessWidget {
  const _ReadyBody({
    required this.state,
    required this.onToggleEnabled,
    required this.onDeletePressed,
  });

  final TallyModelState state;
  final ValueChanged<bool> onToggleEnabled;
  final VoidCallback onDeletePressed;

  String _installedSourceLabel(AppLocalizations l10n) {
    final installed =
        state.preferences.installedSource ??
        TallyInstalledSource.fromDownloadSource(state.preferences.sourceMode);
    return switch (installed) {
      TallyInstalledSource.huggingFace => l10n.tallySourceHuggingFace,
      TallyInstalledSource.mirror => l10n.tallySourceMirror,
      TallyInstalledSource.custom => l10n.tallySourceCustom,
      TallyInstalledSource.localImport => l10n.tallySourceLocalImport,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final sizeLabel = state.spec.formattedSize;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SwitchListTile(
          key: const Key('settings.tally.enableSwitch'),
          contentPadding: EdgeInsets.zero,
          title: Text(l10n.tallyEnableSmartFillTitle),
          subtitle: Text(l10n.tallyEnableSmartFillSubtitle),
          value: state.preferences.enabled,
          onChanged: onToggleEnabled,
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: [
              Icon(Icons.verified_outlined, size: 16, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.tallyInstalledSourceInfo(
                    _installedSourceLabel(l10n),
                    sizeLabel,
                  ),
                  key: const Key('settings.tally.sourceInfo'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          key: const Key('settings.tally.deleteButton'),
          style: OutlinedButton.styleFrom(
            foregroundColor: scheme.error,
            side: BorderSide(color: scheme.error.withValues(alpha: 0.5)),
          ),
          onPressed: onDeletePressed,
          icon: const Icon(Icons.delete_outline, size: 18),
          label: Text(l10n.tallyDeleteModelButton(sizeLabel)),
        ),
      ],
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.state});

  final TallyModelState state;

  String _describeError(AppLocalizations l10n) {
    final size = state.spec.formattedSize;
    return switch (state.errorKind) {
      TallyModelErrorKind.invalidCustomUrl => l10n.tallyErrorInvalidUrl,
      TallyModelErrorKind.networkError => l10n.tallyErrorNetwork,
      TallyModelErrorKind.httpError => l10n.tallyErrorHttp(
        state.errorDetail ?? 'HTTP',
      ),
      TallyModelErrorKind.responseTooLarge => l10n.tallyErrorResponseTooLarge,
      TallyModelErrorKind.invalidGgufHeader => l10n.tallyErrorInvalidGguf,
      TallyModelErrorKind.sizeMismatch => l10n.tallyErrorSizeMismatch(size),
      TallyModelErrorKind.checksumMismatch => l10n.tallyErrorChecksumMismatch,
      TallyModelErrorKind.storageError => l10n.tallyErrorStorage,
      TallyModelErrorKind.backupExclusionFailed =>
        l10n.tallyErrorBackupExclusion,
      TallyModelErrorKind.filePickError => l10n.tallyErrorFilePick,
      TallyModelErrorKind.unsupportedDevice => l10n.tallyUnsupportedBody,
      null => l10n.tallyErrorNetwork,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Material(
      key: const Key('settings.tally.errorBanner'),
      color: scheme.errorContainer,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline, size: 20, color: scheme.onErrorContainer),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.tallyErrorTitle,
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: scheme.onErrorContainer,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _describeError(l10n),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onErrorContainer,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _UnsupportedBanner extends StatelessWidget {
  const _UnsupportedBanner({this.reason});

  final String? reason;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Material(
      key: const Key('settings.tally.unsupportedBanner'),
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.info_outline, size: 20, color: scheme.onSurfaceVariant),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.tallyUnsupportedTitle,
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    l10n.tallyUnsupportedBody,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
