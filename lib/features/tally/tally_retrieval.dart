import 'dart:math' as math;

import 'package:decimal/decimal.dart';
import 'package:flutter/foundation.dart';

import '../../core/utils/dates.dart';
import '../../data/models/account.dart';
import '../transaction_new/transaction_history.dart';
import 'tally_models.dart';

/// Maximum number of active accounts injected verbatim into the static
/// KV-cached system prompt before n-gram pruning kicks in.
const tallyMaxInlineAccounts = 150;

/// Default candidate cap when pruning large Charts of Accounts (>150 open
/// accounts).
const tallyDefaultRecallTopK = 50;

/// Default minimum similarity threshold for injecting historical few-shot
/// examples into the user prompt (protects `__PROPOSE_NEW__` recall).
const tallyDefaultFewShotMinScore = 0.45;

/// Default maximum number of historical few-shot examples injected per query.
const tallyDefaultFewShotTopK = 2;

final _wordRe = RegExp(r'[a-z0-9]+');
final _nonSpaceRunRe = RegExp(
  r'''[^\s:/\-_.,;()\[\]{}"'`~!?@#$%^&*+=|\\<>]+''',
  unicode: true,
);

/// Pure-Dart NFKC subset normalizer covering fullwidth ASCII/digits/symbols,
/// CJK spaces, fullwidth currency signs, and Japanese halfwidth katakana
/// (including dakuten/handakuten composition on thermal receipts).
String normalizeNfkc(String input) {
  if (input.isEmpty) return input;
  final runes = input.runes.toList(growable: false);
  final buf = StringBuffer();
  for (var i = 0; i < runes.length; i++) {
    final code = runes[i];
    // Fullwidth ASCII forms U+FF01..U+FF5E -> U+0021..U+007E
    if (code >= 0xFF01 && code <= 0xFF5E) {
      buf.writeCharCode(code - 0xFEE0);
      continue;
    }
    // Ideographic space & NBSP -> ASCII space
    if (code == 0x3000 || code == 0x00A0) {
      buf.writeCharCode(0x0020);
      continue;
    }
    // Fullwidth currency & punctuation U+FFE0..U+FFE6
    final fullwidthCompat = _fullwidthCompatMap[code];
    if (fullwidthCompat != null) {
      buf.write(fullwidthCompat);
      continue;
    }
    // Halfwidth katakana U+FF61..U+FF9F with dakuten/handakuten composition
    if (code >= 0xFF61 && code <= 0xFF9F) {
      final next = (i + 1 < runes.length) ? runes[i + 1] : 0;
      if (next == 0xFF9E) {
        final voiced = _halfwidthVoiced[code];
        if (voiced != null) {
          buf.write(voiced);
          i++;
          continue;
        }
      } else if (next == 0xFF9F) {
        final semiVoiced = _halfwidthSemiVoiced[code];
        if (semiVoiced != null) {
          buf.write(semiVoiced);
          i++;
          continue;
        }
      }
      final mapped = _halfwidthKatakana[code];
      if (mapped != null) {
        buf.write(mapped);
        continue;
      }
    }
    buf.writeCharCode(code);
  }
  return buf.toString();
}

const _fullwidthCompatMap = <int, String>{
  0xFFE0: '\u00A2', // ¢
  0xFFE1: '\u00A3', // £
  0xFFE2: '\u00AC', // ¬
  0xFFE3: ' \u0304', // macron compatibility
  0xFFE4: '\u00A6', // ¦
  0xFFE5: '\u00A5', // ¥
  0xFFE6: '\u20A9', // ₩
};

const _halfwidthKatakana = <int, String>{
  0xFF61: '。',
  0xFF62: '「',
  0xFF63: '」',
  0xFF64: '、',
  0xFF65: '・',
  0xFF66: 'ヲ',
  0xFF67: 'ァ',
  0xFF68: 'ィ',
  0xFF69: 'ゥ',
  0xFF6A: 'ェ',
  0xFF6B: 'ォ',
  0xFF6C: 'ャ',
  0xFF6D: 'ュ',
  0xFF6E: 'ョ',
  0xFF6F: 'ッ',
  0xFF70: 'ー',
  0xFF71: 'ア',
  0xFF72: 'イ',
  0xFF73: 'ウ',
  0xFF74: 'エ',
  0xFF75: 'オ',
  0xFF76: 'カ',
  0xFF77: 'キ',
  0xFF78: 'ク',
  0xFF79: 'ケ',
  0xFF7A: 'コ',
  0xFF7B: 'サ',
  0xFF7C: 'シ',
  0xFF7D: 'ス',
  0xFF7E: 'セ',
  0xFF7F: 'ソ',
  0xFF80: 'タ',
  0xFF81: 'チ',
  0xFF82: 'ツ',
  0xFF83: 'テ',
  0xFF84: 'ト',
  0xFF85: 'ナ',
  0xFF86: 'ニ',
  0xFF87: 'ヌ',
  0xFF88: 'ネ',
  0xFF89: 'ノ',
  0xFF8A: 'ハ',
  0xFF8B: 'ヒ',
  0xFF8C: 'フ',
  0xFF8D: 'ヘ',
  0xFF8E: 'ホ',
  0xFF8F: 'マ',
  0xFF90: 'ミ',
  0xFF91: 'ム',
  0xFF92: 'メ',
  0xFF93: 'モ',
  0xFF94: 'ヤ',
  0xFF95: 'ユ',
  0xFF96: 'ヨ',
  0xFF97: 'ラ',
  0xFF98: 'リ',
  0xFF99: 'ル',
  0xFF9A: 'レ',
  0xFF9B: 'ロ',
  0xFF9C: 'ワ',
  0xFF9D: 'ン',
  0xFF9E: '゛',
  0xFF9F: '゜',
};

const _halfwidthVoiced = <int, String>{
  0xFF73: 'ヴ',
  0xFF76: 'ガ',
  0xFF77: 'ギ',
  0xFF78: 'グ',
  0xFF79: 'ゲ',
  0xFF7A: 'ゴ',
  0xFF7B: 'ザ',
  0xFF7C: 'ジ',
  0xFF7D: 'ズ',
  0xFF7E: 'ゼ',
  0xFF7F: 'ゾ',
  0xFF80: 'ダ',
  0xFF81: 'ヂ',
  0xFF82: 'ヅ',
  0xFF83: 'デ',
  0xFF84: 'ド',
  0xFF8A: 'バ',
  0xFF8B: 'ビ',
  0xFF8C: 'ブ',
  0xFF8D: 'ベ',
  0xFF8E: 'ボ',
};

const _halfwidthSemiVoiced = <int, String>{
  0xFF8A: 'パ',
  0xFF8B: 'ピ',
  0xFF8C: 'プ',
  0xFF8D: 'ペ',
  0xFF8E: 'ポ',
};

/// Extracts multilingual lexical word + Unicode character 2/3-gram features.
///
/// Mirrors `zhang_ai.retrieval.multilingual_features` across English, Chinese,
/// Japanese (Kanji/Kana), and mixed strings completely offline.
Map<String, int> tallyMultilingualFeatures(String text) {
  final norm = normalizeNfkc(text).toLowerCase();
  final feats = <String, int>{};

  for (final match in _wordRe.allMatches(norm)) {
    final key = 'w:${match.group(0)!}';
    feats[key] = (feats[key] ?? 0) + 1;
  }

  for (final match in _nonSpaceRunRe.allMatches(norm)) {
    final run = match.group(0)!;
    final chars = run.runes.map(String.fromCharCode).toList(growable: false);
    final n = chars.length;
    if (n == 1) {
      final key = 'c1:${chars[0]}';
      feats[key] = (feats[key] ?? 0) + 1;
      continue;
    }
    for (var i = 0; i < n - 1; i++) {
      final key = 'c2:${chars[i]}${chars[i + 1]}';
      feats[key] = (feats[key] ?? 0) + 1;
    }
    for (var i = 0; i < n - 2; i++) {
      final key = 'c3:${chars[i]}${chars[i + 1]}${chars[i + 2]}';
      feats[key] = (feats[key] ?? 0) + 1;
    }
  }

  return feats;
}

double _cosineCounter(
  Map<String, int> a,
  Map<String, int> b, [
  Map<String, double>? idf,
]) {
  if (a.isEmpty || b.isEmpty) return 0.0;
  var small = a;
  var large = b;
  if (small.length > large.length) {
    small = b;
    large = a;
  }

  var dot = 0.0;
  for (final entry in small.entries) {
    final vb = large[entry.key];
    if (vb != null && vb != 0) {
      final w = idf != null ? (idf[entry.key] ?? 1.0) : 1.0;
      dot += (entry.value * w) * (vb * w);
    }
  }
  if (dot <= 0.0) return 0.0;

  var sumA = 0.0;
  for (final entry in a.entries) {
    final w = idf != null ? (idf[entry.key] ?? 1.0) : 1.0;
    final weighted = entry.value * w;
    sumA += weighted * weighted;
  }
  var sumB = 0.0;
  for (final entry in b.entries) {
    final w = idf != null ? (idf[entry.key] ?? 1.0) : 1.0;
    final weighted = entry.value * w;
    sumB += weighted * weighted;
  }
  final normA = math.sqrt(sumA);
  final normB = math.sqrt(sumB);
  if (normA == 0.0 || normB == 0.0) return 0.0;
  return dot / (normA * normB);
}

double _amountProximity(String? aStr, String? bStr, {double sigma = 1.5}) {
  if (aStr == null || aStr.isEmpty || bStr == null || bStr.isEmpty) return 0.0;
  final aDec = Decimal.tryParse(aStr);
  final bDec = Decimal.tryParse(bStr);
  if (aDec == null || bDec == null) return 0.0;
  final a = aDec.abs().toDouble();
  final b = bDec.abs().toDouble();
  final diff = (math.log(1.0 + a) - math.log(1.0 + b)).abs();
  return math.exp(-diff / sigma);
}

/// Confirmed historical transaction used for offline few-shot retrieval and
/// large Chart-of-Accounts enrichment.
@immutable
class TallyFewShotExample {
  const TallyFewShotExample({
    required this.entryId,
    required this.date,
    required this.rawText,
    required this.payee,
    this.narration = '',
    this.sourceAccount = '',
    this.amount = '',
    this.currency = '',
    this.targetAccounts = const [],
    this.irDict,
  });

  /// Adapts a cached in-memory [HistoryEntry] from `transactionHistoryProvider`
  /// into a [TallyFewShotExample] with a canonical 12-key `irDict`.
  factory TallyFewShotExample.fromHistoryEntry(
    HistoryEntry entry, {
    required String entryId,
    String? rawText,
  }) {
    final dateStr = ZhangDates.toIsoDate(entry.datetime);
    String sourceAccount = '';
    for (final p in entry.postings) {
      final type = p.type;
      if (type == AccountType.assets || type == AccountType.liabilities) {
        sourceAccount = p.account;
        break;
      }
    }
    final targetAccounts = <String>[
      for (final p in entry.postings)
        if (p.account != sourceAccount) p.account,
    ];
    final primaryPosting = entry.postings.isNotEmpty
        ? entry.postings.first
        : null;
    final amountStr = primaryPosting?.number.toString() ?? '0';
    final currencyStr = primaryPosting?.commodity ?? '';

    final synthesizedText =
        rawText ??
        [
          if (entry.payee.trim().isNotEmpty) entry.payee.trim(),
          if (entry.narration.trim().isNotEmpty) entry.narration.trim(),
          if (primaryPosting != null)
            '${primaryPosting.number.abs()} ${primaryPosting.commodity}',
        ].join(' ');

    final ir = TallyTransactionIr(
      date: dateStr,
      time: null,
      flag: '*',
      payee: entry.payee,
      narration: entry.narration,
      postings: [
        for (final p in entry.postings)
          TallyPostingIr(
            account: p.account,
            amount: p.number.toString(),
            currency: p.commodity,
          ),
      ],
      tags: entry.tags,
      links: const [],
      meta: const {},
      confidence: 'high',
      suggestedAccount: null,
      note: null,
    );

    return TallyFewShotExample(
      entryId: entryId,
      date: dateStr,
      rawText: synthesizedText,
      payee: entry.payee,
      narration: entry.narration,
      sourceAccount: sourceAccount,
      amount: amountStr,
      currency: currencyStr,
      targetAccounts: List.unmodifiable(
        targetAccounts.isNotEmpty
            ? targetAccounts
            : [for (final p in entry.postings) p.account],
      ),
      irDict: ir.toGbnfMap(stripMeta: true),
    );
  }

  final String entryId;
  final String date;
  final String rawText;
  final String payee;
  final String narration;
  final String sourceAccount;
  final String amount;
  final String currency;
  final List<String> targetAccounts;

  /// Optional full 12-key GBNF-ordered JSON IR map; when absent or empty,
  /// `buildTallyUserPrompt` falls back to the compact summary format.
  final Map<String, Object?>? irDict;

  /// Builds the fallback output map matching `zhang_ai.llm.build_user_prompt`
  /// when [irDict] is empty/null.
  Map<String, Object?> toPromptOutputMap() {
    if (irDict != null && irDict!.isNotEmpty) return irDict!;
    return <String, Object?>{
      'date': date,
      'payee': payee,
      'narration': narration,
      'target_accounts': targetAccounts,
      'amount': amount,
      'currency': currency,
    };
  }
}

/// Ranked few-shot match returned by [retrieveTallyFewShot].
@immutable
class TallyFewShotMatch {
  const TallyFewShotMatch({required this.entry, required this.score});

  final TallyFewShotExample entry;
  final double score;
}

/// Retrieves Top-K similar confirmed transactions from [history].
///
/// Defaults to `topK = 2` and `minScore = 0.45` so low-similarity history does
/// not dilute `__PROPOSE_NEW__` rejection accuracy.
List<TallyFewShotMatch> retrieveTallyFewShot(
  String queryText,
  List<TallyFewShotExample> history, {
  String payee = '',
  String sourceAccount = '',
  String? amount,
  String? currency,
  Iterable<String>? activeAccounts,
  int topK = tallyDefaultFewShotTopK,
  double minScore = tallyDefaultFewShotMinScore,
}) {
  if (history.isEmpty || topK <= 0) return const [];

  final activeSet = activeAccounts?.toSet();
  final textFeats = <Map<String, int>>[];
  final payeeFeats = <Map<String, int>>[];
  final df = <String, int>{};

  for (final entry in history) {
    final tFeat = tallyMultilingualFeatures(
      '${entry.rawText} ${entry.payee} ${entry.narration}',
    );
    final pFeat = tallyMultilingualFeatures(entry.payee);
    textFeats.add(tFeat);
    payeeFeats.add(pFeat);
    for (final k in tFeat.keys) {
      df[k] = (df[k] ?? 0) + 1;
    }
  }

  final n = math.max(history.length, 1);
  final idf = <String, double>{
    for (final e in df.entries)
      e.key: math.log((n + 1.0) / (e.value + 1.0)) + 1.0,
  };

  final qTextFeats = tallyMultilingualFeatures('$queryText $payee');
  final qPayeeFeats = tallyMultilingualFeatures(
    payee.isNotEmpty ? payee : queryText,
  );

  final matches = <TallyFewShotMatch>[];
  for (var i = 0; i < history.length; i++) {
    final entry = history[i];
    if (activeSet != null && !_entryAccountsAreActive(entry, activeSet)) {
      continue;
    }

    final textSim = _cosineCounter(qTextFeats, textFeats[i], idf);
    final payeeSim = _cosineCounter(qPayeeFeats, payeeFeats[i], idf);
    final lexicalScore = 0.65 * textSim + 0.35 * payeeSim;

    final srcBonus =
        (sourceAccount.isNotEmpty && entry.sourceAccount == sourceAccount)
        ? 1.0
        : 0.0;
    final amtProx =
        (amount != null &&
            amount.isNotEmpty &&
            (currency == null ||
                currency.isEmpty ||
                currency == entry.currency))
        ? _amountProximity(amount, entry.amount)
        : 0.0;

    final score = 0.80 * lexicalScore + 0.10 * srcBonus + 0.10 * amtProx;
    if (score >= minScore) {
      matches.add(TallyFewShotMatch(entry: entry, score: score));
    }
  }

  matches.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    final byDate = compareCodePoints(a.entry.date, b.entry.date);
    if (byDate != 0) return byDate;
    return compareCodePoints(a.entry.entryId, b.entry.entryId);
  });
  return matches.take(topK).toList(growable: false);
}

/// Checks whether a cached [HistoryEntry] can be reconstructed into a valid,
/// balanced few-shot example (at least 2 postings, non-empty accounts and
/// commodities, non-zero, and exact per-currency balance to 0).
bool isValidTallyHistoryExample(HistoryEntry entry) {
  if (entry.postings.length < 2) return false;
  final sums = <String, Decimal>{};
  var allZero = true;
  for (final p in entry.postings) {
    if (p.account.trim().isEmpty || p.commodity.trim().isEmpty) return false;
    if (p.number != Decimal.zero) allZero = false;
    sums[p.commodity] = (sums[p.commodity] ?? Decimal.zero) + p.number;
  }
  if (allZero) return false;
  return sums.values.every((residual) => residual == Decimal.zero);
}

/// Converts valid, balanced [HistoryEntry] items into [TallyFewShotExample]s,
/// skipping incomplete or unbalanced entries (e.g. cross-currency or
/// auto-balanced entries whose price/leg is not carried in [HistoryEntry]).
List<TallyFewShotExample> buildTallyFewShotExamplesFromHistory(
  List<HistoryEntry> history,
) => [
  for (var i = 0; i < history.length; i++)
    if (isValidTallyHistoryExample(history[i]))
      TallyFewShotExample.fromHistoryEntry(history[i], entryId: 'hist-$i'),
];

bool _entryAccountsAreActive(TallyFewShotExample entry, Set<String> activeSet) {
  if (entry.sourceAccount.isNotEmpty &&
      !activeSet.contains(entry.sourceAccount)) {
    return false;
  }
  if (entry.targetAccounts.isNotEmpty &&
      !entry.targetAccounts.every(activeSet.contains)) {
    return false;
  }
  final postings = entry.irDict?['postings'];
  if (postings is List) {
    for (final item in postings) {
      if (item is Map) {
        final acct = item['account'];
        if (acct is String && !activeSet.contains(acct)) return false;
      }
    }
  }
  return true;
}

/// Convenience wrapper that builds [TallyFewShotExample]s directly from
/// `transactionHistoryProvider` [HistoryEntry] items and retrieves Top-K
/// high-similarity matches.
List<TallyFewShotMatch> retrieveTallyFewShotFromHistory(
  String queryText,
  List<HistoryEntry> history, {
  String payee = '',
  String sourceAccount = '',
  String? amount,
  String? currency,
  Iterable<String>? activeAccounts,
  int topK = tallyDefaultFewShotTopK,
  double minScore = tallyDefaultFewShotMinScore,
}) {
  if (history.isEmpty || topK <= 0) return const [];
  final examples = buildTallyFewShotExamplesFromHistory(history);
  return retrieveTallyFewShot(
    queryText,
    examples,
    payee: payee,
    sourceAccount: sourceAccount,
    amount: amount,
    currency: currency,
    activeAccounts: activeAccounts,
    topK: topK,
    minScore: minScore,
  );
}

/// Selects candidate active accounts for prompt injection and GBNF compilation.
///
/// * When `uniqueAccounts.length <= maxInlineAccounts` (default `150`), returns
///   **every** active account in deterministic Unicode code-point sort order so
///   the system prompt remains 100% static across transactions for KV prefix
///   caching.
/// * When `uniqueAccounts.length > maxInlineAccounts`, scores accounts by
///   character 2/3-gram cosine similarity against account path + optional alias
///   notes + historical payees, and guarantees that [sourceAccount] and
///   fallback funding accounts (`Assets:` / `Liabilities:`) stay in the Top-K
///   subset (default `50`).
List<String> recallTallyAccounts(
  String queryText,
  Iterable<String> activeAccounts, {
  Map<String, String>? accountNotes,
  List<TallyFewShotExample> history = const [],
  String sourceAccount = '',
  List<String> fallbackFundingAccounts = const [],
  int maxInlineAccounts = tallyMaxInlineAccounts,
  int topK = tallyDefaultRecallTopK,
}) {
  final uniqueAccounts =
      activeAccounts
          .map((a) => a.trim())
          .where((a) => a.isNotEmpty)
          .toSet()
          .toList()
        ..sort(compareCodePoints);

  if (uniqueAccounts.length <= maxInlineAccounts ||
      uniqueAccounts.length <= topK) {
    return uniqueAccounts;
  }

  final qFeats = tallyMultilingualFeatures(queryText);

  final acctPayees = <String, List<String>>{};
  for (final entry in history) {
    for (final acct in entry.targetAccounts) {
      acctPayees.putIfAbsent(acct, () => <String>[]).add(entry.payee);
    }
  }

  final fewShot = retrieveTallyFewShot(
    queryText,
    history,
    sourceAccount: sourceAccount,
    activeAccounts: uniqueAccounts,
    topK: 5,
    minScore: 0.05,
  );
  final historyBoost = <String, double>{};
  for (final match in fewShot) {
    for (final acct in match.entry.targetAccounts) {
      final prev = historyBoost[acct] ?? 0.0;
      if (match.score > prev) historyBoost[acct] = match.score;
    }
  }

  final scored = <(double, String)>[];
  for (final acct in uniqueAccounts) {
    final profileParts = <String>[acct.replaceAll(':', ' ')];
    final note = accountNotes?[acct];
    if (note != null && note.isNotEmpty) {
      profileParts.add(note);
    }
    final payees = acctPayees[acct];
    if (payees != null && payees.isNotEmpty) {
      profileParts.addAll(payees.take(8));
    }
    final profileText = profileParts.join(' ');
    final lexSim = _cosineCounter(
      qFeats,
      tallyMultilingualFeatures(profileText),
    );
    final histSim = historyBoost[acct] ?? 0.0;
    var score = 0.55 * lexSim + 0.45 * histSim;
    if (sourceAccount.isNotEmpty && acct == sourceAccount) {
      score += 2.0;
    }
    scored.add((score, acct));
  }

  scored.sort((a, b) {
    final byScore = b.$1.compareTo(a.$1);
    if (byScore != 0) return byScore;
    return compareCodePoints(a.$2, b.$2);
  });

  final selected = <String>[for (final item in scored.take(topK)) item.$2];
  final selectedSet = selected.toSet();
  final uniqueSet = uniqueAccounts.toSet();

  // Preserve guaranteed fallback funding accounts (e.g. default/recent
  // Assets/Liabilities accounts) up to 5 entries without exceeding topK.
  final guaranteedFunding = <String>[
    if (sourceAccount.isNotEmpty &&
        uniqueSet.contains(sourceAccount) &&
        !selectedSet.contains(sourceAccount))
      sourceAccount,
    for (final acct in fallbackFundingAccounts)
      if (uniqueSet.contains(acct) &&
          _isFundingAccount(acct) &&
          !selectedSet.contains(acct))
        acct,
  ];

  // Ensure at least one Assets/Liabilities funding account is always present.
  if (!selected.any(_isFundingAccount) && guaranteedFunding.isEmpty) {
    for (final item in scored) {
      if (_isFundingAccount(item.$2)) {
        guaranteedFunding.add(item.$2);
        if (guaranteedFunding.length >= 3) break;
      }
    }
  }

  final cappedGuaranteed = guaranteedFunding.take(5).toList(growable: false);
  if (cappedGuaranteed.isNotEmpty) {
    final keepCount = math.max(0, topK - cappedGuaranteed.length);
    final trimmed = <String>[...selected.take(keepCount), ...cappedGuaranteed];
    final dedup = trimmed.toSet().toList()..sort(compareCodePoints);
    return dedup;
  }

  selected.sort(compareCodePoints);
  return selected;
}

bool _isFundingAccount(String account) =>
    account.startsWith('Assets:') || account.startsWith('Liabilities:');

/// Resolves the `source_account` hint for `CONTEXT:` by checking whether
/// [rawText] explicitly mentions an open `Assets:` or `Liabilities:` account
/// (by full name, alias, or last segment), falling back to [defaultFunding].
String? resolveTallySourceAccount(
  String rawText,
  Iterable<TallyAccountContext> accounts, {
  String? defaultFunding,
}) {
  final normText = normalizeNfkc(rawText).toLowerCase();
  final fundingAccounts = [
    for (final a in accounts)
      if (a.isOpen && _isFundingAccount(a.name)) a,
  ]..sort((a, b) => compareCodePoints(a.name, b.name));

  String? bestMatch;
  var bestLen = 0;

  void consider(String accountName, String needle) {
    final cleaned = normalizeNfkc(needle).trim().toLowerCase();
    if (cleaned.length < 2) return;
    if (normText.contains(cleaned) && cleaned.length > bestLen) {
      bestLen = cleaned.length;
      bestMatch = accountName;
    }
  }

  for (final acc in fundingAccounts) {
    consider(acc.name, acc.name);
    if (acc.alias != null) consider(acc.name, acc.alias!);
    final segments = acc.name.split(':');
    if (segments.length >= 2) {
      consider(acc.name, segments.last);
    }
  }

  if (bestMatch != null) return bestMatch;

  // Fallback: match a leading 2-char CJK alias prefix (e.g. alias "微信零钱"
  // against input "微信买咖啡") only when it uniquely identifies one funding
  // account.
  final prefixMatches = <String>{};
  for (final acc in fundingAccounts) {
    final alias = acc.alias;
    if (alias == null) continue;
    final normAlias = normalizeNfkc(alias).trim().toLowerCase();
    final runes = normAlias.runes.toList(growable: false);
    if (runes.length >= 3 && runes[0] > 0x7F && runes[1] > 0x7F) {
      final prefix2 = String.fromCharCodes(runes.take(2));
      if (normText.contains(prefix2)) {
        prefixMatches.add(acc.name);
      }
    }
  }
  if (prefixMatches.length == 1) return prefixMatches.single;

  if (defaultFunding != null &&
      fundingAccounts.any((a) => a.name == defaultFunding)) {
    return defaultFunding;
  }
  return null;
}
