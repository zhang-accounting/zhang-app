import 'package:decimal/decimal.dart';
import 'package:flutter/foundation.dart';

import 'json_utils.dart';

/// `{"number": "<decimal string>", "commodity": "CNY"}`.
@immutable
class Amount {
  const Amount(this.number, this.commodity);

  factory Amount.fromJson(Object? json) {
    final m = asMap(json, 'amount');
    return Amount(parseDecimal(m['number'], 'amount.number'), reqString(m, 'commodity'));
  }

  /// Convenience for `Amount(Decimal.parse(number), commodity)`.
  factory Amount.parse(String number, String commodity) =>
      Amount(Decimal.parse(number), commodity);

  static Amount? fromJsonOrNull(Object? json) =>
      json == null ? null : Amount.fromJson(json);

  final Decimal number;
  final String commodity;

  bool get isZero => number == Decimal.zero;
  bool get isNegative => number < Decimal.zero;

  Amount operator -() => Amount(-number, commodity);

  /// Number serialised as a string (see [decimalToJson]), padded to at least
  /// [minScale] decimals.
  Map<String, Object?> toJson({int? minScale}) =>
      {'number': decimalToJson(number, minScale: minScale), 'commodity': commodity};

  @override
  bool operator ==(Object other) =>
      other is Amount && other.number == number && other.commodity == commodity;

  @override
  int get hashCode => Object.hash(number, commodity);

  @override
  String toString() => '$number $commodity';
}

/// `{"calculated": Amount, "detail": {"<commodity>": "<decimal>"}}`.
///
/// [calculated] is converted to the operating currency by the server (latest
/// price on or before the date, inverse prices and cost currencies included;
/// a commodity it cannot value counts 0); [detail] holds the raw
/// per-commodity sums; [unconverted] holds non-zero positions that stayed in
/// another commodity because the server had no price to convert them.
@immutable
class CalculatedAmount {
  const CalculatedAmount({
    required this.calculated,
    this.detail = const {},
    this.unconverted = const {},
  });

  factory CalculatedAmount.fromJson(Object? json) {
    final m = asMap(json, 'calculated amount');
    return CalculatedAmount(
      calculated: Amount.fromJson(m['calculated']),
      detail: decimalMap(m['detail']),
    );
  }

  final Amount calculated;
  final Map<String, Decimal> detail;
  final Map<String, Decimal> unconverted;

  /// Non-zero per-commodity entries, sorted by commodity name.
  List<Amount> get nonZeroDetail {
    final keys = detail.keys.toList()..sort();
    return [
      for (final k in keys)
        if (detail[k] != Decimal.zero) Amount(detail[k]!, k),
    ];
  }

  /// Whether any commodity could not be converted into [calculated]'s
  /// commodity.
  bool get hasUnconverted => unconverted.values.any((v) => v != Decimal.zero);

  /// Non-zero unconverted per-commodity entries, sorted by commodity name.
  List<Amount> get nonZeroUnconverted {
    final keys = unconverted.keys.toList()..sort();
    return [
      for (final k in keys)
        if (unconverted[k] != Decimal.zero) Amount(unconverted[k]!, k),
    ];
  }

  Map<String, Object?> toJson() => {
    'calculated': calculated.toJson(),
    'detail': {for (final e in detail.entries) e.key: decimalToJson(e.value)},
  };

  @override
  bool operator ==(Object other) =>
      other is CalculatedAmount &&
      other.calculated == calculated &&
      mapEquals(other.detail, detail) &&
      mapEquals(other.unconverted, unconverted);

  @override
  int get hashCode => Object.hash(
    calculated,
    Object.hashAllUnordered(detail.entries.map((e) => Object.hash(e.key, e.value))),
    Object.hashAllUnordered(unconverted.entries.map((e) => Object.hash(e.key, e.value))),
  );
}

/// `{key, value}` pairs used for transaction metas and options.
@immutable
class Meta {
  const Meta(this.key, this.value);

  factory Meta.fromJson(Object? json) {
    final m = asMap(json, 'meta');
    return Meta(reqString(m, 'key'), '${m['value'] ?? ''}');
  }

  final String key;
  final String value;

  Map<String, Object?> toJson() => {'key': key, 'value': value};

  @override
  bool operator ==(Object other) => other is Meta && other.key == key && other.value == value;

  @override
  int get hashCode => Object.hash(key, value);
}
