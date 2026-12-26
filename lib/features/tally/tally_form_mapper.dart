import 'package:decimal/decimal.dart';
import 'package:flutter/foundation.dart';

import '../../core/utils/dates.dart';
import '../../data/models/account.dart';
import '../../data/models/amount.dart';
import '../../data/models/transaction_request.dart';
import '../account_picker/account_picker_data.dart';
import '../transaction_new/advanced_draft.dart';
import '../transaction_new/amount_expression.dart';
import '../transaction_new/category_tree.dart';
import '../transaction_new/create_intent.dart';
import '../transaction_new/entry_form.dart';
import '../transaction_new/entry_mode.dart';
import '../transaction_new/transaction_edit.dart';
import 'tally_models.dart';
import 'tally_validator.dart';

/// Fields populated by Tally on the entry form, used by the UI for subtle
/// container highlighting and one-tap undo summaries.
enum TallyFilledField {
  mode,
  amount,
  commodity,
  category,
  subcategory,
  funding,
  from,
  to,
  date,
  payee,
  narration,
  tags,
  flag,
  links,
  metas,
  postings,
}

/// Kind of gentle review notice attached when a sentinel or non-open account
/// was encountered during mapping.
enum TallySentinelKind {
  /// Model returned `__UNCERTAIN__` (ambiguous merchant/input).
  uncertain,

  /// Model returned `__PROPOSE_NEW__` (no matching open account; see
  /// [TallySentinelNotice.suggestedAccount]).
  proposeNew,

  /// Model set `flag == "!"` or `confidence == "low"` without a sentinel.
  flaggedForReview,

  /// An account not in the open account set was stripped to `null` rather than
  /// written into the form.
  invalidAccountStripped,
}

/// Non-blocking UI hint produced when a draft requires human category choice or
/// review before saving through the normal `preview -> create` pipeline.
@immutable
class TallySentinelNotice {
  const TallySentinelNotice({
    required this.kind,
    this.suggestedAccount,
    this.note,
    this.strippedAccounts = const [],
    this.candidateAccounts = const [],
  });

  final TallySentinelKind kind;

  /// Proposed Zhang account path when [kind] is [TallySentinelKind.proposeNew].
  final String? suggestedAccount;

  /// Optional model note explaining uncertainty.
  final String? note;

  /// Any non-open / hallucinated accounts that were safely stripped to `null`.
  final List<String> strippedAccounts;

  /// Nearest open accounts from the ledger to offer as quick-pick options.
  final List<Account> candidateAccounts;
}

/// Result of mapping a [TallyTransactionIr] into either a simple [EntryForm]
/// prefill or a lossless multi-leg [AdvancedDraft].
///
/// Mapping NEVER writes to the ledger or bypasses `POST /api/transactions/preview`.
sealed class TallyFormMappingResult {
  const TallyFormMappingResult({
    required this.intent,
    required this.changedFields,
    this.sentinelNotice,
    this.warnings = const [],
  });

  /// Preserved idempotency intent carried across simple/advanced transitions.
  final CreateIntent intent;

  /// Set of fields changed by this prefill relative to any previous draft.
  final Set<TallyFilledField> changedFields;

  /// Optional gentle banner notice for sentinels, `flag == "!"`, or stripped
  /// invalid accounts.
  final TallySentinelNotice? sentinelNotice;

  /// Soft validation warnings (e.g. Gate 2 numeric anchor warnings).
  final List<TallyValidationIssue> warnings;
}

/// Prefill target for the simple two-leg `NewTransactionScreen` (`EntryForm`).
@immutable
class TallySimpleFormMapping extends TallyFormMappingResult {
  const TallySimpleFormMapping({
    required this.form,
    required this.payee,
    required this.narration,
    required super.intent,
    required super.changedFields,
    super.sentinelNotice,
    super.warnings,
  });

  final EntryForm form;
  final String payee;
  final String narration;
}

/// Lossless target for `AdvancedEntryScreen` (`AdvancedDraft`), used for
/// `>= 3` legs, cross-currency `@`/`@@` conversions, multi-currency entries,
/// links/metas/comments, unbalanced drafts, or non-simple account combinations.
@immutable
class TallyAdvancedDraftMapping extends TallyFormMappingResult {
  const TallyAdvancedDraftMapping({
    required this.draft,
    required super.intent,
    required super.changedFields,
    super.sentinelNotice,
    super.warnings,
  });

  final AdvancedDraft draft;

  /// Builds navigation arguments carrying the exact same [CreateIntent].
  AdvancedEntryArgs toAdvancedEntryArgs() =>
      AdvancedEntryArgs(draft: draft, intent: intent);
}

/// Losslessly maps a [TallyTransactionIr] onto either a simple [EntryForm] or
/// an [AdvancedDraft], preserving [intent] and strictly refusing to place any
/// sentinel or non-open account name into a form field.
TallyFormMappingResult mapTallyIrToDraft(
  TallyTransactionIr ir, {
  required List<Account> accounts,
  required DateTime today,
  required CreateIntent intent,
  EntryForm? previousForm,
  String previousPayee = '',
  String previousNarration = '',
  TallyValidationReport? validationReport,
}) {
  final openAccounts = <String>{
    for (final acc in accounts)
      if (acc.isOpen) acc.name,
  };
  final normalizedTags = sanitizeTallyTags(ir.tags);
  final normalizedLinks = _sanitizeLinks(ir.links);
  final mappedDate = _resolveDraftDate(ir, today);
  final warnings = validationReport != null
      ? List<TallyValidationIssue>.unmodifiable(
          validationReport.issuesForGate('numeric_anchor'),
        )
      : const <TallyValidationIssue>[];

  final strippedAccounts = <String>[
    for (final p in ir.postings)
      if (!p.isSentinel && !openAccounts.contains(p.account)) p.account,
  ];

  // Determine whether this IR can be represented losslessly on the simple form.
  final simpleAttempt = _tryMapSimple(
    ir,
    accounts: accounts,
    openAccounts: openAccounts,
    mappedDate: mappedDate,
    normalizedTags: normalizedTags,
    strippedAccounts: strippedAccounts,
    previousForm: previousForm,
    previousPayee: previousPayee,
    previousNarration: previousNarration,
    intent: intent,
    warnings: warnings,
  );
  if (simpleAttempt != null) return simpleAttempt;

  // Otherwise route losslessly to AdvancedDraft carrying the same CreateIntent.
  return _mapToAdvanced(
    ir,
    accounts: accounts,
    openAccounts: openAccounts,
    mappedDate: mappedDate,
    normalizedTags: normalizedTags,
    normalizedLinks: normalizedLinks,
    strippedAccounts: strippedAccounts,
    intent: intent,
    warnings: warnings,
  );
}

TallySimpleFormMapping? _tryMapSimple(
  TallyTransactionIr ir, {
  required List<Account> accounts,
  required Set<String> openAccounts,
  required DateTime? mappedDate,
  required List<String> normalizedTags,
  required List<String> strippedAccounts,
  required EntryForm? previousForm,
  required String previousPayee,
  required String previousNarration,
  required CreateIntent intent,
  required List<TallyValidationIssue> warnings,
}) {
  if (ir.postings.length != 2) return null;
  if (ir.links.isNotEmpty || ir.meta.isNotEmpty) return null;

  final a = ir.postings[0];
  final b = ir.postings[1];
  if (a.unitPrice != null ||
      a.totalPrice != null ||
      b.unitPrice != null ||
      b.totalPrice != null) {
    return null;
  }
  if ((a.comment != null && a.comment!.trim().isNotEmpty) ||
      (b.comment != null && b.comment!.trim().isNotEmpty)) {
    return null;
  }
  if (a.currency != b.currency) return null;

  final amtA = Decimal.tryParse(a.amount);
  final amtB = Decimal.tryParse(b.amount);
  if (amtA == null || amtB == null) return null;
  if (amtA == Decimal.zero || amtA != -amtB) return null;

  final (source, target) = amtA < Decimal.zero ? (a, b) : (b, a);
  final absAmount = Decimal.parse(target.amount);
  final commodity = target.currency;

  final sourceOpen = openAccounts.contains(source.account);
  final targetOpen = openAccounts.contains(target.account);

  // Case 1: Both legs are real open accounts.
  if (sourceOpen && targetOpen) {
    final sourceType = AccountType.ofAccount(source.account);
    final targetType = AccountType.ofAccount(target.account);
    EntryMode? mode;
    if (targetType == AccountType.expenses &&
        EntryMode.expense.allowsFunding(source.account)) {
      mode = EntryMode.expense;
    } else if (sourceType == AccountType.income &&
        EntryMode.income.allowsFunding(target.account)) {
      mode = EntryMode.income;
    } else if (EntryMode.transfer.allowsFunding(source.account) &&
        EntryMode.transfer.allowsFunding(target.account) &&
        source.account != target.account) {
      mode = EntryMode.transfer;
    }
    if (mode == null) return null;

    var form = EntryForm(
      mode: mode,
      amount: AmountExpression.number(absAmount),
      commodity: commodity,
      funding: switch (mode) {
        EntryMode.expense => source.account,
        EntryMode.income => target.account,
        EntryMode.transfer => null,
      },
      fundingExplicit: mode != EntryMode.transfer,
      from: mode == EntryMode.transfer ? source.account : null,
      to: mode == EntryMode.transfer ? target.account : null,
      date: mappedDate,
      tags: List.unmodifiable(normalizedTags),
    );

    if (mode != EntryMode.transfer) {
      final categoryAcct = mode == EntryMode.expense
          ? target.account
          : source.account;
      final tree = CategoryTree.fromAccounts(accounts, mode.categoryRoot!);
      if (tree.locate(categoryAcct) == null) return null;
      form = form.withCategoryAccount(categoryAcct, tree);
    }

    final notice = (ir.flag == '!' || ir.confidence == 'low')
        ? TallySentinelNotice(
            kind: TallySentinelKind.flaggedForReview,
            suggestedAccount: ir.suggestedAccount,
            note: ir.note,
          )
        : null;

    return TallySimpleFormMapping(
      form: form,
      payee: ir.payee,
      narration: ir.narration,
      intent: intent,
      changedFields: _diffSimpleFields(
        previousForm: previousForm,
        nextForm: form,
        previousPayee: previousPayee,
        nextPayee: ir.payee,
        previousNarration: previousNarration,
        nextNarration: ir.narration,
      ),
      sentinelNotice: notice,
      warnings: warnings,
    );
  }

  // Case 2: One leg is an open funding account (Assets/Liabilities) and the
  // other leg is a sentinel (`__UNCERTAIN__` / `__PROPOSE_NEW__`) or an
  // invalid/closed category account. Keep the simple form, fill amount,
  // payee, narration, date, and funding account, leave category `null`, and
  // attach a gentle sentinel notice.
  if (sourceOpen &&
      EntryMode.expense.allowsFunding(source.account) &&
      !targetOpen) {
    final form = EntryForm(
      mode: EntryMode.expense,
      amount: AmountExpression.number(absAmount),
      commodity: commodity,
      category: null,
      categoryRequiresSub: false,
      subcategory: null,
      funding: source.account,
      fundingExplicit: true,
      date: mappedDate,
      tags: List.unmodifiable(normalizedTags),
    );
    final notice = _buildNotice(
      ir: ir,
      accounts: accounts,
      strippedAccounts: strippedAccounts,
      searchTypes: const {AccountType.expenses},
    );
    return TallySimpleFormMapping(
      form: form,
      payee: ir.payee,
      narration: ir.narration,
      intent: intent,
      changedFields: _diffSimpleFields(
        previousForm: previousForm,
        nextForm: form,
        previousPayee: previousPayee,
        nextPayee: ir.payee,
        previousNarration: previousNarration,
        nextNarration: ir.narration,
      ),
      sentinelNotice: notice,
      warnings: warnings,
    );
  }

  if (targetOpen &&
      EntryMode.income.allowsFunding(target.account) &&
      !sourceOpen) {
    final form = EntryForm(
      mode: EntryMode.income,
      amount: AmountExpression.number(absAmount),
      commodity: commodity,
      category: null,
      categoryRequiresSub: false,
      subcategory: null,
      funding: target.account,
      fundingExplicit: true,
      date: mappedDate,
      tags: List.unmodifiable(normalizedTags),
    );
    final notice = _buildNotice(
      ir: ir,
      accounts: accounts,
      strippedAccounts: strippedAccounts,
      searchTypes: const {AccountType.income},
    );
    return TallySimpleFormMapping(
      form: form,
      payee: ir.payee,
      narration: ir.narration,
      intent: intent,
      changedFields: _diffSimpleFields(
        previousForm: previousForm,
        nextForm: form,
        previousPayee: previousPayee,
        nextPayee: ir.payee,
        previousNarration: previousNarration,
        nextNarration: ir.narration,
      ),
      sentinelNotice: notice,
      warnings: warnings,
    );
  }

  // Case 3: Category leg is open (Expenses/Income) but funding leg was invalid
  // or a sentinel — still safely representable on the simple form with
  // funding cleared to null.
  if (targetOpen &&
      AccountType.ofAccount(target.account) == AccountType.expenses &&
      !sourceOpen) {
    final tree = CategoryTree.fromAccounts(accounts, AccountType.expenses);
    if (tree.locate(target.account) != null) {
      final form = EntryForm(
        mode: EntryMode.expense,
        amount: AmountExpression.number(absAmount),
        commodity: commodity,
        funding: null,
        fundingExplicit: false,
        date: mappedDate,
        tags: List.unmodifiable(normalizedTags),
      ).withCategoryAccount(target.account, tree);
      return TallySimpleFormMapping(
        form: form,
        payee: ir.payee,
        narration: ir.narration,
        intent: intent,
        changedFields: _diffSimpleFields(
          previousForm: previousForm,
          nextForm: form,
          previousPayee: previousPayee,
          nextPayee: ir.payee,
          previousNarration: previousNarration,
          nextNarration: ir.narration,
        ),
        sentinelNotice: _buildNotice(
          ir: ir,
          accounts: accounts,
          strippedAccounts: strippedAccounts,
          searchTypes: const {AccountType.assets, AccountType.liabilities},
        ),
        warnings: warnings,
      );
    }
  }

  return null;
}

TallyAdvancedDraftMapping _mapToAdvanced(
  TallyTransactionIr ir, {
  required List<Account> accounts,
  required Set<String> openAccounts,
  required DateTime? mappedDate,
  required List<String> normalizedTags,
  required List<String> normalizedLinks,
  required List<String> strippedAccounts,
  required CreateIntent intent,
  required List<TallyValidationIssue> warnings,
}) {
  final postings = <PostingDraft>[
    for (var i = 0; i < ir.postings.length; i++)
      PostingDraft(
        key: i,
        // Never write a sentinel or closed/non-existent account into a draft.
        account: openAccounts.contains(ir.postings[i].account)
            ? ir.postings[i].account
            : null,
        amount: ir.postings[i].amount,
        commodity: ir.postings[i].currency,
        price: ir.postings[i].zhangPriceText ?? '',
        comment: ir.postings[i].comment ?? '',
      ),
  ];

  final metas = <Meta>[
    for (final entry in ir.meta.entries) Meta(entry.key, entry.value),
  ];

  final draft = AdvancedDraft(
    datetime: mappedDate,
    flag: tallyValidFlags.contains(ir.flag)
        ? ir.flag
        : TransactionFlag.complete,
    payee: ir.payee,
    narration: ir.narration,
    tags: List.unmodifiable(normalizedTags),
    links: List.unmodifiable(normalizedLinks),
    metas: List.unmodifiable(metas),
    postings: List.unmodifiable(postings),
  );

  final changed = <TallyFilledField>{
    TallyFilledField.postings,
    if (mappedDate != null) TallyFilledField.date,
    if (ir.payee.isNotEmpty) TallyFilledField.payee,
    if (ir.narration.isNotEmpty) TallyFilledField.narration,
    if (normalizedTags.isNotEmpty) TallyFilledField.tags,
    if (normalizedLinks.isNotEmpty) TallyFilledField.links,
    if (metas.isNotEmpty) TallyFilledField.metas,
    if (draft.flag != TransactionFlag.complete) TallyFilledField.flag,
  };

  final notice = _buildNotice(
    ir: ir,
    accounts: accounts,
    strippedAccounts: strippedAccounts,
    searchTypes: const {
      AccountType.expenses,
      AccountType.income,
      AccountType.assets,
      AccountType.liabilities,
      AccountType.equity,
    },
  );

  return TallyAdvancedDraftMapping(
    draft: draft,
    intent: intent,
    changedFields: Set.unmodifiable(changed),
    sentinelNotice: notice,
    warnings: warnings,
  );
}

TallySentinelNotice? _buildNotice({
  required TallyTransactionIr ir,
  required List<Account> accounts,
  required List<String> strippedAccounts,
  required Set<AccountType> searchTypes,
}) {
  final sentinels = ir.sentinelAccountsUsed;
  final TallySentinelKind? kind;
  if (sentinels.contains(tallyProposeNewAccount)) {
    kind = TallySentinelKind.proposeNew;
  } else if (sentinels.contains(tallyUncertainAccount)) {
    kind = TallySentinelKind.uncertain;
  } else if (strippedAccounts.isNotEmpty) {
    kind = TallySentinelKind.invalidAccountStripped;
  } else if (ir.flag == '!' || ir.confidence == 'low') {
    kind = TallySentinelKind.flaggedForReview;
  } else {
    kind = null;
  }
  if (kind == null) return null;

  final query = _candidateSearchQuery(ir, strippedAccounts);
  final candidates = query.isNotEmpty
      ? searchAccounts(accounts, query, searchTypes).take(5).toList()
      : const <Account>[];

  return TallySentinelNotice(
    kind: kind,
    suggestedAccount: ir.suggestedAccount,
    note: ir.note,
    strippedAccounts: List.unmodifiable(strippedAccounts),
    candidateAccounts: List.unmodifiable(candidates),
  );
}

String _candidateSearchQuery(
  TallyTransactionIr ir,
  List<String> strippedAccounts,
) {
  final suggested = ir.suggestedAccount;
  if (suggested != null && suggested.contains(':')) {
    final segments = suggested.split(':');
    if (segments.length >= 2) return segments[1];
  }
  if (strippedAccounts.isNotEmpty && strippedAccounts.first.contains(':')) {
    final segments = strippedAccounts.first.split(':');
    if (segments.length >= 2) return segments.last;
  }
  return ir.payee.trim();
}

/// Resolves [ir.date] + [ir.time] into a naive ledger wall-clock `DateTime`:
/// * Explicit `time` -> exact `YYYY-MM-DD HH:MM[:SS]`.
/// * No `time` and `date == today` -> `null` (so saving uses ledger "now").
/// * No `time` and `date != today` -> noon `12:00` (matching `_pickDate`).
DateTime? _resolveDraftDate(TallyTransactionIr ir, DateTime today) {
  final parsedDate = ZhangDates.tryParseDate(ir.date);
  if (parsedDate == null) return null;
  final timeStr = ir.time;
  if (timeStr != null && timeStr.isNotEmpty) {
    final parts = timeStr.split(':').map(int.tryParse).toList(growable: false);
    if (parts.length >= 2 && parts[0] != null && parts[1] != null) {
      final ss = parts.length >= 3 ? (parts[2] ?? 0) : 0;
      return DateTime(
        parsedDate.year,
        parsedDate.month,
        parsedDate.day,
        parts[0]!,
        parts[1]!,
        ss,
      );
    }
  }
  if (ZhangDates.isSameDay(parsedDate, today)) return null;
  return DateTime(parsedDate.year, parsedDate.month, parsedDate.day, 12, 0);
}

List<String> _sanitizeLinks(List<String> rawLinks) {
  final out = <String>[];
  for (final link in rawLinks) {
    for (final cleaned in parseLinks(link)) {
      if (!out.contains(cleaned)) out.add(cleaned);
    }
  }
  return out;
}

Set<TallyFilledField> _diffSimpleFields({
  required EntryForm? previousForm,
  required EntryForm nextForm,
  required String previousPayee,
  required String nextPayee,
  required String previousNarration,
  required String nextNarration,
}) {
  final prev = previousForm ?? const EntryForm();
  final changed = <TallyFilledField>{};
  if (nextForm.mode != prev.mode) changed.add(TallyFilledField.mode);
  if (nextForm.amount != prev.amount) changed.add(TallyFilledField.amount);
  if (nextForm.commodity != prev.commodity) {
    changed.add(TallyFilledField.commodity);
  }
  if (nextForm.category != prev.category) {
    changed.add(TallyFilledField.category);
  }
  if (nextForm.subcategory != prev.subcategory) {
    changed.add(TallyFilledField.subcategory);
  }
  if (nextForm.funding != prev.funding) changed.add(TallyFilledField.funding);
  if (nextForm.from != prev.from) changed.add(TallyFilledField.from);
  if (nextForm.to != prev.to) changed.add(TallyFilledField.to);
  if (nextForm.date != prev.date) changed.add(TallyFilledField.date);
  if (nextPayee != previousPayee) changed.add(TallyFilledField.payee);
  if (nextNarration != previousNarration) {
    changed.add(TallyFilledField.narration);
  }
  if (!listEquals(nextForm.tags, prev.tags)) changed.add(TallyFilledField.tags);
  return Set.unmodifiable(changed);
}
