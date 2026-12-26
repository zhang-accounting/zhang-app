import 'package:flutter/foundation.dart';

import '../../core/utils/dates.dart';
import '../../data/models/account.dart';
import '../transaction_new/create_intent.dart';
import '../transaction_new/entry_form.dart';
import '../transaction_new/transaction_history.dart';
import 'tally_backend.dart';
import 'tally_form_mapper.dart';
import 'tally_gbnf.dart';
import 'tally_models.dart';
import 'tally_prompt.dart';
import 'tally_retrieval.dart';
import 'tally_validator.dart';

/// Fully prepared inference bundle produced by [prepareTallyInference] before
/// calling [TallyInferenceBackend.infer].
@immutable
class PreparedTallyRequest {
  const PreparedTallyRequest({
    required this.candidateAccounts,
    required this.fewShotMatches,
    required this.resolvedSourceAccount,
    required this.prompt,
    required this.gbnfGrammar,
    required this.channel,
    required this.usedAccountPruning,
  });

  final List<String> candidateAccounts;
  final List<TallyFewShotMatch> fewShotMatches;
  final String? resolvedSourceAccount;
  final TallyChatMlPrompt prompt;
  final String gbnfGrammar;
  final TallyChannel channel;

  /// `true` when the ledger had `> maxInlineAccounts` open accounts and n-gram
  /// pruning selected a query-specific Top-K subset.
  final bool usedAccountPruning;

  TallyInferenceRequest toInferenceRequest({
    int maxTokens = 512,
    double temperature = 0.0,
  }) => TallyInferenceRequest(
    prompt: prompt,
    gbnfGrammar: gbnfGrammar,
    maxTokens: maxTokens,
    temperature: temperature,
    channel: channel,
  );
}

/// End-to-end outcome returned by [runTallyContractPipeline].
@immutable
class TallyPipelineOutcome {
  const TallyPipelineOutcome({
    required this.prepared,
    required this.response,
    required this.validation,
    this.mapping,
  });

  final PreparedTallyRequest prepared;
  final TallyInferenceResponse response;
  final TallyValidationReport validation;

  /// Populated whenever the model output parsed into a structurally valid
  /// [TallyTransactionIr] and was not cancelled (even if a sentinel or soft
  /// Gate 2/3 issue routes it to review or `AdvancedDraft`).
  final TallyFormMappingResult? mapping;

  bool get isCancelled => response.cancelled;
  bool get hasDraft => mapping != null;
}

/// Pure-Dart request preparation step:
/// 1. Extracts open accounts and alias notes;
/// 2. Resolves `source_account` (text match -> default funding fallback);
/// 3. Keeps all open accounts deterministically sorted when `<= 150`, or
///    prunes to Top-50 via pure-Dart character 2/3-gram recall when `> 150`;
/// 4. Retrieves high-threshold (`>= 0.45`) Top-2 few-shot examples from memory;
/// 5. Builds System Prompt, User Prompt, split ChatML (`systemPrefix` +
///    `userSuffix`), and 12-key dynamic GBNF grammar.
PreparedTallyRequest prepareTallyInference({
  required String rawText,
  required List<Account> accounts,
  required DateTime referenceDate,
  TallyChannel channel = TallyChannel.freeform,
  String? defaultCurrency,
  String? defaultFundingAccount,
  List<String> fallbackFundingAccounts = const [],
  List<HistoryEntry> history = const [],
  List<String>? activeCurrencies,
  int maxInlineAccounts = tallyMaxInlineAccounts,
  int recallTopK = tallyDefaultRecallTopK,
  int fewShotTopK = tallyDefaultFewShotTopK,
  double fewShotMinScore = tallyDefaultFewShotMinScore,
}) {
  final contexts = [
    for (final acc in accounts)
      if (acc.isOpen) TallyAccountContext.fromAccount(acc),
  ];
  final openNames = [for (final c in contexts) c.name];
  final notes = <String, String>{
    for (final c in contexts)
      if (c.effectiveNote != null) c.name: c.effectiveNote!,
  };

  final resolvedSource = resolveTallySourceAccount(
    rawText,
    contexts,
    defaultFunding: defaultFundingAccount,
  );

  final examples = buildTallyFewShotExamplesFromHistory(history);

  final usedPruning = openNames.toSet().length > maxInlineAccounts;
  final candidateAccounts = recallTallyAccounts(
    rawText,
    openNames,
    accountNotes: notes.isEmpty ? null : notes,
    history: examples,
    sourceAccount: resolvedSource ?? '',
    fallbackFundingAccounts: fallbackFundingAccounts,
    maxInlineAccounts: maxInlineAccounts,
    topK: recallTopK,
  );

  final fewShotMatches = retrieveTallyFewShot(
    rawText,
    examples,
    sourceAccount: resolvedSource ?? '',
    currency: defaultCurrency,
    activeAccounts: candidateAccounts,
    topK: fewShotTopK,
    minScore: fewShotMinScore,
  );

  final candidateNotes = <String, String>{
    for (final acct in candidateAccounts)
      if (notes.containsKey(acct)) acct: notes[acct]!,
  };

  final systemPrompt = buildTallySystemPrompt(
    candidateAccounts,
    accountNotes: candidateNotes.isEmpty ? null : candidateNotes,
    defaultCurrency: defaultCurrency,
  );
  final userPrompt = buildTallyUserPrompt(
    rawText,
    channel: channel,
    referenceDate: ZhangDates.toIsoDate(referenceDate),
    sourceAccount: resolvedSource,
    fewShotMatches: fewShotMatches,
  );
  final chatMl = buildTallyChatMlPrompt(
    systemPrompt: systemPrompt,
    userPrompt: userPrompt,
    enableThinking: false,
  );
  final gbnf = compileTallyGbnf(
    candidateAccounts,
    activeCurrencies: activeCurrencies,
    includeSentinels: true,
  );

  return PreparedTallyRequest(
    candidateAccounts: List.unmodifiable(candidateAccounts),
    fewShotMatches: List.unmodifiable(fewShotMatches),
    resolvedSourceAccount: resolvedSource,
    prompt: chatMl,
    gbnfGrammar: gbnf,
    channel: channel,
    usedAccountPruning: usedPruning,
  );
}

/// Executes the full pure-Dart Tally contract: prepare -> optional KV warm-up ->
/// backend inference -> Gates 1–4 validation -> lossless form mapping.
Future<TallyPipelineOutcome> runTallyContractPipeline({
  required TallyInferenceBackend backend,
  required String rawText,
  required List<Account> accounts,
  required DateTime today,
  required CreateIntent intent,
  TallyChannel channel = TallyChannel.freeform,
  String? defaultCurrency,
  String? defaultFundingAccount,
  List<String> fallbackFundingAccounts = const [],
  List<HistoryEntry> history = const [],
  List<String>? activeCurrencies,
  EntryForm? previousForm,
  String previousPayee = '',
  String previousNarration = '',
  void Function(String token)? onToken,
}) async {
  final prepared = prepareTallyInference(
    rawText: rawText,
    accounts: accounts,
    referenceDate: today,
    channel: channel,
    defaultCurrency: defaultCurrency,
    defaultFundingAccount: defaultFundingAccount,
    fallbackFundingAccounts: fallbackFundingAccounts,
    history: history,
    activeCurrencies: activeCurrencies,
  );

  // Bind warmUp and infer to the same ledger/session AND operation generation
  // so either a ledger switch or a plain cancel() occurring during or
  // immediately after warmUp (including via onActivity in warmUp's finally)
  // aborts cleanly and never proceeds to infer.
  final startSessionGen = backend.sessionGeneration;
  final startOpGen = backend.operationGeneration;

  if (!prepared.usedAccountPruning &&
      backend.capabilities.supportsKvPrefixCache) {
    final warmUpResult = await backend.warmUp(
      prepared.prompt.systemPrefix,
      prefixHash: prepared.prompt.systemPrefixHash,
    );
    if (warmUpResult.cancelled ||
        backend.status == TallyBackendStatus.unloaded ||
        backend.sessionGeneration != startSessionGen ||
        backend.operationGeneration != startOpGen) {
      return TallyPipelineOutcome(
        prepared: prepared,
        response: TallyInferenceResponse(
          rawOutput: '',
          promptTokens: warmUpResult.promptTokens,
          completionTokens: 0,
          latencyMs: warmUpResult.latencyMs,
          prefixCacheHit: warmUpResult.cacheHit,
          cancelled: true,
        ),
        validation: const TallyValidationReport(
          valid: false,
          issues: [],
          gateResults: {
            'schema': false,
            'numeric_anchor': false,
            'balance': false,
            'accounts': false,
          },
        ),
        mapping: null,
      );
    }
  }

  final response = await backend.infer(
    prepared.toInferenceRequest(),
    onToken: onToken,
  );

  if (response.cancelled ||
      backend.status == TallyBackendStatus.unloaded ||
      backend.sessionGeneration != startSessionGen ||
      backend.operationGeneration != startOpGen) {
    final cancelledResp = response.cancelled
        ? response
        : TallyInferenceResponse(
            rawOutput: '',
            promptTokens: response.promptTokens,
            completionTokens: 0,
            ttftMs: response.ttftMs,
            latencyMs: response.latencyMs,
            prefixCacheHit: response.prefixCacheHit,
            cancelled: true,
          );
    return TallyPipelineOutcome(
      prepared: prepared,
      response: cancelledResp,
      validation: const TallyValidationReport(
        valid: false,
        issues: [],
        gateResults: {
          'schema': false,
          'numeric_anchor': false,
          'balance': false,
          'accounts': false,
        },
      ),
      mapping: null,
    );
  }

  final openAccounts = [
    for (final a in accounts)
      if (a.isOpen) a.name,
  ];
  final validation = parseAndValidateTallyOutput(
    response.rawOutput,
    openAccounts: openAccounts,
    sourceText: rawText,
    allowSentinels: true,
  );

  final ir = validation.ir;
  final mapping = ir != null
      ? mapTallyIrToDraft(
          ir,
          accounts: accounts,
          today: today,
          intent: intent,
          previousForm: previousForm,
          previousPayee: previousPayee,
          previousNarration: previousNarration,
          validationReport: validation,
        )
      : null;

  return TallyPipelineOutcome(
    prepared: prepared,
    response: response,
    validation: validation,
    mapping: mapping,
  );
}
