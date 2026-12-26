import 'dart:convert';

import 'package:decimal/decimal.dart';
import 'package:flutter/foundation.dart';

import '../../data/api/idempotency.dart';
import '../transaction_new/transaction_builder.dart';
import 'tally_models.dart';

const _knownTopLevelKeys = <String>{
  'date',
  'time',
  'flag',
  'payee',
  'narration',
  'postings',
  'tags',
  'links',
  'meta',
  'confidence',
  'suggested_account',
  'note',
};

const _knownPostingKeys = <String>{
  'account',
  'amount',
  'currency',
  'unit_price',
  'total_price',
  'comment',
};

const _knownPriceKeys = <String>{'amount', 'currency'};

final _leadingThinkBlockRe = RegExp(
  r'^(?:\s*<think>.*?</think>\s*)+',
  dotAll: true,
  caseSensitive: false,
);
final _codeFenceRe = RegExp(r'^```(?:json)?\s*|\s*```$', caseSensitive: false);

final _accountNameRe = RegExp(
  r'^(?:Assets|Liabilities|Equity|Income|Expenses)(?::[^\s:"]+)+$',
);
final _commodityRe = RegExp(r'^[A-Z][A-Z0-9._-]{0,23}$');
final _tagOrLinkRe = RegExp(r'^[A-Za-z0-9_\-./]+$');
final _metaKeyRe = RegExp(r'^[A-Za-z_][A-Za-z0-9_\-]*$');
final _dateRe = RegExp(r'^\d{4}-\d{2}-\d{2}$');
final _timeRe = RegExp(r'^\d{2}:\d{2}(?::\d{2})?$');
final _decimalStrRe = RegExp(r'^-?(?:0|[1-9]\d*)(?:\.\d+)?$');

// Patterns used by the 3-stage Gate 2 source-text numeric scanner.
final _strictFullwidthThousandsRe = RegExp(
  r'(?<![0-9.])\d{1,3}(?:，\d{3})+(?:\.\d+)?(?!\d)',
);
final _dateSpanRe = RegExp(
  r'(?<!\d)(?:\d{4}[-/.年]\d{1,2}[-/.月]\d{1,2}日?|\d{1,2}月\d{1,2}日|\d{4}-\d{2})(?!\d)',
);
final _timeSpanRe = RegExp(r'(?<!\d)\d{1,2}[:：]\d{2}(?:[:：]\d{2})?(?!\d)');

// Stage B lexical label matchers (each scanned independently on the unmodified
// Stage A string; all collected spans are merged and masked in one pass).
final _refIdLabelRe = RegExp(
  r'(?:微信支付流水号|支付宝流水号|交易单号|商户单号|订单编号|订单号|流水号|交易号|单号|参考号|授权码|凭证号|小票号|发票号码|发票代码|发票号|终端号|商户号|伝票番号|取引番号|注文番号|領収書番号|照会番号|承認番号|登録番号|店舗番号|レジ番号'
  r'|\b(?:order|receipt|invoice|ref(?:erence)?|trans(?:action)?|tx|trx|auth(?:orization)?|approval|trace|terminal|merchant|store|check|ticket|confirmation|seq(?:uence)?)[ \t]*(?:no\.?|num(?:ber)?|id|#)'
  r'|\breference\b)',
  caseSensitive: false,
);
final _last4LabelRe = RegExp(
  r'(?:信用卡尾号|银行卡尾号|储蓄卡尾号|借记卡尾号|尾号|末四位|后四位|後四位|下4桁'
  r'|\bending[ \t]+in\b|\blast[ \t]*4(?:[ \t]*digits?)?\b)',
  caseSensitive: false,
);
final _cardNumberLabelRe = RegExp(
  r'(?:银行卡号|信用卡号|储蓄卡号|借记卡号|卡号|カード番号'
  r'|\bcard[ \t]*(?:no\.?|#|number))',
  caseSensitive: false,
);
final _cardNumberLabelEndRe = RegExp(
  r'(?:银行卡号|信用卡号|储蓄卡号|借记卡号|卡号|カード番号'
  r'|\bcard[ \t]*(?:no\.?|#|number))[ \t]*(?:[:：#]|为|為|是)?[ \t]*$',
  caseSensitive: false,
);
final _cardBinPrefixEndRe = RegExp(
  r'(?:银行卡号|信用卡号|储蓄卡号|借记卡号|卡号|カード番号'
  r'|信用卡|银行卡|銀行卡|储蓄卡|儲蓄卡|借记卡|借記卡|银联卡|カード'
  r'|\bcard(?:[ \t]*(?:no\.?|#|number))?'
  r'|\b(?:visa|mastercard|master[ \t]+card|unionpay|amex|american[ \t]+express|jcb|discover)\b)'
  r'[ \t]*(?:[:：#]|为|為|是)?[ \t]*$',
  caseSensitive: false,
);
final _amountKeywordEndRe = RegExp(
  r'(?:实付|应付|合计|合計|总额|總額|总计|總計|小计|小計|金额|金額|实收'
  r'|\b(?:total|subtotal|paid|amount|due|balance|charge|price)\b)'
  r'[ \t]*(?:[:：])?[ \t]*$',
  caseSensitive: false,
);
final _cardPaymentKeywordRe = RegExp(
  r'(?:信用卡|银行卡|銀行卡|储蓄卡|儲蓄卡|借记卡|借記卡|银联卡|カード'
  r'|\b(?:card|visa|mastercard|amex|jcb|unionpay)\b)',
  caseSensitive: false,
);
final _maskRunRe = RegExp(
  r'(?:(?:\*{2,}|[•●]{2,}|(?<![A-Za-z0-9])[Xx]{4,}(?![A-Za-z0-9]))(?:[ \t-]+(?:\*{2,}|[•●]{2,}|(?<![A-Za-z0-9])[Xx]{4,}(?![A-Za-z0-9])))*)',
);
final _trailingCjkCurrencyUnitRe = RegExp(r'[ \t]*(?:元|块|塊|円)');
final _trailingIsoCurrencyUnitRe = RegExp(
  r'[ \t]*(?:CNY|RMB|USD|JPY|EUR|GBP|HKD|TWD|SGD|AUD|CAD|KRW|CHF|INR|THB)(?![A-Za-z0-9])',
  caseSensitive: false,
);
final _followingPrefixedAmountRe = RegExp(r'[ \t]+(?:[¥$€£+\-][ \t]*)?\d');
final _fusedIsoCurrencyAmountRe = RegExp(
  r'^(?:(?:CNY|RMB|USD|JPY|EUR|GBP|HKD|TWD|SGD|AUD|CAD)\d+|\d+(?:CNY|RMB|USD|JPY|EUR|GBP|HKD|TWD|SGD|AUD|CAD))$',
  caseSensitive: false,
);

// Stage C candidate number extractors.
final _percentRe = RegExp(r'(\d+(?:\.\d+)?)\s*%');
final _numberTokenRe = RegExp(
  r'(?<![A-Za-z0-9_.])(?:\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+(?:\.\d+)?)(?![A-Za-z0-9_.])',
);
final _euroNumberRe = RegExp(
  r'(?<![A-Za-z0-9_,])(?:\d{1,3}(?:\.\d{3})*,\d{2})(?![A-Za-z0-9_,]|\.\d)',
);

final _maxDerivationOperand = Decimal.parse('1000000000000');
final _defaultFxTolerance = Decimal.parse('0.01');
final _hundred = Decimal.fromInt(100);

/// Single deterministic validation failure emitted by Gates 1–4.
@immutable
class TallyValidationIssue {
  const TallyValidationIssue({
    required this.gate,
    required this.code,
    required this.message,
    this.path,
  });

  final String gate;
  final String code;
  final String message;
  final String? path;

  @override
  bool operator ==(Object other) =>
      other is TallyValidationIssue &&
      other.gate == gate &&
      other.code == code &&
      other.message == message &&
      other.path == path;

  @override
  int get hashCode => Object.hash(gate, code, message, path);

  @override
  String toString() {
    final loc = path != null ? ' ($path)' : '';
    return '[$gate:$code]$loc $message';
  }
}

/// Aggregated deterministic validation report across Gates 1–4.
@immutable
class TallyValidationReport {
  const TallyValidationReport({
    required this.valid,
    required this.issues,
    required this.gateResults,
    this.ir,
    this.sanitizedTags = const [],
    this.sentinelsUsed = const [],
  });

  final bool valid;
  final List<TallyValidationIssue> issues;

  /// Per-gate pass/fail map (`schema`, `numeric_anchor`, `balance`, `accounts`).
  final Map<String, bool> gateResults;

  /// Parsed [TallyTransactionIr] when Gate 1 succeeded, even if a later gate
  /// reported issues.
  final TallyTransactionIr? ir;

  /// Tags cleaned with [normalizeTag] (deduplicated, safe for Zhang syntax).
  final List<String> sanitizedTags;

  /// Sentinel accounts referenced in [ir].
  final List<String> sentinelsUsed;

  bool get hasSentinel => sentinelsUsed.isNotEmpty;

  bool get requiresHumanReview =>
      !valid || (ir?.requiresHumanReview ?? true) || hasSentinel;

  List<TallyValidationIssue> issuesForGate(String gate) => [
    for (final issue in issues)
      if (issue.gate == gate) issue,
  ];

  /// Formats deterministic validator feedback for a single-turn repair prompt.
  String formatFeedback() {
    if (valid) return 'OK';
    final lines = <String>['Validation failed:'];
    for (final issue in issues) {
      final loc = issue.path != null ? ' (${issue.path})' : '';
      lines.add('- [${issue.gate}:${issue.code}]$loc ${issue.message}');
    }
    return lines.join('\n');
  }
}

/// Decodes a JSON object from raw model output, falling back to stripping
/// outer `<think>` blocks, markdown code fences, or surrounding prose only
/// when direct JSON decoding fails.
///
/// Valid non-object JSON (such as a JSON array) is rejected rather than
/// unwrapped, and `<think>` text inside valid JSON string values is preserved
/// verbatim.
Map<String, Object?>? extractTallyJsonObject(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return null;

  Map<String, Object?>? decodeObjectStrict(String candidate) {
    final decoded = jsonDecode(candidate);
    if (decoded is Map<String, Object?>) return decoded;
    if (decoded is Map) return decoded.cast<String, Object?>();
    return null;
  }

  // First try parsing the full text as strict JSON without mutating content.
  try {
    return decodeObjectStrict(trimmed);
  } on FormatException {
    // Fall through to outer wrapper stripping.
  }

  var cleaned = trimmed.replaceFirst(_leadingThinkBlockRe, '').trim();
  cleaned = cleaned.replaceAll(_codeFenceRe, '').trim();
  cleaned = cleaned.replaceFirst(_leadingThinkBlockRe, '').trim();

  try {
    return decodeObjectStrict(cleaned);
  } on FormatException {
    // Fall through to outer brace extraction.
  }

  // Scan the entire cleaned output in a single top-level pass so non-JSON
  // prefixes/suffixes like `[Log]` and `[done]` are skipped while JSON arrays,
  // truncated containers, or multiple top-level objects (e.g. `J J`, `J [J]`,
  // `[Log] [J]`, `[J] [done]`, `[J`, `[Log] [J`) are rejected.
  return _scanTopLevelJsonObject(cleaned, decodeObjectStrict);
}

int? _findBalancedJsonEnd(String text, int start) {
  final stack = <int>[];
  var inString = false;
  var escaped = false;

  for (var i = start; i < text.length; i++) {
    final code = text.codeUnitAt(i);
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (code == 0x5C /* \ */ ) {
        escaped = true;
      } else if (code == 0x22 /* " */ ) {
        inString = false;
      }
      continue;
    }

    if (code == 0x22 /* " */ ) {
      inString = true;
    } else if (code == 0x7B /* { */ ) {
      stack.add(0x7D /* } */);
    } else if (code == 0x5B /* [ */ ) {
      stack.add(0x5D /* ] */);
    } else if (code == 0x7D /* } */ || code == 0x5D /* ] */ ) {
      if (stack.isEmpty || stack.last != code) return null;
      stack.removeLast();
      if (stack.isEmpty) return i;
    }
  }
  return null;
}

Map<String, Object?>? _scanTopLevelJsonObject(
  String text,
  Map<String, Object?>? Function(String candidate) decodeObjectStrict,
) {
  Map<String, Object?>? uniqueObject;

  for (var i = 0; i < text.length; i++) {
    final code = text.codeUnitAt(i);
    if (code == 0x5B /* [ */ ) {
      final end = _findBalancedJsonEnd(text, i);
      // Any unclosed top-level `[` (e.g. `[J`, `[Log] [J`, `J [1,2`, `J [`)
      // indicates a truncated container and must be rejected.
      if (end == null) return null;
      final segment = text.substring(i, end + 1);
      try {
        final decoded = jsonDecode(segment);
        if (decoded is List) return null;
      } on FormatException {
        // Non-JSON tag like `[Log]` or `[done]` has no `{` inside; skip past
        // it. Reject malformed bracket containers that wrap `{...}`.
        if (segment.contains('{')) return null;
      }
      i = end;
    } else if (code == 0x7B /* { */ ) {
      final end = _findBalancedJsonEnd(text, i);
      if (end == null) return null;
      final segment = text.substring(i, end + 1);
      try {
        final parsed = decodeObjectStrict(segment);
        if (parsed != null) {
          if (uniqueObject != null) return null;
          uniqueObject = parsed;
        }
      } on FormatException {
        // Skip non-JSON brace prose like `{note}` and continue scanning.
      }
      i = end;
    }
  }

  return uniqueObject;
}

/// Sanitizes raw model tags with `zhang-app`'s [normalizeTag], dropping empty
/// entries and preserving order without duplicates.
List<String> sanitizeTallyTags(Iterable<String> rawTags) {
  final out = <String>[];
  for (final raw in rawTags) {
    final normalized = normalizeTag(raw);
    if (normalized != null && !out.contains(normalized)) {
      out.add(normalized);
    }
  }
  return List.unmodifiable(out);
}

Decimal? _parseDecimalStrict(Object? value) {
  if (value is! String || value.isEmpty) return null;
  if (!_decimalStrRe.hasMatch(value)) return null;
  return Decimal.tryParse(value);
}

bool _isValidCalendarDate(String dateStr) {
  if (!_dateRe.hasMatch(dateStr)) return false;
  final parts = dateStr.split('-');
  final year = int.parse(parts[0]);
  final month = int.parse(parts[1]);
  final day = int.parse(parts[2]);
  if (month < 1 || month > 12 || day < 1 || day > 31) return false;
  final dt = DateTime.utc(year, month, day);
  return dt.year == year && dt.month == month && dt.day == day;
}

/// Gate 1: Strict JSON schema, calendar date/time, decimal-string, and
/// sentinel-consistency checks.
(List<TallyValidationIssue>, TallyTransactionIr?) validateTallyGate1Schema(
  Object? raw,
) {
  final issues = <TallyValidationIssue>[];
  final Map<String, Object?> data;
  if (raw is TallyTransactionIr) {
    data = raw.toGbnfMap(stripMeta: false);
  } else if (raw is Map<String, Object?>) {
    data = raw;
  } else if (raw is Map) {
    data = raw.cast<String, Object?>();
  } else {
    issues.add(
      const TallyValidationIssue(
        gate: 'schema',
        code: 'INVALID_TYPE',
        message: 'Transaction IR must be a JSON object.',
      ),
    );
    return (issues, null);
  }

  final unknownKeys = [
    for (final k in data.keys)
      if (!_knownTopLevelKeys.contains(k)) k,
  ]..sort(compareCodePoints);
  if (unknownKeys.isNotEmpty) {
    issues.add(
      TallyValidationIssue(
        gate: 'schema',
        code: 'UNKNOWN_FIELDS',
        message: 'Unexpected top-level fields: ${unknownKeys.join(', ')}',
      ),
    );
  }

  // date
  final dateVal = data['date'];
  if (dateVal is! String || !_dateRe.hasMatch(dateVal)) {
    issues.add(
      const TallyValidationIssue(
        gate: 'schema',
        code: 'INVALID_DATE',
        message: "Field 'date' must be YYYY-MM-DD.",
        path: 'date',
      ),
    );
  } else if (!_isValidCalendarDate(dateVal)) {
    issues.add(
      TallyValidationIssue(
        gate: 'schema',
        code: 'INVALID_CALENDAR_DATE',
        message: "Date '$dateVal' is not a valid calendar date.",
        path: 'date',
      ),
    );
  }

  // time (optional)
  final timeVal = data['time'];
  if (timeVal != null) {
    if (timeVal is! String || !_timeRe.hasMatch(timeVal)) {
      issues.add(
        const TallyValidationIssue(
          gate: 'schema',
          code: 'INVALID_TIME',
          message: "Field 'time' must be HH:MM or HH:MM:SS.",
          path: 'time',
        ),
      );
    } else {
      final parts = timeVal.split(':').map(int.parse).toList(growable: false);
      final hh = parts[0];
      final mm = parts[1];
      final ss = parts.length == 3 ? parts[2] : 0;
      if (hh < 0 || hh > 23 || mm < 0 || mm > 59 || ss < 0 || ss > 59) {
        issues.add(
          TallyValidationIssue(
            gate: 'schema',
            code: 'INVALID_TIME_RANGE',
            message: "Time '$timeVal' is out of range.",
            path: 'time',
          ),
        );
      }
    }
  }

  // flag
  final flagVal = data.containsKey('flag') ? data['flag'] : '*';
  if (flagVal is! String || !tallyValidFlags.contains(flagVal)) {
    issues.add(
      const TallyValidationIssue(
        gate: 'schema',
        code: 'INVALID_FLAG',
        message: "Field 'flag' must be '*' or '!'.",
        path: 'flag',
      ),
    );
  }

  // payee & narration
  final payeeVal = data['payee'];
  if (payeeVal is! String) {
    issues.add(
      const TallyValidationIssue(
        gate: 'schema',
        code: 'INVALID_PAYEE',
        message: "Field 'payee' must be a string.",
        path: 'payee',
      ),
    );
  }
  final narrationVal = data.containsKey('narration') ? data['narration'] : '';
  if (narrationVal is! String) {
    issues.add(
      const TallyValidationIssue(
        gate: 'schema',
        code: 'INVALID_NARRATION',
        message: "Field 'narration' must be a string.",
        path: 'narration',
      ),
    );
  }

  // confidence
  final confidenceVal = data.containsKey('confidence')
      ? data['confidence']
      : 'medium';
  if (confidenceVal is! String ||
      !tallyValidConfidences.contains(confidenceVal)) {
    issues.add(
      const TallyValidationIssue(
        gate: 'schema',
        code: 'INVALID_CONFIDENCE',
        message: "Field 'confidence' must be one of high, medium, low.",
        path: 'confidence',
      ),
    );
  }

  // tags & links
  final parsedTags = <String>[];
  final parsedLinks = <String>[];
  for (final listField in const ['tags', 'links']) {
    final items = data.containsKey(listField) ? data[listField] : const [];
    if (items is! List ||
        items.any((x) => x is! String || !_tagOrLinkRe.hasMatch(x))) {
      issues.add(
        TallyValidationIssue(
          gate: 'schema',
          code: 'INVALID_${listField.toUpperCase()}',
          message:
              "Field '$listField' must be a list of valid identifier strings.",
          path: listField,
        ),
      );
    } else if (listField == 'tags') {
      parsedTags.addAll(items.cast<String>());
    } else {
      parsedLinks.addAll(items.cast<String>());
    }
  }

  // meta
  final parsedMeta = <String, String>{};
  final metaVal = data.containsKey('meta') ? data['meta'] : const {};
  if (metaVal is! Map) {
    issues.add(
      const TallyValidationIssue(
        gate: 'schema',
        code: 'INVALID_META',
        message: "Field 'meta' must be an object.",
        path: 'meta',
      ),
    );
  } else {
    for (final entry in metaVal.entries) {
      final mk = entry.key;
      final mv = entry.value;
      final isReservedKey = mk is String && mk.trim() == Idempotency.metaKey;
      if (isReservedKey) {
        issues.add(
          TallyValidationIssue(
            gate: 'schema',
            code: 'RESERVED_META_KEY',
            message:
                "Metadata key '${Idempotency.metaKey}' is reserved for request idempotency.",
            path: 'meta.$mk',
          ),
        );
      } else if (mk is! String || !_metaKeyRe.hasMatch(mk)) {
        issues.add(
          TallyValidationIssue(
            gate: 'schema',
            code: 'INVALID_META_KEY',
            message: "Invalid metadata key '$mk'.",
            path: 'meta.$mk',
          ),
        );
      }
      if (mv is! String) {
        issues.add(
          TallyValidationIssue(
            gate: 'schema',
            code: 'INVALID_META_VALUE',
            message: "Metadata value for '$mk' must be a string.",
            path: 'meta.$mk',
          ),
        );
      }
      if (mk is String && !isReservedKey && mv is String) {
        parsedMeta[mk] = mv;
      }
    }
  }

  // note
  final noteVal = data['note'];
  if (noteVal != null && noteVal is! String) {
    issues.add(
      const TallyValidationIssue(
        gate: 'schema',
        code: 'INVALID_NOTE',
        message: "Field 'note' must be a string or null.",
        path: 'note',
      ),
    );
  }

  // postings
  final postingsRaw = data['postings'];
  if (postingsRaw is! List || postingsRaw.length < 2) {
    issues.add(
      const TallyValidationIssue(
        gate: 'schema',
        code: 'INSUFFICIENT_POSTINGS',
        message: "Field 'postings' must be a list with at least 2 entries.",
        path: 'postings',
      ),
    );
    return (issues, null);
  }

  final parsedPostings = <TallyPostingIr>[];
  for (var idx = 0; idx < postingsRaw.length; idx++) {
    final pRaw = postingsRaw[idx];
    final pPath = 'postings[$idx]';
    if (pRaw is! Map) {
      issues.add(
        TallyValidationIssue(
          gate: 'schema',
          code: 'INVALID_POSTING',
          message: 'Posting must be an object.',
          path: pPath,
        ),
      );
      continue;
    }
    final p = pRaw.cast<String, Object?>();

    final unknownP = [
      for (final k in p.keys)
        if (!_knownPostingKeys.contains(k)) k,
    ]..sort(compareCodePoints);
    if (unknownP.isNotEmpty) {
      issues.add(
        TallyValidationIssue(
          gate: 'schema',
          code: 'UNKNOWN_POSTING_FIELDS',
          message: 'Unexpected posting fields: ${unknownP.join(', ')}',
          path: pPath,
        ),
      );
    }

    final account = p['account'];
    if (account is! String || account.trim().isEmpty) {
      issues.add(
        TallyValidationIssue(
          gate: 'schema',
          code: 'INVALID_ACCOUNT',
          message: "Posting 'account' must be a non-empty string.",
          path: '$pPath.account',
        ),
      );
    }

    final amount = p['amount'];
    final decAmount = _parseDecimalStrict(amount);
    if (decAmount == null) {
      issues.add(
        TallyValidationIssue(
          gate: 'schema',
          code: 'INVALID_AMOUNT',
          message: "Posting 'amount' must be a decimal string, got $amount.",
          path: '$pPath.amount',
        ),
      );
    }

    final currency = p['currency'];
    if (currency is! String || !_commodityRe.hasMatch(currency)) {
      issues.add(
        TallyValidationIssue(
          gate: 'schema',
          code: 'INVALID_CURRENCY',
          message:
              "Posting 'currency' must be a valid commodity code, got $currency.",
          path: '$pPath.currency',
        ),
      );
    }

    final unitPriceRaw = p['unit_price'];
    final totalPriceRaw = p['total_price'];
    if (unitPriceRaw != null && totalPriceRaw != null) {
      issues.add(
        TallyValidationIssue(
          gate: 'schema',
          code: 'CONFLICTING_PRICES',
          message:
              "Posting cannot specify both 'unit_price' and 'total_price'.",
          path: pPath,
        ),
      );
    }
    if (decAmount != null &&
        decAmount == Decimal.zero &&
        (unitPriceRaw != null || totalPriceRaw != null)) {
      issues.add(
        TallyValidationIssue(
          gate: 'schema',
          code: 'ZERO_AMOUNT_WITH_PRICE',
          message: 'Posting with zero amount cannot specify unit_price or total_price.',
          path: pPath,
        ),
      );
    }

    TallyPriceIr? unitPriceObj;
    TallyPriceIr? totalPriceObj;
    for (final pair in [
      ('unit_price', unitPriceRaw),
      ('total_price', totalPriceRaw),
    ]) {
      final priceKey = pair.$1;
      final priceRaw = pair.$2;
      if (priceRaw == null) continue;
      final prPath = '$pPath.$priceKey';
      if (priceRaw is! Map) {
        issues.add(
          TallyValidationIssue(
            gate: 'schema',
            code: 'INVALID_PRICE',
            message: "'$priceKey' must be an object.",
            path: prPath,
          ),
        );
        continue;
      }
      final prMap = priceRaw.cast<String, Object?>();
      final unknownPr = [
        for (final k in prMap.keys)
          if (!_knownPriceKeys.contains(k)) k,
      ]..sort(compareCodePoints);
      if (unknownPr.isNotEmpty) {
        issues.add(
          TallyValidationIssue(
            gate: 'schema',
            code: 'UNKNOWN_PRICE_FIELDS',
            message: 'Unexpected price fields: ${unknownPr.join(', ')}',
            path: prPath,
          ),
        );
      }
      final prAmt = _parseDecimalStrict(prMap['amount']);
      final prCur = prMap['currency'];
      if (prAmt == null || prAmt <= Decimal.zero) {
        issues.add(
          TallyValidationIssue(
            gate: 'schema',
            code: 'INVALID_PRICE_AMOUNT',
            message: "Price 'amount' must be a positive decimal string.",
            path: '$prPath.amount',
          ),
        );
      }
      if (prCur is! String || !_commodityRe.hasMatch(prCur)) {
        issues.add(
          TallyValidationIssue(
            gate: 'schema',
            code: 'INVALID_PRICE_CURRENCY',
            message:
                "Price 'currency' must be a valid commodity code, got $prCur.",
            path: '$prPath.currency',
          ),
        );
      }
      if (prAmt != null &&
          prAmt > Decimal.zero &&
          prCur is String &&
          _commodityRe.hasMatch(prCur)) {
        final obj = TallyPriceIr(
          amount: prMap['amount'] as String,
          currency: prCur,
        );
        if (priceKey == 'unit_price') {
          unitPriceObj = obj;
        } else {
          totalPriceObj = obj;
        }
      }
    }

    final comment = p['comment'];
    if (comment != null && comment is! String) {
      issues.add(
        TallyValidationIssue(
          gate: 'schema',
          code: 'INVALID_POSTING_COMMENT',
          message: "Posting 'comment' must be a string or null.",
          path: '$pPath.comment',
        ),
      );
    }

    if (account is String &&
        account.trim().isNotEmpty &&
        decAmount != null &&
        currency is String &&
        _commodityRe.hasMatch(currency)) {
      parsedPostings.add(
        TallyPostingIr(
          account: account,
          amount: amount as String,
          currency: currency,
          unitPrice: unitPriceObj,
          totalPrice: totalPriceObj,
          comment: comment is String ? comment : null,
        ),
      );
    }
  }

  // Sentinel consistency checks
  final usedSentinels = [
    for (final p in parsedPostings)
      if (p.isSentinel) p.account,
  ];
  if (usedSentinels.isNotEmpty) {
    if (flagVal != '!') {
      issues.add(
        const TallyValidationIssue(
          gate: 'schema',
          code: 'SENTINEL_REQUIRES_EXCLAMATION_FLAG',
          message:
              "Transactions containing sentinel accounts must use flag '!'.",
          path: 'flag',
        ),
      );
    }
    if (confidenceVal == 'high') {
      issues.add(
        const TallyValidationIssue(
          gate: 'schema',
          code: 'SENTINEL_CANNOT_BE_HIGH_CONFIDENCE',
          message: "Transactions containing sentinel accounts cannot have confidence 'high'.",
          path: 'confidence',
        ),
      );
    }
  }

  final suggestedVal = data['suggested_account'];
  if (suggestedVal != null) {
    if (suggestedVal is! String || !_accountNameRe.hasMatch(suggestedVal)) {
      issues.add(
        TallyValidationIssue(
          gate: 'schema',
          code: 'INVALID_SUGGESTED_ACCOUNT',
          message:
              "suggested_account '$suggestedVal' must be a valid Zhang account path.",
          path: 'suggested_account',
        ),
      );
    }
  } else if (usedSentinels.contains(tallyProposeNewAccount)) {
    issues.add(
      const TallyValidationIssue(
        gate: 'schema',
        code: 'MISSING_SUGGESTED_ACCOUNT',
        message: "Posting uses '__PROPOSE_NEW__' but 'suggested_account' is missing.",
        path: 'suggested_account',
      ),
    );
  }

  if (issues.isNotEmpty) return (issues, null);

  final ir = TallyTransactionIr(
    date: dateVal as String,
    time: timeVal as String?,
    flag: flagVal as String,
    payee: payeeVal as String,
    narration: narrationVal as String,
    postings: List.unmodifiable(parsedPostings),
    tags: List.unmodifiable(parsedTags),
    links: List.unmodifiable(parsedLinks),
    meta: Map.unmodifiable(parsedMeta),
    confidence: confidenceVal as String,
    suggestedAccount: suggestedVal as String?,
    note: noteVal as String?,
  );
  return (issues, ir);
}

/// Extracts positive monetary/numeric candidates, percentage rates, and small
/// integer divisors from [sourceText] via a 3-stage lexical/span pipeline:
///
/// - **Stage A**: Normalize digit/letter width, decimal points, and minus signs
///   while preserving CJK clause punctuation (`，`, `：`, `（`, `）`, etc.),
///   then fold `，` -> `,` strictly inside valid thousands-grouped numbers.
/// - **Stage B**: Scan the single unmodified Stage A string to collect all
///   non-amount exclusion spans (dates/times, strong reference/order/serial
///   IDs, explicit card last-4 labels, mask runs, card-number labels, and
///   parenthesized/colon card tails), then sort, merge, and mask once with
///   equal-length spaces.
/// - **Stage C**: Extract percentages, European decimal numbers, standard
///   numbers, and small integer divisors from the masked text.
({Set<Decimal> numbers, Set<Decimal> percents, Set<int> divisors})
extractTallySourceNumbers(String sourceText) {
  // Stage A: Width normalization + strict thousands-comma folding.
  final normalized = _normalizeSourceStageA(sourceText);

  // Stage B: Structured single-pass span collection + equal-length masking.
  final excludedSpans = _collectNonAmountSpansStageB(normalized);
  final cleaned = _maskSpansWithSpaces(normalized, excludedSpans);

  // Stage C: Final candidate number extraction.
  return _extractCandidateNumbersStageC(cleaned);
}

String _normalizeSourceStageA(String input) {
  // Step A.1: Normalize fullwidth digits/letters, decimal points, and signs
  // while keeping fullwidth comma '，' and other CJK punctuation distinct.
  final buf = StringBuffer();
  for (final code in input.runes) {
    if ((code >= 0xFF10 && code <= 0xFF19) || // ０-９ -> 0-9
        (code >= 0xFF21 && code <= 0xFF3A) || // Ａ-Ｚ -> A-Z
        (code >= 0xFF41 && code <= 0xFF5A)) {
      // ａ-ｚ -> a-z
      buf.writeCharCode(code - 0xFEE0);
    } else if (code == 0xFF03 || // ＃ -> #
        code == 0xFF04 || // ＄ -> $
        code == 0xFF05 || // ％ -> %
        code == 0xFF0A || // ＊ -> *
        code == 0xFF0B || // ＋ -> +
        code == 0xFF0D || // － -> -
        code == 0xFF0E || // ． -> .
        code == 0xFF0F) {
      // ／ -> /
      buf.writeCharCode(code - 0xFEE0);
    } else if (code == 0x2212) {
      // Unicode minus '−' -> '-'
      buf.writeCharCode(0x002D);
    } else if (code == 0x3000 || code == 0x00A0) {
      buf.writeCharCode(0x0020);
    } else if (code == 0xFFE5) {
      buf.writeCharCode(0x00A5);
    } else {
      buf.writeCharCode(code);
    }
  }
  final widthNormalized = buf.toString();

  // Step A.2: Fold '，' -> ',' strictly inside valid thousands groups
  // (1-3 leading digits + one or more ',ddd' groups, optional '.ddd').
  return widthNormalized.replaceAllMapped(
    _strictFullwidthThousandsRe,
    (m) => m.group(0)!.replaceAll('，', ','),
  );
}

bool _isAsciiDigit(int c) => c >= 0x30 && c <= 0x39;
bool _isAsciiLetter(int c) =>
    (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);
bool _isHorizontalSpace(int c) => c == 0x20 || c == 0x09;
bool _isLineBreak(int c) => c == 0x0A || c == 0x0D;
bool _isOpenParen(int c) => c == 0x28 || c == 0xFF08;
bool _isCloseParen(int c) => c == 0x29 || c == 0xFF09;
bool _isIdChar(int c) =>
    _isAsciiDigit(c) ||
    _isAsciiLetter(c) ||
    c == 0x2D ||
    c == 0x5F ||
    c == 0x2F;
bool _isCurrencySymbol(int c) =>
    c == 0x00A5 ||
    c == 0x0024 ||
    c == 0x20AC ||
    c == 0x00A3 ||
    c == 0x20A9 ||
    c == 0x20B9 ||
    c == 0x0E3F;

bool _isAllAsciiDigits(String s) {
  if (s.isEmpty) return false;
  for (var i = 0; i < s.length; i++) {
    if (!_isAsciiDigit(s.codeUnitAt(i))) return false;
  }
  return true;
}

int _skipHorizontalSpaces(String text, int pos) {
  var i = pos;
  while (i < text.length && _isHorizontalSpace(text.codeUnitAt(i))) {
    i++;
  }
  return i;
}

int _skipOptionalConnector(String text, int pos) {
  var i = _skipHorizontalSpaces(text, pos);
  if (i < text.length) {
    final c = text.codeUnitAt(i);
    if (c == 0x3A /* : */ ||
        c == 0xFF1A /* ： */ ||
        c == 0x23 /* # */ ||
        c == 0x4E3A /* 为 */ ||
        c == 0x70BA /* 為 */ ||
        c == 0x662F /* 是 */ ) {
      i = _skipHorizontalSpaces(text, i + 1);
    }
  }
  return i;
}

(int start, int end)? _readNextTrimmedLine(String text, int pos) {
  var i = _skipHorizontalSpaces(text, pos);
  if (i >= text.length) return null;
  if (text.codeUnitAt(i) == 0x0D) i++;
  if (i >= text.length || text.codeUnitAt(i) != 0x0A) return null;
  i++;
  final lineStart = i;
  while (i < text.length && !_isLineBreak(text.codeUnitAt(i))) {
    i++;
  }
  var trimStart = lineStart;
  while (trimStart < i && _isHorizontalSpace(text.codeUnitAt(trimStart))) {
    trimStart++;
  }
  var trimEnd = i;
  while (trimEnd > trimStart &&
      _isHorizontalSpace(text.codeUnitAt(trimEnd - 1))) {
    trimEnd--;
  }
  if (trimStart >= trimEnd) return null;
  return (trimStart, trimEnd);
}

int _scanAsciiDigits(String text, int start) {
  var i = start;
  while (i < text.length && _isAsciiDigit(text.codeUnitAt(i))) {
    i++;
  }
  return i;
}

bool _hasDecimalContinuation(String text, int pos) =>
    pos + 1 < text.length &&
    text.codeUnitAt(pos) == 0x2E &&
    _isAsciiDigit(text.codeUnitAt(pos + 1));

bool _hasThousandsContinuation(String text, int pos) =>
    pos + 3 < text.length &&
    text.codeUnitAt(pos) == 0x2C &&
    _isAsciiDigit(text.codeUnitAt(pos + 1)) &&
    _isAsciiDigit(text.codeUnitAt(pos + 2)) &&
    _isAsciiDigit(text.codeUnitAt(pos + 3)) &&
    (pos + 4 >= text.length || !_isAsciiDigit(text.codeUnitAt(pos + 4)));

bool _hasTrailingCurrencyUnit(
  String text,
  int pos, {
  List<(int, int)> dateTimeSpans = const [],
}) {
  if (_trailingCjkCurrencyUnitRe.matchAsPrefix(text, pos) != null) {
    return true;
  }
  final isoMatch = _trailingIsoCurrencyUnitRe.matchAsPrefix(text, pos);
  if (isoMatch == null) return false;
  // If the ISO code is immediately followed by horizontal space + a number
  // (e.g. `CNY 62.80`, `USD 14.75`), it prefixes the next amount rather than
  // acting as a suffix currency unit on the preceding identifier or card tail.
  // For ambiguous payment-method labels (e.g. `Card: 1280 JPY 10:15` or
  // `Card: 1280 JPY 2026-12-25`), callers pass `dateTimeSpans` so a following
  // recognized date/time token does not mask the real amount; explicit serial
  // numbers, last-4 labels, card-number labels, and masked cards omit
  // `dateTimeSpans` so those identifiers stay masked.
  final nextAmountMatch = _followingPrefixedAmountRe.matchAsPrefix(
    text,
    isoMatch.end,
  );
  if (nextAmountMatch == null) return true;
  if (dateTimeSpans.isEmpty) return false;
  final nextDigitStart = nextAmountMatch.end - 1;
  if (_skipHorizontalSpaces(text, isoMatch.end) == nextDigitStart) {
    for (final (start, end) in dateTimeSpans) {
      if (nextDigitStart >= start && nextDigitStart < end) {
        return true;
      }
    }
  }
  return false;
}

int _findLineStart(String text, int pos) {
  var i = pos;
  while (i > 0 && !_isLineBreak(text.codeUnitAt(i - 1))) {
    i--;
  }
  return i;
}

List<(int, int)> _collectNonAmountSpansStageB(String text) {
  final dateTimeSpans = <(int, int)>[];
  _collectDateTimeSpans(text, dateTimeSpans);
  final spans = <(int, int)>[...dateTimeSpans];
  _collectRefIdSpans(text, spans);
  _collectLast4LabelSpans(text, spans);
  _collectMaskedCardSpans(text, spans);
  _collectCardNumberSpans(text, spans);
  _collectTaggedCardTailSpans(text, spans, dateTimeSpans);
  return spans;
}

void _collectDateTimeSpans(String text, List<(int, int)> spans) {
  for (final match in _dateSpanRe.allMatches(text)) {
    spans.add((match.start, match.end));
  }
  for (final match in _timeSpanRe.allMatches(text)) {
    spans.add((match.start, match.end));
  }
}

void _collectRefIdSpans(String text, List<(int, int)> spans) {
  for (final match in _refIdLabelRe.allMatches(text)) {
    final pos = _skipOptionalConnector(text, match.end);
    if (pos < text.length && !_isLineBreak(text.codeUnitAt(pos))) {
      final first = text.codeUnitAt(pos);
      if (!_isAsciiDigit(first) && !_isAsciiLetter(first)) continue;
      var end = pos;
      var hasDigit = false;
      while (end < text.length && _isIdChar(text.codeUnitAt(end))) {
        if (_isAsciiDigit(text.codeUnitAt(end))) hasDigit = true;
        end++;
      }
      if (!hasDigit) continue;
      final token = text.substring(pos, end);
      if (_fusedIsoCurrencyAmountRe.hasMatch(token)) continue;
      if (_hasDecimalContinuation(text, end) ||
          _hasThousandsContinuation(text, end) ||
          _hasTrailingCurrencyUnit(text, end)) {
        continue;
      }
      spans.add((match.start, end));
    } else {
      final nextLine = _readNextTrimmedLine(text, pos);
      if (nextLine == null) continue;
      final token = text.substring(nextLine.$1, nextLine.$2);
      if (_isStandaloneIdentifierLine(token)) {
        spans.add((match.start, nextLine.$2));
      }
    }
  }
}

bool _isStandaloneIdentifierLine(String token) {
  if (token.isEmpty) return false;
  final first = token.codeUnitAt(0);
  if (!_isAsciiDigit(first) && !_isAsciiLetter(first)) return false;
  var hasDigit = false;
  var hasNonDigitIdChar = false;
  for (var i = 0; i < token.length; i++) {
    final c = token.codeUnitAt(i);
    if (!_isIdChar(c)) return false;
    if (_isAsciiDigit(c)) {
      hasDigit = true;
    } else {
      hasNonDigitIdChar = true;
    }
  }
  if (!hasDigit || _fusedIsoCurrencyAmountRe.hasMatch(token)) return false;
  return hasNonDigitIdChar || token.length >= 4;
}

void _collectLast4LabelSpans(String text, List<(int, int)> spans) {
  for (final match in _last4LabelRe.allMatches(text)) {
    var pos = _skipOptionalConnector(text, match.end);
    if (pos < text.length && !_isLineBreak(text.codeUnitAt(pos))) {
      final hasParen = _isOpenParen(text.codeUnitAt(pos));
      if (hasParen) pos = _skipHorizontalSpaces(text, pos + 1);

      var hadMask = false;
      final maskPrefix = _maskRunRe.matchAsPrefix(text, pos);
      if (maskPrefix != null) {
        hadMask = true;
        pos = maskPrefix.end;
        while (pos < text.length &&
            (_isHorizontalSpace(text.codeUnitAt(pos)) ||
                text.codeUnitAt(pos) == 0x2D)) {
          pos++;
        }
      }

      final digitEnd = _scanAsciiDigits(text, pos);
      final digitCount = digitEnd - pos;
      if (digitCount < 4 || digitCount > 6) continue;
      if (_hasDecimalContinuation(text, digitEnd)) continue;

      if (hasParen) {
        final closePos = _skipHorizontalSpaces(text, digitEnd);
        if (closePos < text.length &&
            _isCloseParen(text.codeUnitAt(closePos))) {
          spans.add((match.start, closePos + 1));
        }
      } else {
        if (!hadMask && _hasTrailingCurrencyUnit(text, digitEnd)) {
          continue;
        }
        spans.add((match.start, digitEnd));
      }
    } else {
      final nextLine = _readNextTrimmedLine(text, pos);
      if (nextLine == null) continue;
      final token = text.substring(nextLine.$1, nextLine.$2);
      if (token.length == 4 && _isAllAsciiDigits(token)) {
        spans.add((match.start, nextLine.$2));
      }
    }
  }
}

void _collectMaskedCardSpans(String text, List<(int, int)> spans) {
  for (final match in _maskRunRe.allMatches(text)) {
    var spanStart = match.start;
    var spanEnd = match.end;
    var matchedRight = false;

    // Right side: optional same-line tail digits (stopping immediately at
    // non-digits), or standalone 4-digit line after a line-end mask.
    var pos = match.end;
    while (pos < text.length &&
        (_isHorizontalSpace(text.codeUnitAt(pos)) ||
            text.codeUnitAt(pos) == 0x2D)) {
      pos++;
    }
    if (pos < text.length && !_isLineBreak(text.codeUnitAt(pos))) {
      final hasParen = _isOpenParen(text.codeUnitAt(pos));
      var digitStart = hasParen ? _skipHorizontalSpaces(text, pos + 1) : pos;
      final digitEnd = _scanAsciiDigits(text, digitStart);
      final digitCount = digitEnd - digitStart;
      if (digitCount >= 4 &&
          digitCount <= 6 &&
          !_hasDecimalContinuation(text, digitEnd)) {
        if (hasParen) {
          final closePos = _skipHorizontalSpaces(text, digitEnd);
          if (closePos < text.length &&
              _isCloseParen(text.codeUnitAt(closePos))) {
            spanEnd = closePos + 1;
            matchedRight = true;
          }
        } else if (!_hasTrailingCurrencyUnit(text, digitEnd)) {
          spanEnd = digitEnd;
          matchedRight = true;
        }
      }
    }
    if (!matchedRight) {
      final nextLine = _readNextTrimmedLine(text, match.end);
      if (nextLine != null) {
        final token = text.substring(nextLine.$1, nextLine.$2);
        if (token.length == 4 && _isAllAsciiDigits(token)) {
          spanEnd = nextLine.$2;
          matchedRight = true;
        }
      }
    }

    // Left side: NEVER greedily consume arbitrary preceding amounts (protects
    // e.g. `实付 ¥1280 **** 4242`). Include a preceding 4-6 digit BIN only when
    // not preceded by a currency symbol or amount keyword AND either guided by
    // a card label/brand (e.g. `VISA 411111 **** 4242`, `卡号 622202 **** 8821`)
    // or hyphen-connected directly to the mask (e.g. `4111-****-4242`).
    final lineStart = _findLineStart(text, match.start);
    final leftPrefix = text.substring(lineStart, match.start);
    final directLabel = _cardNumberLabelEndRe.firstMatch(leftPrefix);
    if (directLabel != null) {
      spanStart = lineStart + directLabel.start;
    } else {
      var binEnd = match.start;
      var hasHyphenConnector = false;
      while (binEnd > lineStart &&
          (_isHorizontalSpace(text.codeUnitAt(binEnd - 1)) ||
              text.codeUnitAt(binEnd - 1) == 0x2D)) {
        if (text.codeUnitAt(binEnd - 1) == 0x2D) hasHyphenConnector = true;
        binEnd--;
      }
      var binStart = binEnd;
      while (binStart > lineStart &&
          _isAsciiDigit(text.codeUnitAt(binStart - 1))) {
        binStart--;
      }
      final binLen = binEnd - binStart;
      if (binLen >= 4 && binLen <= 6) {
        final beforeBin = text.substring(lineStart, binStart);
        final blockedBeforeBin =
            (binStart > lineStart &&
                (_isCurrencySymbol(text.codeUnitAt(binStart - 1)) ||
                    text.codeUnitAt(binStart - 1) == 0x2E ||
                    text.codeUnitAt(binStart - 1) == 0x2C)) ||
            _amountKeywordEndRe.firstMatch(beforeBin) != null;
        if (!blockedBeforeBin) {
          final binLabel = _cardBinPrefixEndRe.firstMatch(beforeBin);
          if (binLabel != null) {
            spanStart = lineStart + binLabel.start;
          } else if (hasHyphenConnector) {
            spanStart = binStart;
          }
        }
      }
    }

    spans.add((spanStart, spanEnd));
  }
}

void _collectCardNumberSpans(String text, List<(int, int)> spans) {
  for (final match in _cardNumberLabelRe.allMatches(text)) {
    var pos = _skipOptionalConnector(text, match.end);
    if (pos < text.length && !_isLineBreak(text.codeUnitAt(pos))) {
      final hasParen = _isOpenParen(text.codeUnitAt(pos));
      if (hasParen) pos = _skipHorizontalSpaces(text, pos + 1);

      final digitEnd = _scanAsciiDigits(text, pos);
      final digitCount = digitEnd - pos;
      if (_hasDecimalContinuation(text, digitEnd)) continue;

      if (hasParen) {
        if (digitCount < 4 || digitCount > 6) continue;
        final closePos = _skipHorizontalSpaces(text, digitEnd);
        if (closePos < text.length &&
            _isCloseParen(text.codeUnitAt(closePos))) {
          spans.add((match.start, closePos + 1));
        }
      } else {
        if (digitCount < 4 || _hasTrailingCurrencyUnit(text, digitEnd)) {
          continue;
        }
        spans.add((match.start, digitEnd));
      }
    } else {
      final nextLine = _readNextTrimmedLine(text, pos);
      if (nextLine == null) continue;
      final token = text.substring(nextLine.$1, nextLine.$2);
      if (token.length >= 4 && _isAllAsciiDigits(token)) {
        spans.add((match.start, nextLine.$2));
      }
    }
  }
}

void _collectTaggedCardTailSpans(
  String text,
  List<(int, int)> spans,
  List<(int, int)> dateTimeSpans,
) {
  // Explicit parenthesized or colon-separated 4-digit card tails such as
  // `VISA Card (4242)`, `Card: 4242`, `信用卡（8821）`, and `银行卡: 8821`.
  // Bare payment-method amount lines (`Card 1280 JPY`, `Card $14.75`,
  // `Card 14.75 USD`, `信用卡 128.00元`) have no delimiter or carry decimal /
  // currency markers and are preserved intact.
  for (final match in _cardPaymentKeywordRe.allMatches(text)) {
    final pos = _skipHorizontalSpaces(text, match.end);
    if (pos >= text.length || _isLineBreak(text.codeUnitAt(pos))) continue;

    final ch = text.codeUnitAt(pos);
    if (_isOpenParen(ch)) {
      var p = _skipHorizontalSpaces(text, pos + 1);
      if (p < text.length && text.codeUnitAt(p) == 0x23 /* # */ ) {
        p = _skipHorizontalSpaces(text, p + 1);
      } else if (p < text.length && text.codeUnitAt(p) == 0x2A /* * */ ) {
        while (p < text.length && text.codeUnitAt(p) == 0x2A) {
          p++;
        }
        p = _skipHorizontalSpaces(text, p);
      }
      final digitEnd = _scanAsciiDigits(text, p);
      if (digitEnd - p != 4) continue;
      final closePos = _skipHorizontalSpaces(text, digitEnd);
      if (closePos < text.length && _isCloseParen(text.codeUnitAt(closePos))) {
        spans.add((match.start, closePos + 1));
      }
    } else if (ch == 0x3A /* : */ || ch == 0xFF1A /* ： */ ) {
      var p = _skipHorizontalSpaces(text, pos + 1);
      if (p < text.length && text.codeUnitAt(p) == 0x23 /* # */ ) {
        p = _skipHorizontalSpaces(text, p + 1);
      }
      final digitEnd = _scanAsciiDigits(text, p);
      if (digitEnd - p != 4) continue;
      if (_hasDecimalContinuation(text, digitEnd) ||
          _hasTrailingCurrencyUnit(
            text,
            digitEnd,
            dateTimeSpans: dateTimeSpans,
          )) {
        continue;
      }
      spans.add((match.start, digitEnd));
    }
  }
}

({Set<Decimal> numbers, Set<Decimal> percents, Set<int> divisors})
_extractCandidateNumbersStageC(String cleaned) {
  final percents = <Decimal>{};
  for (final match in _percentRe.allMatches(cleaned)) {
    final dec = _parseDecimalStrict(match.group(1));
    if (dec != null && dec > Decimal.zero) {
      percents.add(dec);
    }
  }

  final numbers = <Decimal>{};
  final euroSpans = <(int, int)>[];
  for (final match in _euroNumberRe.allMatches(cleaned)) {
    final token = match.group(0)!.replaceAll('.', '').replaceAll(',', '.');
    final dec = _parseDecimalStrict(token);
    if (dec != null && dec > Decimal.zero) {
      numbers.add(dec);
      euroSpans.add((match.start, match.end));
    }
  }

  final cleanedGeneric = _maskSpansWithSpaces(cleaned, euroSpans);
  for (final match in _numberTokenRe.allMatches(cleanedGeneric)) {
    final token = match.group(0)!.replaceAll(',', '');
    final dec = _parseDecimalStrict(token);
    if (dec != null && dec > Decimal.zero) {
      numbers.add(dec);
    }
  }

  final divisors = <int>{2};
  for (final n in numbers) {
    if (n.isInteger) {
      final iv = n.toBigInt();
      if (iv >= BigInt.from(2) && iv <= BigInt.from(12)) {
        divisors.add(iv.toInt());
      }
    }
  }

  return (numbers: numbers, percents: percents, divisors: divisors);
}

String _maskSpansWithSpaces(String text, List<(int, int)> spans) {
  if (spans.isEmpty) return text;
  final sorted = [...spans]
    ..sort((a, b) {
      final byStart = a.$1.compareTo(b.$1);
      return byStart != 0 ? byStart : a.$2.compareTo(b.$2);
    });

  final merged = <(int, int)>[sorted.first];
  for (var i = 1; i < sorted.length; i++) {
    final (start, end) = sorted[i];
    final (prevStart, prevEnd) = merged.last;
    if (start <= prevEnd) {
      if (end > prevEnd) merged[merged.length - 1] = (prevStart, end);
    } else {
      merged.add((start, end));
    }
  }

  final buf = StringBuffer();
  var cursor = 0;
  for (final (start, end) in merged) {
    if (start > cursor) buf.write(text.substring(cursor, start));
    buf.write(' ' * (end - start));
    cursor = end;
  }
  if (cursor < text.length) buf.write(text.substring(cursor));
  return buf.toString();
}

Set<Decimal> _quantizeDecimalCandidates(Decimal value) => <Decimal>{
  value,
  value.round(scale: 0),
  value.round(scale: 2),
};

Decimal _roundQuotientHalfUp(
  Decimal numerator,
  Decimal denominator,
  int scale,
) {
  final dec = (numerator / denominator).toDecimal(
    scaleOnInfinitePrecision: scale + 8,
  );
  return dec.round(scale: scale);
}

Set<Decimal> _quantizeQuotientCandidates(
  Decimal numerator,
  Decimal denominator,
) {
  final quotient = numerator / denominator;
  final out = <Decimal>{
    quotient.toDecimal(scaleOnInfinitePrecision: 8).round(scale: 0),
    quotient.toDecimal(scaleOnInfinitePrecision: 10).round(scale: 2),
  };
  if (quotient.hasFinitePrecision) {
    out.add(quotient.toDecimal());
  }
  return out;
}

Set<Decimal> _buildDerivedNumbers(
  Set<Decimal> sourceNums,
  Set<Decimal> percents,
  Set<int> divisors,
) {
  final derived = <Decimal>{};
  final numList = [
    for (final n in sourceNums)
      if (n <= _maxDerivationOperand) n,
  ]..sort();
  final capped = numList.take(24).toList(growable: false);

  // Pairwise sums and positive differences.
  for (var i = 0; i < capped.length; i++) {
    final a = capped[i];
    for (var j = i + 1; j < capped.length; j++) {
      final b = capped[j];
      derived.add(a + b);
      final diff = (a - b).abs();
      if (diff > Decimal.zero) derived.add(diff);
    }
  }

  // Total sum when > 2 items.
  if (capped.length > 2) {
    var total = Decimal.zero;
    for (final n in capped) {
      total += n;
    }
    derived.add(total);
  }

  // Equal AA splits (exact & 0/2-decimal rounded parts + remainder).
  for (final a in capped) {
    for (final d in divisors) {
      final div = Decimal.fromInt(d);
      final quotient = a / div;
      final part2 = _roundQuotientHalfUp(a, div, 2);
      final rem2 = a - part2 * Decimal.fromInt(d - 1);
      final part0 = _roundQuotientHalfUp(a, div, 0);
      final rem0 = a - part0 * Decimal.fromInt(d - 1);
      if (quotient.hasFinitePrecision) {
        final exact = quotient.toDecimal();
        if (exact > Decimal.zero) derived.add(exact);
      }
      for (final cand in [part2, rem2, part0, rem0]) {
        if (cand > Decimal.zero) derived.add(cand);
      }
    }
  }

  // Tax-exclusive and tax-inclusive derivations.
  for (final a in capped) {
    for (final pct in percents) {
      if (pct <= Decimal.zero) continue;
      final hundredPlusPct = _hundred + pct;
      final pairs = <(Decimal, Decimal)>[
        // Exclusive tax: a * (pct / 100)
        (a * pct, _hundred),
        // Tax-inclusive total: a * (1 + pct / 100)
        (a * hundredPlusPct, _hundred),
        // Tax-inclusive pre-tax base: a / (1 + pct / 100)
        (a * _hundred, hundredPlusPct),
        // Tax-inclusive tax portion: a - base = a * pct / (100 + pct)
        (a * pct, hundredPlusPct),
      ];
      for (final pair in pairs) {
        if (pair.$1 > Decimal.zero) {
          derived.addAll(_quantizeQuotientCandidates(pair.$1, pair.$2));
        }
      }
    }
  }

  return derived;
}

/// Gate 2: Verifies posting/price amounts anchor to numbers present in
/// [sourceText] (with deterministic tolerance for sums, AA splits, tax rates,
/// and FX conversions matching `zhang_ai.validator.validate_gate2_numeric_anchor`).
List<TallyValidationIssue> validateTallyGate2NumericAnchor(
  TallyTransactionIr ir,
  String? sourceText, {
  bool allowDerived = true,
}) {
  if (sourceText == null) return const [];

  final issues = <TallyValidationIssue>[];
  final extracted = extractTallySourceNumbers(sourceText);
  final sourceNums = extracted.numbers;
  final derivedNums = allowDerived
      ? _buildDerivedNumbers(sourceNums, extracted.percents, extracted.divisors)
      : const <Decimal>{};
  final allAnchored = <Decimal>{...sourceNums, ...derivedNums};

  final perCurrencyAmounts = <String, List<(int, Decimal)>>{};
  for (var idx = 0; idx < ir.postings.length; idx++) {
    final p = ir.postings[idx];
    perCurrencyAmounts.putIfAbsent(p.currency, () => <(int, Decimal)>[]).add((
      idx,
      Decimal.parse(p.amount),
    ));
  }

  var anchoredDirectCount = 0;
  for (var idx = 0; idx < ir.postings.length; idx++) {
    final p = ir.postings[idx];
    final absAmt = Decimal.parse(p.amount).abs();
    if (absAmt > Decimal.zero) {
      final isDirect = sourceNums.contains(absAmt);
      final isDerived = derivedNums.contains(absAmt);

      var isLegSum = false;
      if (!isDirect && !isDerived && allowDerived) {
        final sameCur = [
          for (final pair in perCurrencyAmounts[p.currency]!)
            if (pair.$1 != idx) pair.$2,
        ];
        if (sameCur.isNotEmpty &&
            sameCur.every((x) => allAnchored.contains(x.abs()))) {
          var sum = Decimal.zero;
          for (final x in sameCur) {
            sum += x;
          }
          if (sum.abs() == absAmt) isLegSum = true;
        }
      }

      var isFxConverted = false;
      if (!isDirect && !isDerived && !isLegSum && allowDerived) {
        for (final other in ir.postings) {
          final otherAmt = Decimal.parse(other.amount).abs();
          if (otherAmt == Decimal.zero) continue;
          if (other.unitPrice != null &&
              other.unitPrice!.currency == p.currency) {
            final up = Decimal.parse(other.unitPrice!.amount);
            if (allAnchored.contains(otherAmt) && allAnchored.contains(up)) {
              if (_quantizeDecimalCandidates(otherAmt * up).contains(absAmt)) {
                isFxConverted = true;
                break;
              }
            }
          }
          if (other.totalPrice != null &&
              other.totalPrice!.currency == p.currency) {
            final tp = Decimal.parse(other.totalPrice!.amount);
            if (allAnchored.contains(tp) && absAmt == tp) {
              isFxConverted = true;
              break;
            }
          }
        }
      }

      if (isDirect) {
        anchoredDirectCount++;
      } else if (!isDerived && !isLegSum && !isFxConverted) {
        issues.add(
          TallyValidationIssue(
            gate: 'numeric_anchor',
            code: 'UNANCHORED_AMOUNT',
            message:
                "Amount '${p.amount}' (${p.currency}) is not anchored to any number in source text.",
            path: 'postings[$idx].amount',
          ),
        );
      }
    }

    // Independently validate price annotations even when posting amount is 0.
    if (p.unitPrice != null) {
      final up = Decimal.parse(p.unitPrice!.amount);
      if (!sourceNums.contains(up) &&
          !(allowDerived && derivedNums.contains(up))) {
        var ratioOk = false;
        if (allowDerived && absAmt > Decimal.zero) {
          for (final sn in sourceNums) {
            if (_quantizeQuotientCandidates(sn, absAmt).contains(up)) {
              ratioOk = true;
              break;
            }
          }
        }
        if (!ratioOk) {
          issues.add(
            TallyValidationIssue(
              gate: 'numeric_anchor',
              code: 'UNANCHORED_UNIT_PRICE',
              message:
                  "Unit price '${p.unitPrice!.amount}' is not anchored to source text.",
              path: 'postings[$idx].unit_price.amount',
            ),
          );
        }
      }
    }

    if (p.totalPrice != null) {
      final tp = Decimal.parse(p.totalPrice!.amount);
      if (!sourceNums.contains(tp) &&
          !(allowDerived && derivedNums.contains(tp))) {
        issues.add(
          TallyValidationIssue(
            gate: 'numeric_anchor',
            code: 'UNANCHORED_TOTAL_PRICE',
            message:
                "Total price '${p.totalPrice!.amount}' is not anchored to source text.",
            path: 'postings[$idx].total_price.amount',
          ),
        );
      }
    }
  }

  if (sourceNums.isNotEmpty && anchoredDirectCount == 0 && issues.isEmpty) {
    final hasDerivedFromSource = ir.postings.any(
      (p) => derivedNums.contains(Decimal.parse(p.amount).abs()),
    );
    if (!hasDerivedFromSource) {
      issues.add(
        const TallyValidationIssue(
          gate: 'numeric_anchor',
          code: 'NO_ANCHORED_AMOUNTS',
          message: 'No posting amount anchors to the source text.',
          path: 'postings',
        ),
      );
    }
  } else if (sourceNums.isEmpty) {
    issues.add(
      const TallyValidationIssue(
        gate: 'numeric_anchor',
        code: 'NO_SOURCE_NUMBERS',
        message:
            'Source text contains no numeric values to anchor posting amounts.',
        path: 'postings',
      ),
    );
  }

  return issues;
}

/// Gate 3: Exact [Decimal] per-currency double-entry balance check.
List<TallyValidationIssue> validateTallyGate3Balance(
  TallyTransactionIr ir, {
  Decimal? fxTolerance,
}) {
  final tolFx = fxTolerance ?? _defaultFxTolerance;
  final issues = <TallyValidationIssue>[];
  final buckets = <String, Decimal>{};
  final fxCurrencies = <String>{};
  var allZero = true;

  for (var idx = 0; idx < ir.postings.length; idx++) {
    final p = ir.postings[idx];
    final amt = Decimal.parse(p.amount);
    if (amt == Decimal.zero) {
      if (p.unitPrice != null || p.totalPrice != null) {
        issues.add(
          TallyValidationIssue(
            gate: 'balance',
            code: 'ZERO_AMOUNT_WITH_PRICE',
            message: 'Zero-amount posting cannot carry a conversion price.',
            path: 'postings[$idx]',
          ),
        );
      }
      continue;
    }
    allZero = false;

    if (p.unitPrice != null) {
      final converted = amt * Decimal.parse(p.unitPrice!.amount);
      final cur = p.unitPrice!.currency;
      buckets[cur] = (buckets[cur] ?? Decimal.zero) + converted;
      // Only unit-price (@) conversions introduce rounding tolerance.
      fxCurrencies.add(cur);
    } else if (p.totalPrice != null) {
      final tp = Decimal.parse(p.totalPrice!.amount);
      final signedTp = amt > Decimal.zero ? tp : -tp;
      final cur = p.totalPrice!.currency;
      buckets[cur] = (buckets[cur] ?? Decimal.zero) + signedTp;
    } else {
      buckets[p.currency] = (buckets[p.currency] ?? Decimal.zero) + amt;
    }
  }

  if (allZero) {
    issues.add(
      const TallyValidationIssue(
        gate: 'balance',
        code: 'ZERO_TRANSACTION',
        message: 'All postings have zero amount.',
        path: 'postings',
      ),
    );
    return issues;
  }

  final sortedCurrencies = buckets.keys.toList()..sort(compareCodePoints);
  for (final currency in sortedCurrencies) {
    final residual = buckets[currency]!;
    final tol = fxCurrencies.contains(currency) ? tolFx : Decimal.zero;
    if (residual.abs() > tol) {
      issues.add(
        TallyValidationIssue(
          gate: 'balance',
          code: 'UNBALANCED_CURRENCY',
          message:
              "Currency '$currency' does not balance: residual is $residual (tolerance $tol).",
          path: 'postings',
        ),
      );
    }
  }

  return issues;
}

/// Gate 4: Strict open Chart-of-Accounts whitelist check.
///
/// Rejects every account not in [openAccounts] (and, when [allowSentinels] is
/// `true`, [tallySentinelAccounts]).
List<TallyValidationIssue> validateTallyGate4Accounts(
  TallyTransactionIr ir,
  Iterable<String> openAccounts, {
  bool allowSentinels = true,
}) {
  final allowed = <String>{...openAccounts};
  if (allowSentinels) allowed.addAll(tallySentinelAccounts);

  final issues = <TallyValidationIssue>[];
  for (var idx = 0; idx < ir.postings.length; idx++) {
    final acct = ir.postings[idx].account;
    if (!allowed.contains(acct)) {
      final code = (!allowSentinels && tallySentinelAccounts.contains(acct))
          ? 'UNRESOLVED_SENTINEL'
          : 'ACCOUNT_DOES_NOT_EXIST';
      issues.add(
        TallyValidationIssue(
          gate: 'accounts',
          code: code,
          message: "Account '$acct' is not in the allowed active account set.",
          path: 'postings[$idx].account',
        ),
      );
    }
  }
  return issues;
}

/// Runs Gates 1–4 deterministically on a parsed JSON map or [TallyTransactionIr].
TallyValidationReport validateTallyTransaction(
  Object? raw, {
  required Iterable<String> openAccounts,
  String? sourceText,
  bool allowSentinels = true,
  bool allowDerivedNumbers = true,
  Decimal? fxTolerance,
}) {
  final gateResults = <String, bool>{
    'schema': false,
    'numeric_anchor': false,
    'balance': false,
    'accounts': false,
  };
  final allIssues = <TallyValidationIssue>[];

  // Gate 1: Schema & sentinel consistency
  final (g1Issues, ir) = validateTallyGate1Schema(raw);
  gateResults['schema'] = g1Issues.isEmpty;
  allIssues.addAll(g1Issues);
  if (ir == null) {
    return TallyValidationReport(
      valid: false,
      issues: List.unmodifiable(allIssues),
      gateResults: Map.unmodifiable(gateResults),
      ir: null,
    );
  }

  // Gate 2: Source numeric anchoring
  final g2Issues = validateTallyGate2NumericAnchor(
    ir,
    sourceText,
    allowDerived: allowDerivedNumbers,
  );
  gateResults['numeric_anchor'] = g2Issues.isEmpty;
  allIssues.addAll(g2Issues);

  // Gate 3: Exact Decimal per-currency balance
  final g3Issues = validateTallyGate3Balance(ir, fxTolerance: fxTolerance);
  gateResults['balance'] = g3Issues.isEmpty;
  allIssues.addAll(g3Issues);

  // Gate 4: Open-account whitelist
  final g4Issues = validateTallyGate4Accounts(
    ir,
    openAccounts,
    allowSentinels: allowSentinels,
  );
  gateResults['accounts'] = g4Issues.isEmpty;
  allIssues.addAll(g4Issues);

  return TallyValidationReport(
    valid: allIssues.isEmpty,
    issues: List.unmodifiable(allIssues),
    gateResults: Map.unmodifiable(gateResults),
    ir: ir,
    sanitizedTags: sanitizeTallyTags(ir.tags),
    sentinelsUsed: List.unmodifiable(ir.sentinelAccountsUsed),
  );
}

/// Parses raw model output text into JSON and runs Gates 1–4.
TallyValidationReport parseAndValidateTallyOutput(
  String rawModelOutput, {
  required Iterable<String> openAccounts,
  String? sourceText,
  bool allowSentinels = true,
  bool allowDerivedNumbers = true,
  Decimal? fxTolerance,
}) {
  final parsed = extractTallyJsonObject(rawModelOutput);
  if (parsed == null) {
    return const TallyValidationReport(
      valid: false,
      issues: [
        TallyValidationIssue(
          gate: 'schema',
          code: 'INVALID_JSON',
          message: 'Model output did not contain a parseable JSON object.',
        ),
      ],
      gateResults: {
        'schema': false,
        'numeric_anchor': false,
        'balance': false,
        'accounts': false,
      },
      ir: null,
    );
  }
  return validateTallyTransaction(
    parsed,
    openAccounts: openAccounts,
    sourceText: sourceText,
    allowSentinels: allowSentinels,
    allowDerivedNumbers: allowDerivedNumbers,
    fxTolerance: fxTolerance,
  );
}
