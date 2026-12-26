import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'tally_models.dart';
import 'tally_retrieval.dart';

/// ChatML prompt split cleanly into a stable KV-cacheable [systemPrefix] and a
/// per-transaction [userSuffix] (with explicit `<think>\n\n</think>\n\n` when
/// thinking mode is disabled).
@immutable
class TallyChatMlPrompt {
  const TallyChatMlPrompt({
    required this.systemPrompt,
    required this.userPrompt,
    required this.systemPrefix,
    required this.userSuffix,
    required this.systemPrefixHash,
    this.enableThinking = false,
  });

  /// Raw system message body (without ChatML wrappers).
  final String systemPrompt;

  /// Raw user message body (without ChatML wrappers).
  final String userPrompt;

  /// Stable ChatML system prefix (`<|im_start|>system\n...<|im_end|>\n`)
  /// suitable for KV prefix residency across transactions in the same ledger.
  final String systemPrefix;

  /// Per-transaction ChatML tail (`<|im_start|>user\n...<|im_end|>\n` plus
  /// assistant generation prompt and empty `<think>` block when
  /// [enableThinking] is `false`).
  final String userSuffix;

  /// Lowercase hex SHA-256 of UTF-8 [systemPrefix] for KV cache invalidation.
  final String systemPrefixHash;

  /// Whether Qwen3 thinking mode is enabled (`false` for constrained JSON).
  final bool enableThinking;

  /// Complete ChatML prompt fed to a raw completion / C FFI runtime.
  String get fullPrompt => '$systemPrefix$userSuffix';

  @override
  bool operator ==(Object other) =>
      other is TallyChatMlPrompt &&
      other.systemPrompt == systemPrompt &&
      other.userPrompt == userPrompt &&
      other.systemPrefix == systemPrefix &&
      other.userSuffix == userSuffix &&
      other.systemPrefixHash == systemPrefixHash &&
      other.enableThinking == enableThinking;

  @override
  int get hashCode => Object.hash(
    systemPrompt,
    userPrompt,
    systemPrefix,
    userSuffix,
    systemPrefixHash,
    enableThinking,
  );
}

/// Builds a static, KV-prefix-cache-friendly system prompt containing the
/// deterministically sorted active Chart of Accounts.
///
/// Byte-for-byte aligned with the training/evaluation prompt contract.
String buildTallySystemPrompt(
  Iterable<String> activeAccounts, {
  Map<String, String>? accountNotes,
  String? defaultCurrency,
}) {
  final sortedAccounts = activeAccounts.toSet().toList()
    ..sort(compareCodePoints);
  final accountLines = <String>[];
  for (final acct in sortedAccounts) {
    final note = accountNotes?[acct];
    if (note != null && note.isNotEmpty) {
      accountLines.add('- $acct  # $note');
    } else {
      accountLines.add('- $acct');
    }
  }

  final currencyHint = (defaultCurrency != null && defaultCurrency.isNotEmpty)
      ? 'Default ledger currency when unspecified: $defaultCurrency.\n'
      : '';

  return 'You are an offline double-entry plain-text accounting parser for Zhang.\n'
      "Convert the user's transaction input into a single balanced JSON object.\n"
      'Rules:\n'
      '1. Every posting account MUST come strictly from ACTIVE_ACCOUNTS below, or one of the two sentinels:\n'
      '   - $tallyUncertainAccount: ONLY when the merchant/input is genuinely ambiguous across categories (e.g. generic convenience store or marketplace total with no itemized details).\n'
      '   - $tallyProposeNewAccount: ONLY when no account in ACTIVE_ACCOUNTS covers this spending/income category; when used, set suggested_account to a valid Zhang path starting with Expenses:/Income:/Assets:/Liabilities:/Equity: (otherwise set suggested_account to null).\n'
      "2. Use flag='*' and confidence='high' for clear transactions matching ACTIVE_ACCOUNTS. Whenever any sentinel is used or the category is genuinely uncertain, set flag='!' and confidence='low' or 'medium'.\n"
      '3. Every amount must be a decimal string anchored to the input text, and postings must balance to 0 per currency (use total_price/unit_price for cross-currency conversions).\n'
      '4. Preserve exact dates (resolve relative dates against reference_date if provided) and use ISO 4217 currency codes.\n'
      '5. Output ONLY valid JSON matching the TransactionIR schema. No prose, no markdown fences, no thinking tags.\n'
      '$currencyHint\n'
      'ACTIVE_ACCOUNTS:\n'
      '${accountLines.join('\n')}';
}

/// Convenience builder that extracts open accounts and non-empty alias notes
/// from [TallyAccountContext] entries before calling [buildTallySystemPrompt].
String buildTallySystemPromptFromContexts(
  Iterable<TallyAccountContext> accounts, {
  String? defaultCurrency,
}) {
  final names = <String>[];
  final notes = <String, String>{};
  for (final acc in accounts) {
    if (!acc.isOpen) continue;
    names.add(acc.name);
    final note = acc.effectiveNote;
    if (note != null) notes[acc.name] = note;
  }
  return buildTallySystemPrompt(
    names,
    accountNotes: notes.isEmpty ? null : notes,
    defaultCurrency: defaultCurrency,
  );
}

/// Builds the per-transaction user prompt (`CONTEXT:` + optional priors /
/// `SIMILAR_CONFIRMED_EXAMPLES:` + `INPUT:`).
///
/// Byte-for-byte aligned with the training/evaluation prompt contract.
String buildTallyUserPrompt(
  String rawText, {
  TallyChannel channel = TallyChannel.freeform,
  String? referenceDate,
  String? sourceAccount,
  Map<String, double>? l0Prior,
  List<TallyFewShotMatch> fewShotMatches = const [],
}) {
  final sections = <String>[];

  final metaLines = <String>['channel: ${channel.wire}'];
  if (referenceDate != null && referenceDate.isNotEmpty) {
    metaLines.add('reference_date: $referenceDate');
  }
  if (sourceAccount != null && sourceAccount.isNotEmpty) {
    metaLines.add('source_account: $sourceAccount');
  }
  sections.add('CONTEXT:\n${metaLines.join('\n')}');

  if (l0Prior != null && l0Prior.isNotEmpty) {
    final sortedPrior = l0Prior.entries.toList()
      ..sort((a, b) {
        final byProb = b.value.compareTo(a.value);
        if (byProb != 0) return byProb;
        return compareCodePoints(a.key, b.key);
      });
    final priorLines = <String>[
      for (final entry in sortedPrior.take(5))
        '- ${entry.key}: ${entry.value.toStringAsFixed(2)}',
    ];
    sections.add(
      'LOCAL_PAYEE_PRIOR (historical distribution for this payee, ambiguous):\n'
      '${priorLines.join('\n')}',
    );
  }

  if (fewShotMatches.isNotEmpty) {
    final exLines = <String>[];
    for (var i = 0; i < fewShotMatches.length; i++) {
      final e = fewShotMatches[i].entry;
      final irPreview = tallyJsonEncode(e.toPromptOutputMap());
      exLines.add(
        'Example ${i + 1} input: ${e.rawText}\n'
        'Example ${i + 1} output: $irPreview',
      );
    }
    sections.add('SIMILAR_CONFIRMED_EXAMPLES:\n${exLines.join('\n')}');
  }

  sections.add('INPUT:\n$rawText');
  return sections.join('\n\n');
}

/// Builds a single-turn self-repair prompt using deterministic validator errors.
String buildTallyRepairPrompt(
  String previousOutput,
  String validationFeedback,
) =>
    'Your previous JSON output failed deterministic accounting validation.\n'
    '$validationFeedback\n\n'
    'Previous output:\n'
    '$previousOutput\n\n'
    'Return ONLY the corrected valid JSON object fixing every issue above.';

/// Wraps [systemPrompt] into the stable ChatML system prefix used for KV cache
/// warm-up.
String formatTallyChatMlSystemPrefix(String systemPrompt) =>
    '<|im_start|>system\n$systemPrompt<|im_end|>\n';

/// Wraps [userPrompt] into the ChatML user turn + assistant generation prompt.
///
/// When [enableThinking] is `false` (the default for constrained GBNF
/// decoding), explicitly appends `<think>\n\n</think>\n\n` after
/// `<|im_start|>assistant\n` so the model starts directly at `{`.
String formatTallyChatMlUserSuffix(
  String userPrompt, {
  bool enableThinking = false,
}) {
  final assistantOpen = enableThinking
      ? '<|im_start|>assistant\n'
      : '<|im_start|>assistant\n<think>\n\n</think>\n\n';
  return '<|im_start|>user\n$userPrompt<|im_end|>\n$assistantOpen';
}

/// Formats a multi-turn repair user suffix continuing from the same
/// [systemPrefix] (exact Qwen3 ChatML format).
String formatTallyChatMlRepairSuffix({
  required String initialUserPrompt,
  required String previousAssistantOutput,
  required String repairUserPrompt,
  bool enableThinking = false,
}) {
  final assistantOpen = enableThinking
      ? '<|im_start|>assistant\n'
      : '<|im_start|>assistant\n<think>\n\n</think>\n\n';
  return '<|im_start|>user\n$initialUserPrompt<|im_end|>\n'
      '<|im_start|>assistant\n$previousAssistantOutput<|im_end|>\n'
      '<|im_start|>user\n$repairUserPrompt<|im_end|>\n'
      '$assistantOpen';
}

/// Computes the lowercase hex SHA-256 hash of [text] (UTF-8 encoded).
String tallySha256Hex(String text) =>
    sha256.convert(utf8.encode(text)).toString();

/// Builds a [TallyChatMlPrompt] with separated [TallyChatMlPrompt.systemPrefix]
/// and [TallyChatMlPrompt.userSuffix] ready for C FFI KV-prefix caching.
TallyChatMlPrompt buildTallyChatMlPrompt({
  required String systemPrompt,
  required String userPrompt,
  bool enableThinking = false,
}) {
  final systemPrefix = formatTallyChatMlSystemPrefix(systemPrompt);
  final userSuffix = formatTallyChatMlUserSuffix(
    userPrompt,
    enableThinking: enableThinking,
  );
  return TallyChatMlPrompt(
    systemPrompt: systemPrompt,
    userPrompt: userPrompt,
    systemPrefix: systemPrefix,
    userSuffix: userSuffix,
    systemPrefixHash: tallySha256Hex(systemPrefix),
    enableThinking: enableThinking,
  );
}
