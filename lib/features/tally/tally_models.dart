import 'dart:convert';

import 'package:decimal/decimal.dart';
import 'package:flutter/foundation.dart';

import '../../data/models/account.dart';

/// Sentinel account indicating that the category is genuinely ambiguous
/// (e.g. a convenience store or marketplace total without itemized details).
const tallyUncertainAccount = '__UNCERTAIN__';

/// Sentinel account indicating that no open account covers the category and
/// [TallyTransactionIr.suggestedAccount] proposes a candidate path.
const tallyProposeNewAccount = '__PROPOSE_NEW__';

/// All sentinel account names accepted during constrained decoding.
const tallySentinelAccounts = <String>{
  tallyUncertainAccount,
  tallyProposeNewAccount,
};

/// Top-level Zhang account roots.
const tallyAccountRoots = <String>[
  'Assets',
  'Liabilities',
  'Equity',
  'Income',
  'Expenses',
];

/// Valid transaction flags in the TransactionIR contract.
const tallyValidFlags = <String>{'*', '!'};

/// Valid confidence levels in the TransactionIR contract.
const tallyValidConfidences = <String>{'high', 'medium', 'low'};

/// Input channel passed in the `CONTEXT:` section of the user prompt.
enum TallyChannel {
  /// Natural-language single-line entry or dictated text.
  freeform('freeform'),

  /// Offline OCR text extracted from a camera receipt or invoice image.
  receiptOcr('receipt_ocr'),

  /// Bank/card SMS or email notification pasted from the clipboard.
  emailSms('email_sms'),

  /// Compact bank statement / feed line.
  bankFeed('bank_feed');

  const TallyChannel(this.wire);

  /// Exact lowercase token expected by the trained model prompt contract.
  final String wire;

  static TallyChannel fromWire(String? value) {
    for (final channel in values) {
      if (channel.wire == value) return channel;
    }
    return TallyChannel.freeform;
  }
}

/// Open-account metadata passed into prompt construction, account recall, and
/// GBNF compilation.
@immutable
class TallyAccountContext {
  const TallyAccountContext({
    required this.name,
    this.alias,
    this.currencies = const [],
    this.isOpen = true,
  });

  factory TallyAccountContext.fromAccount(Account account) {
    final trimmedAlias = account.alias?.trim();
    final currencySet = <String>{
      for (final code in account.amount.detail.keys)
        if (code.trim().isNotEmpty) code.trim(),
      if (account.amount.calculated.commodity.trim().isNotEmpty)
        account.amount.calculated.commodity.trim(),
    };
    final sortedCurrencies = currencySet.toList()..sort(compareCodePoints);
    return TallyAccountContext(
      name: account.name,
      alias: (trimmedAlias != null && trimmedAlias.isNotEmpty)
          ? trimmedAlias
          : null,
      currencies: List.unmodifiable(sortedCurrencies),
      isOpen: account.isOpen,
    );
  }

  /// Full colon-delimited Zhang account name (e.g. `Assets:Bank:CMB`).
  final String name;

  /// Optional human-friendly alias from the account's metadata.
  final String? alias;

  /// Currencies currently held or associated with this account.
  final List<String> currencies;

  /// Whether the account is open and eligible for new postings.
  final bool isOpen;

  AccountType? get type => AccountType.ofAccount(name);

  /// Note appended as `  # <note>` in `ACTIVE_ACCOUNTS` when non-empty and
  /// distinct from [name].
  String? get effectiveNote {
    final a = alias?.trim();
    if (a == null || a.isEmpty || a == name) return null;
    return a;
  }

  @override
  bool operator ==(Object other) =>
      other is TallyAccountContext &&
      other.name == name &&
      other.alias == alias &&
      other.isOpen == isOpen &&
      listEquals(other.currencies, currencies);

  @override
  int get hashCode =>
      Object.hash(name, alias, isOpen, Object.hashAll(currencies));

  @override
  String toString() => 'TallyAccountContext($name, open: $isOpen)';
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

  /// Derives a concise search keyword to prefill `AccountPickerSheet` when the
  /// user taps "Choose account".
  String? get suggestedSearchQuery {
    final suggested = suggestedAccount?.trim();
    if (suggested != null && suggested.isNotEmpty) {
      final segments = suggested.split(':');
      if (segments.length >= 2 && segments[1].trim().isNotEmpty) {
        return segments[1].trim();
      }
      return suggested;
    }
    if (strippedAccounts.isNotEmpty) {
      final segments = strippedAccounts.first.split(':');
      if (segments.length >= 2 && segments.last.trim().isNotEmpty) {
        return segments.last.trim();
      }
    }
    return null;
  }
}

/// Unit (`@`) or total (`@@`) conversion price on a [TallyPostingIr].
@immutable
class TallyPriceIr {
  const TallyPriceIr({required this.amount, required this.currency});

  factory TallyPriceIr.fromJson(Map<String, Object?> data) => TallyPriceIr(
    amount: '${data['amount']}',
    currency: '${data['currency']}',
  );

  /// Positive decimal string (never `double`).
  final String amount;

  /// ISO 4217 currency or commodity code.
  final String currency;

  Decimal get decimalAmount => Decimal.parse(amount);

  Map<String, Object?> toJson() => <String, Object?>{
    'amount': amount,
    'currency': currency,
  };

  @override
  bool operator ==(Object other) =>
      other is TallyPriceIr &&
      other.amount == amount &&
      other.currency == currency;

  @override
  int get hashCode => Object.hash(amount, currency);

  @override
  String toString() => 'TallyPriceIr($amount $currency)';
}

/// Single double-entry posting leg in [TallyTransactionIr].
@immutable
class TallyPostingIr {
  const TallyPostingIr({
    required this.account,
    required this.amount,
    required this.currency,
    this.unitPrice,
    this.totalPrice,
    this.comment,
  });

  factory TallyPostingIr.fromJson(Map<String, Object?> data) {
    final rawUnit = data['unit_price'];
    final rawTotal = data['total_price'];
    final rawComment = data['comment'];
    return TallyPostingIr(
      account: '${data['account']}',
      amount: '${data['amount']}',
      currency: '${data['currency']}',
      unitPrice: rawUnit is Map
          ? TallyPriceIr.fromJson(rawUnit.cast<String, Object?>())
          : null,
      totalPrice: rawTotal is Map
          ? TallyPriceIr.fromJson(rawTotal.cast<String, Object?>())
          : null,
      comment: rawComment == null ? null : '$rawComment',
    );
  }

  /// Open Zhang account name, or one of [tallySentinelAccounts].
  final String account;

  /// Signed decimal string (exact precision, never `double`).
  final String amount;

  /// ISO 4217 currency or commodity code.
  final String currency;

  /// Per-unit conversion price (`@ amount currency`), mutually exclusive with
  /// [totalPrice].
  final TallyPriceIr? unitPrice;

  /// Total conversion price (`@@ amount currency`), mutually exclusive with
  /// [unitPrice].
  final TallyPriceIr? totalPrice;

  /// Optional inline posting comment.
  final String? comment;

  Decimal get decimalAmount => Decimal.parse(amount);

  bool get isSentinel => tallySentinelAccounts.contains(account);

  /// Formats the price annotation in Zhang syntax (`@ ...` or `@@ ...`), or
  /// `null` when no price is attached.
  String? get zhangPriceText {
    if (unitPrice != null) {
      return '@ ${unitPrice!.amount} ${unitPrice!.currency}';
    }
    if (totalPrice != null) {
      return '@@ ${totalPrice!.amount} ${totalPrice!.currency}';
    }
    return null;
  }

  Map<String, Object?> toJson({bool includeNone = false}) {
    final result = <String, Object?>{
      'account': account,
      'amount': amount,
      'currency': currency,
    };
    if (unitPrice != null) {
      result['unit_price'] = unitPrice!.toJson();
    } else if (includeNone) {
      result['unit_price'] = null;
    }
    if (totalPrice != null) {
      result['total_price'] = totalPrice!.toJson();
    } else if (includeNone) {
      result['total_price'] = null;
    }
    if (comment != null) {
      result['comment'] = comment;
    } else if (includeNone) {
      result['comment'] = null;
    }
    return result;
  }

  @override
  bool operator ==(Object other) =>
      other is TallyPostingIr &&
      other.account == account &&
      other.amount == amount &&
      other.currency == currency &&
      other.unitPrice == unitPrice &&
      other.totalPrice == totalPrice &&
      other.comment == comment;

  @override
  int get hashCode =>
      Object.hash(account, amount, currency, unitPrice, totalPrice, comment);

  @override
  String toString() => 'TallyPostingIr($account $amount $currency)';
}

/// Strongly typed 12-key TransactionIR matching the constrained GBNF output
/// schema.
@immutable
class TallyTransactionIr {
  const TallyTransactionIr({
    required this.date,
    this.time,
    this.flag = '*',
    required this.payee,
    this.narration = '',
    required this.postings,
    this.tags = const [],
    this.links = const [],
    this.meta = const {},
    this.confidence = 'medium',
    this.suggestedAccount,
    this.note,
  });

  factory TallyTransactionIr.fromJson(Map<String, Object?> data) {
    final rawPostings = data['postings'] as List<Object?>? ?? const [];
    final rawTags = data['tags'] as List<Object?>? ?? const [];
    final rawLinks = data['links'] as List<Object?>? ?? const [];
    final rawMeta = data['meta'] as Map<Object?, Object?>? ?? const {};
    return TallyTransactionIr(
      date: '${data['date']}',
      time: data['time'] == null ? null : '${data['time']}',
      flag: data['flag'] == null ? '*' : '${data['flag']}',
      payee: data['payee'] == null ? '' : '${data['payee']}',
      narration: data['narration'] == null ? '' : '${data['narration']}',
      postings: List.unmodifiable([
        for (final item in rawPostings)
          TallyPostingIr.fromJson((item as Map).cast<String, Object?>()),
      ]),
      tags: List.unmodifiable([for (final t in rawTags) '$t']),
      links: List.unmodifiable([for (final l in rawLinks) '$l']),
      meta: Map.unmodifiable({
        for (final entry in rawMeta.entries) '${entry.key}': '${entry.value}',
      }),
      confidence: data['confidence'] == null
          ? 'medium'
          : '${data['confidence']}',
      suggestedAccount: data['suggested_account'] == null
          ? null
          : '${data['suggested_account']}',
      note: data['note'] == null ? null : '${data['note']}',
    );
  }

  /// `YYYY-MM-DD`.
  final String date;

  /// Optional `HH:MM` or `HH:MM:SS`.
  final String? time;

  /// `*` (clear) or `!` (needs review / sentinel).
  final String flag;

  final String payee;
  final String narration;
  final List<TallyPostingIr> postings;
  final List<String> tags;
  final List<String> links;
  final Map<String, String> meta;

  /// `high`, `medium`, or `low`.
  final String confidence;

  /// Proposed Zhang account path when [tallyProposeNewAccount] is used.
  final String? suggestedAccount;

  /// Optional short model note.
  final String? note;

  bool get hasSentinel => postings.any((p) => p.isSentinel);

  List<String> get sentinelAccountsUsed => [
    for (final p in postings)
      if (p.isSentinel) p.account,
  ];

  bool get requiresHumanReview =>
      flag == '!' || confidence == 'low' || hasSentinel;

  /// Serializes in exact 12-key GBNF grammar order:
  /// `date`, `time`, `flag`, `payee`, `narration`, `postings`, `tags`,
  /// `links`, `meta`, `confidence`, `suggested_account`, `note`.
  Map<String, Object?> toGbnfMap({bool stripMeta = false}) => <String, Object?>{
    'date': date,
    'time': time,
    'flag': flag,
    'payee': payee,
    'narration': narration,
    'postings': [for (final p in postings) p.toJson(includeNone: false)],
    'tags': List<String>.from(tags),
    'links': List<String>.from(links),
    'meta': stripMeta ? <String, String>{} : Map<String, String>.from(meta),
    'confidence': confidence,
    'suggested_account': suggestedAccount,
    'note': note,
  };

  /// Compact JSON string in exact 12-key GBNF order with Python-compatible
  /// `", "` and `": "` separators (matching training/evaluation serialization).
  String toGbnfJson({bool stripMeta = false}) =>
      tallyJsonEncode(toGbnfMap(stripMeta: stripMeta));

  @override
  bool operator ==(Object other) =>
      other is TallyTransactionIr &&
      other.date == date &&
      other.time == time &&
      other.flag == flag &&
      other.payee == payee &&
      other.narration == narration &&
      listEquals(other.postings, postings) &&
      listEquals(other.tags, tags) &&
      listEquals(other.links, links) &&
      mapEquals(other.meta, meta) &&
      other.confidence == confidence &&
      other.suggestedAccount == suggestedAccount &&
      other.note == note;

  @override
  int get hashCode => Object.hash(
    date,
    time,
    flag,
    payee,
    narration,
    Object.hashAll(postings),
    Object.hashAll(tags),
    Object.hashAll(links),
    Object.hashAllUnordered(
      meta.entries.map((e) => Object.hash(e.key, e.value)),
    ),
    confidence,
    suggestedAccount,
    note,
  );
}

/// Compares two strings strictly by Unicode code points (matching Python
/// `sorted()` across both BMP and supplementary-plane characters).
int compareCodePoints(String a, String b) {
  final ra = a.runes.iterator;
  final rb = b.runes.iterator;
  while (true) {
    final ha = ra.moveNext();
    final hb = rb.moveNext();
    if (!ha && !hb) return 0;
    if (!ha) return -1;
    if (!hb) return 1;
    final diff = ra.current - rb.current;
    if (diff != 0) return diff;
  }
}

/// Encodes a JSON value with `ensure_ascii=False` and `(", ", ": ")`
/// separators so serialized objects match Python's `json.dumps(...,
/// ensure_ascii=False)` byte-for-byte.
String tallyJsonEncode(Object? value) {
  final buf = StringBuffer();
  _writeTallyJson(value, buf);
  return buf.toString();
}

void _writeTallyJson(Object? value, StringBuffer buf) {
  if (value == null) {
    buf.write('null');
  } else if (value is bool || value is num || value is String) {
    buf.write(jsonEncode(value));
  } else if (value is List) {
    buf.write('[');
    for (var i = 0; i < value.length; i++) {
      if (i > 0) buf.write(', ');
      _writeTallyJson(value[i], buf);
    }
    buf.write(']');
  } else if (value is Map) {
    buf.write('{');
    var first = true;
    for (final entry in value.entries) {
      if (!first) buf.write(', ');
      first = false;
      buf.write(jsonEncode('${entry.key}'));
      buf.write(': ');
      _writeTallyJson(entry.value, buf);
    }
    buf.write('}');
  } else {
    throw ArgumentError('Unsupported JSON value type: ${value.runtimeType}');
  }
}
