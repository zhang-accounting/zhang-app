import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import 'tally_model_registry.dart';
import 'tally_models.dart';
import 'tally_receipt_ocr.dart';

/// Error classification surfaced beneath [TallySmartFillBar] without blocking
/// manual entry.
enum TallySmartFillErrorKind {
  /// General parsing/inference failure; user can edit input and retry.
  generic,

  /// Pre-load or runtime memory headroom check failed.
  insufficientMemory,

  /// Device/runtime is unsupported or circuit-broken.
  unavailable,

  /// Device lacks camera hardware or no camera app is available.
  ocrCameraUnavailable,

  /// Camera permission was denied/restricted; guide user to gallery or manual entry.
  ocrPermissionDenied,

  /// Receipt image was blank/blurry and yielded no recognizable text.
  ocrNoText,

  /// General offline OCR failure; user can retry or enter manually.
  ocrFailed,
}

final List<RegExp> _bankSmsPatterns = <RegExp>[
  // Chinese bank SMS & bill notification markers.
  RegExp(r'【[^】]{2,20}(?:银行|信用卡|支付宝|微信支付|云闪付|财付通|银联|账单|金融)[^】]*】'),
  RegExp(r'(?:您?尾号\s*\d{4}|尾号为?\d{4})'),
  RegExp(r'(?:交易提醒|动账通知|消费提醒|入账通知|支付凭证)'),
  RegExp(
    r'(?:支出|消费|转出|入账|扣款)(?:人民币|RMB|CNY|USD|JPY)?\s*[\d,]+(?:\.\d+)?.*(?:余额|可用额度)',
  ),
  // English card/bank alert markers.
  RegExp(
    r'\b(?:card\s+ending\s+in|ending\s+in\s+\d{4}|acct\s*\*+\d{4})\b',
    caseSensitive: false,
  ),
  RegExp(
    r'\b(?:transaction\s+alert|purchase\s+alert|available\s+balance|card\s+charged|was\s+debited|was\s+credited)\b',
    caseSensitive: false,
  ),
  // Japanese card/bank alert markers.
  RegExp(r'(?:ご利用通知|ご利用金額|カード利用|お引き落とし|ご利用残高)'),
];

/// Heuristically classifies clipboard or typed text as a bank/card notification
/// (`TallyChannel.emailSms`) versus natural-language entry (`TallyChannel.freeform`).
TallyChannel detectTallyChannel(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return TallyChannel.freeform;
  for (final pattern in _bankSmsPatterns) {
    if (pattern.hasMatch(trimmed)) {
      return TallyChannel.emailSms;
    }
  }
  return TallyChannel.freeform;
}

/// Compact single-line Material 3 smart-fill bar rendered at the top of
/// `NewTransactionScreen` when the on-device Tally model is ready and enabled.
///
/// Strictly uses M3 [ColorScheme] surface/container roles and never borrows
/// income/expense semantic colours.
class TallySmartFillBar extends StatelessWidget {
  const TallySmartFillBar({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.isInferring,
    this.isScanningReceipt = false,
    this.isReceiptChannel = false,
    required this.receivedStreamingTokens,
    required this.accountsReady,
    required this.smsChannelDetected,
    required this.errorKind,
    required this.onPaste,
    required this.onSubmit,
    required this.onCancel,
    required this.onRetry,
    required this.onDismissError,
    required this.onChanged,
    this.onScanReceipt,
    this.onPickFromGallery,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool isInferring;
  final bool isScanningReceipt;
  final bool isReceiptChannel;
  final bool receivedStreamingTokens;
  final bool accountsReady;
  final bool smsChannelDetected;
  final TallySmartFillErrorKind? errorKind;
  final VoidCallback onPaste;
  final VoidCallback onSubmit;
  final VoidCallback onCancel;
  final VoidCallback onRetry;
  final VoidCallback onDismissError;
  final ValueChanged<String> onChanged;
  final VoidCallback? onScanReceipt;
  final VoidCallback? onPickFromGallery;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasText = controller.text.trim().isNotEmpty;
    final isBusy = isInferring || isScanningReceipt;
    final canSubmit = hasText && accountsReady && !isBusy;

    Widget? buildSuffixIcon() {
      if (isBusy) return null;
      final scanButton = onScanReceipt == null
          ? null
          : IconButton(
              key: const Key('tally.smartFill.scanReceipt'),
              tooltip: l10n.tallyReceiptScanTooltip,
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.document_scanner_outlined, size: 20),
              onPressed: accountsReady ? onScanReceipt : null,
            );
      final primaryAction = hasText
          ? Padding(
              padding: const EdgeInsets.only(right: 4),
              child: IconButton.filledTonal(
                key: const Key('tally.smartFill.submit'),
                tooltip: l10n.tallySmartFillParseTooltip,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.auto_awesome, size: 18),
                onPressed: accountsReady ? onSubmit : null,
              ),
            )
          : IconButton(
              key: const Key('tally.smartFill.paste'),
              tooltip: l10n.tallySmartFillPasteTooltip,
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.content_paste_rounded, size: 20),
              onPressed: onPaste,
            );
      if (scanButton == null) return primaryAction;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [scanButton, primaryAction],
      );
    }

    final statusLabel = isScanningReceipt
        ? l10n.tallyReceiptScanning
        : receivedStreamingTokens
        ? l10n.tallySmartFillExtracting
        : isReceiptChannel
        ? l10n.tallyReceiptParsing
        : l10n.tallySmartFillParsing;

    return Padding(
      key: const Key('tally.smartFill.bar'),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            key: const Key('tally.smartFill.input'),
            controller: controller,
            focusNode: focusNode,
            enabled: !isBusy,
            maxLines: 1,
            textInputAction: TextInputAction.send,
            onChanged: onChanged,
            onSubmitted: (_) {
              if (canSubmit) onSubmit();
            },
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              fillColor: scheme.surfaceContainerHighest,
              hintText: l10n.tallySmartFillHint,
              hintMaxLines: 1,
              prefixIcon: Icon(
                Icons.auto_awesome,
                size: 20,
                color: accountsReady ? scheme.primary : scheme.onSurfaceVariant,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 12,
              ),
              suffixIcon: buildSuffixIcon(),
            ),
          ),
          if (!accountsReady && !isBusy)
            Padding(
              key: const Key('tally.smartFill.waitingAccounts'),
              padding: const EdgeInsets.only(top: 6, left: 4),
              child: Row(
                children: [
                  Icon(
                    Icons.hourglass_empty_rounded,
                    size: 14,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      l10n.tallySmartFillWaitingAccounts,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (smsChannelDetected && hasText && !isBusy)
            Padding(
              key: const Key('tally.smartFill.smsBadge'),
              padding: const EdgeInsets.only(top: 6, left: 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.secondaryContainer,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.sms_outlined,
                        size: 13,
                        color: scheme.onSecondaryContainer,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        l10n.tallySmartFillSmsBadge,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSecondaryContainer,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (isBusy)
            Padding(
              key: const Key('tally.smartFill.inferringRow'),
              padding: const EdgeInsets.only(top: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: const LinearProgressIndicator(
                      key: Key('tally.smartFill.progress'),
                      minHeight: 2,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          statusLabel,
                          key: const Key('tally.smartFill.statusText'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      IconButton(
                        key: const Key('tally.smartFill.cancel'),
                        tooltip: l10n.tallySmartFillCancelTooltip,
                        visualDensity: VisualDensity.compact,
                        iconSize: 18,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 32,
                        ),
                        padding: EdgeInsets.zero,
                        icon: const Icon(Icons.close),
                        onPressed: onCancel,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          if (errorKind != null && !isBusy)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: _TallyErrorBanner(
                kind: errorKind!,
                onRetry: onRetry,
                onPickFromGallery: onPickFromGallery,
                onDismiss: onDismissError,
              ),
            ),
        ],
      ),
    );
  }
}

class _TallyErrorBanner extends StatelessWidget {
  const _TallyErrorBanner({
    required this.kind,
    required this.onRetry,
    required this.onDismiss,
    this.onPickFromGallery,
  });

  final TallySmartFillErrorKind kind;
  final VoidCallback onRetry;
  final VoidCallback? onPickFromGallery;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    final isTertiary = kind != TallySmartFillErrorKind.generic;
    final bg = isTertiary ? scheme.tertiaryContainer : scheme.errorContainer;
    final fg = isTertiary
        ? scheme.onTertiaryContainer
        : scheme.onErrorContainer;
    final icon = switch (kind) {
      TallySmartFillErrorKind.generic => Icons.error_outline,
      TallySmartFillErrorKind.insufficientMemory => Icons.memory_outlined,
      TallySmartFillErrorKind.unavailable => Icons.info_outline,
      TallySmartFillErrorKind.ocrCameraUnavailable ||
      TallySmartFillErrorKind.ocrPermissionDenied =>
        Icons.no_photography_outlined,
      TallySmartFillErrorKind.ocrNoText => Icons.document_scanner_outlined,
      TallySmartFillErrorKind.ocrFailed => Icons.info_outline,
    };
    final message = switch (kind) {
      TallySmartFillErrorKind.generic => l10n.tallyParseErrorGeneric,
      TallySmartFillErrorKind.insufficientMemory => l10n.tallyParseErrorMemory,
      TallySmartFillErrorKind.unavailable => l10n.tallyParseErrorUnavailable,
      TallySmartFillErrorKind.ocrCameraUnavailable =>
        l10n.tallyReceiptErrorCameraUnavailable,
      TallySmartFillErrorKind.ocrPermissionDenied =>
        l10n.tallyReceiptErrorPermissionDenied,
      TallySmartFillErrorKind.ocrNoText => l10n.tallyReceiptErrorNoText,
      TallySmartFillErrorKind.ocrFailed => l10n.tallyReceiptErrorFailed,
    };
    final guideToGallery =
        kind == TallySmartFillErrorKind.ocrCameraUnavailable ||
        kind == TallySmartFillErrorKind.ocrPermissionDenied;

    return Material(
      key: const Key('tally.error.banner'),
      color: bg,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
        child: Row(
          children: [
            Icon(icon, size: 18, color: fg),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                style: theme.textTheme.bodySmall?.copyWith(color: fg),
              ),
            ),
            if (guideToGallery && onPickFromGallery != null)
              TextButton(
                key: const Key('tally.error.choosePhoto'),
                style: TextButton.styleFrom(
                  foregroundColor: fg,
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: onPickFromGallery,
                child: Text(l10n.tallyReceiptChoosePhotoAction),
              )
            else if (kind != TallySmartFillErrorKind.unavailable &&
                !guideToGallery)
              TextButton(
                key: const Key('tally.error.retry'),
                style: TextButton.styleFrom(
                  foregroundColor: fg,
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: onRetry,
                child: Text(l10n.tallyParseErrorRetry),
              ),
            IconButton(
              key: const Key('tally.error.dismiss'),
              tooltip: l10n.close,
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              color: fg,
              icon: const Icon(Icons.close),
              onPressed: onDismiss,
            ),
          ],
        ),
      ),
    );
  }
}

/// M3 `secondaryContainer` summary strip shown after on-device smart fill
/// populates draft fields, offering one-tap Undo back to the prior draft.
class TallyPrefillSummaryBanner extends StatelessWidget {
  const TallyPrefillSummaryBanner({
    super.key,
    required this.changedCount,
    required this.onUndo,
  });

  final int changedCount;
  final VoidCallback onUndo;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Material(
        key: const Key('tally.prefill.summaryBanner'),
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
          child: Row(
            children: [
              Icon(
                Icons.auto_awesome,
                size: 16,
                color: scheme.onSecondaryContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.tallyPrefillSummary(changedCount),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSecondaryContainer,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              TextButton(
                key: const Key('tally.prefill.undo'),
                style: TextButton.styleFrom(
                  foregroundColor: scheme.onSecondaryContainer,
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: onUndo,
                child: Text(l10n.tallyPrefillUndo),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Gentle M3 `tertiaryContainer` banner for sentinel notices (`__UNCERTAIN__`,
/// `__PROPOSE_NEW__`, invalid account stripped, `flag == "!"`) and Gate 2
/// numeric-anchor review hints.
class TallySentinelBanner extends StatelessWidget {
  const TallySentinelBanner({
    super.key,
    this.notice,
    this.hasNumericAnchorWarning = false,
    this.onChooseAccount,
    this.onDismiss,
  });

  final TallySentinelNotice? notice;
  final bool hasNumericAnchorWarning;
  final VoidCallback? onChooseAccount;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    if (notice == null && !hasNumericAnchorWarning) {
      return const SizedBox.shrink();
    }
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    final String? primaryText = switch (notice?.kind) {
      TallySentinelKind.uncertain => l10n.tallySentinelUncertain,
      TallySentinelKind.proposeNew =>
        (notice?.suggestedAccount != null &&
                notice!.suggestedAccount!.trim().isNotEmpty)
            ? l10n.tallySentinelProposeNew(notice!.suggestedAccount!.trim())
            : l10n.tallySentinelProposeNewNoSuggestion,
      TallySentinelKind.invalidAccountStripped =>
        l10n.tallySentinelInvalidAccount,
      TallySentinelKind.flaggedForReview => l10n.tallySentinelFlagged,
      null => null,
    };

    final showPickerButton =
        onChooseAccount != null &&
        (notice?.kind == TallySentinelKind.proposeNew ||
            notice?.kind == TallySentinelKind.invalidAccountStripped);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Material(
        key: notice != null
            ? const Key('tally.sentinel.banner')
            : const Key('tally.warning.banner'),
        color: scheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(
                      Icons.info_outline_rounded,
                      size: 18,
                      color: scheme.onTertiaryContainer,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (primaryText != null)
                          Text(
                            primaryText,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onTertiaryContainer,
                            ),
                          ),
                        if (hasNumericAnchorWarning) ...[
                          if (primaryText != null) const SizedBox(height: 4),
                          Text(
                            l10n.tallyNumericAnchorWarning,
                            key: const Key('tally.warning.numericAnchor'),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onTertiaryContainer,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (onDismiss != null)
                    IconButton(
                      key: const Key('tally.sentinel.dismiss'),
                      tooltip: l10n.close,
                      visualDensity: VisualDensity.compact,
                      iconSize: 18,
                      color: scheme.onTertiaryContainer,
                      icon: const Icon(Icons.close),
                      onPressed: onDismiss,
                    ),
                ],
              ),
              if (showPickerButton) ...[
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.tonalIcon(
                    key: const Key('tally.sentinel.pickAccount'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: onChooseAccount,
                    icon: const Icon(Icons.account_tree_outlined, size: 16),
                    label: Text(l10n.tallySentinelChooseAccount),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Optional info banner displayed at the top of `AdvancedEntryScreen` when a
/// multi-leg or cross-currency draft was routed from on-device smart fill.
class TallyAdvancedPrefillBanner extends StatelessWidget {
  const TallyAdvancedPrefillBanner({super.key, required this.onDismiss});

  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Material(
        key: const Key('tally.advanced.prefillBanner'),
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
          child: Row(
            children: [
              Icon(
                Icons.auto_awesome,
                size: 16,
                color: scheme.onSecondaryContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.tallyAdvancedPrefillBanner,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSecondaryContainer,
                  ),
                ),
              ),
              IconButton(
                key: const Key('tally.advanced.prefillBanner.dismiss'),
                tooltip: l10n.close,
                visualDensity: VisualDensity.compact,
                iconSize: 18,
                color: scheme.onSecondaryContainer,
                icon: const Icon(Icons.close),
                onPressed: onDismiss,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// User choice returned from [showTallyOnboardingSheet].
enum TallyOnboardingSheetAction { openSettings, dismissForever }

/// Material 3 modal bottom sheet shown when tapping the subtle AppBar sparkle
/// icon while the on-device Tally model is not yet downloaded.
Future<TallyOnboardingSheetAction?> showTallyOnboardingSheet(
  BuildContext context, {
  TallyModelSpec spec = TallyModelRegistry.defaultModel,
}) {
  return showModalBottomSheet<TallyOnboardingSheetAction>(
    context: context,
    showDragHandle: true,
    useSafeArea: true,
    isScrollControlled: true,
    builder: (context) {
      final l10n = context.l10n;
      final theme = Theme.of(context);
      final scheme = theme.colorScheme;
      return Padding(
        key: const Key('tally.onboarding.sheet'),
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    Icons.auto_awesome,
                    size: 20,
                    color: scheme.onPrimaryContainer,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.tallyOnboardingTitle,
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 2),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.secondaryContainer,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          l10n.tallyOnboardingBadge(
                            spec.displayName,
                            spec.formattedSize,
                          ),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSecondaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Text(
              l10n.tallyOnboardingBody,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              key: const Key('tally.onboarding.openSettings'),
              onPressed: () =>
                  Navigator.of(context)
                      .pop(TallyOnboardingSheetAction.openSettings),
              icon: const Icon(Icons.download_outlined),
              label: Text(l10n.tallyOnboardingOpenSettings),
            ),
            const SizedBox(height: 8),
            TextButton(
              key: const Key('tally.onboarding.dismiss'),
              onPressed: () =>
                  Navigator.of(context)
                      .pop(TallyOnboardingSheetAction.dismissForever),
              child: Text(l10n.tallyOnboardingDismiss),
            ),
          ],
        ),
      );
    },
  );
}

/// Material 3 modal bottom sheet offering camera capture or photo library
/// selection for 100% offline on-device receipt OCR.
Future<TallyReceiptScanSource?> showTallyReceiptScanSheet(
  BuildContext context,
) {
  return showModalBottomSheet<TallyReceiptScanSource>(
    context: context,
    showDragHandle: true,
    useSafeArea: true,
    isScrollControlled: true,
    builder: (context) {
      final l10n = context.l10n;
      final theme = Theme.of(context);
      final scheme = theme.colorScheme;
      return Padding(
        key: const Key('tally.receiptSheet'),
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    Icons.document_scanner_outlined,
                    size: 20,
                    color: scheme.onPrimaryContainer,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.tallyReceiptSheetTitle,
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        l10n.tallyReceiptSheetSubtitle,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            _ReceiptScanOptionCard(
              key: const Key('tally.receiptSheet.camera'),
              icon: Icons.photo_camera_outlined,
              title: l10n.tallyReceiptSheetCamera,
              subtitle: l10n.tallyReceiptSheetCameraSubtitle,
              onTap: () =>
                  Navigator.of(context).pop(TallyReceiptScanSource.camera),
            ),
            const SizedBox(height: 10),
            _ReceiptScanOptionCard(
              key: const Key('tally.receiptSheet.gallery'),
              icon: Icons.photo_library_outlined,
              title: l10n.tallyReceiptSheetGallery,
              subtitle: l10n.tallyReceiptSheetGallerySubtitle,
              onTap: () =>
                  Navigator.of(context).pop(TallyReceiptScanSource.gallery),
            ),
          ],
        ),
      );
    },
  );
}

class _ReceiptScanOptionCard extends StatelessWidget {
  const _ReceiptScanOptionCard({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: scheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                alignment: Alignment.center,
                child: Icon(icon, size: 20, color: scheme.onSecondaryContainer),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
