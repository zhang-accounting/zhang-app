import 'package:flutter/material.dart';

import '../../data/models/amount.dart';
import '../../data/models/commodity.dart';
import '../theme/app_theme.dart';
import '../utils/money.dart';

/// Formats [amount] using its commodity's precision and rounding while always
/// showing the commodity code (e.g. `2,480 JPY`, `12.50 USD`), avoiding symbol
/// ambiguity between currencies that share a prefix such as `¥`.
String formatAmountWithCode(
  Amount amount,
  Map<String, Commodity>? commodities, {
  bool signed = false,
}) {
  final c = commodities?[amount.commodity];
  return c != null
      ? c.formatWithCode(amount.number, signed: signed)
      : formatMoney(amount.number, amount.commodity, signed: signed);
}

/// Formats unconverted [amounts] with explicit commodity codes, joined by `, `.
String formatUnconvertedAmounts(
  Iterable<Amount> amounts,
  Map<String, Commodity>? commodities, {
  bool signed = false,
}) => [
  for (final a in amounts) formatAmountWithCode(a, commodities, signed: signed),
].join(', ');

/// Muted info row listing amounts omitted from the operating-currency total
/// because the server had no price to convert them.
class UnconvertedNotice extends StatelessWidget {
  const UnconvertedNotice({super.key, required this.text, this.compact = false});

  final String text;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final base = compact ? theme.textTheme.labelSmall : theme.textTheme.bodySmall;
    final style = (base ?? const TextStyle()).copyWith(
      color: scheme.onSurfaceVariant,
      fontFeatures: kAmountFontFeatures,
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.only(top: compact ? 1 : 2),
          child: Icon(
            Icons.info_outline,
            size: compact ? 13 : 14,
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(width: 4),
        Expanded(child: Text(text, style: style)),
      ],
    );
  }
}
