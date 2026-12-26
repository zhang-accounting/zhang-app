import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'tally_models.dart';

final _ruleDefRe = RegExp(r'^([a-z][a-z0-9-]*)\s*::=\s*(.+)$');
final _ruleRefRe = RegExp(r'\b([a-z][a-z0-9-]*)\b');

/// Compiles a Dart string into a GBNF literal matching its exact JSON string
/// representation (preserving Unicode characters unescaped, matching Python
/// `json.dumps(value, ensure_ascii=False)`).
String _gbnfEscapeJsonString(String value) {
  final jsonLiteral = jsonEncode(value);
  final gbnfEscaped = jsonLiteral
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"');
  return '"$gbnfEscaped"';
}

/// Verification result for a compiled GBNF grammar.
@immutable
class TallyGbnfCheckResult {
  const TallyGbnfCheckResult({
    required this.valid,
    required this.errors,
    required this.ruleCount,
    required this.accountCount,
  });

  final bool valid;
  final List<String> errors;
  final int ruleCount;
  final int accountCount;
}

/// Compiles an active Chart of Accounts into a strict 12-key ordered
/// `llama.cpp` GBNF grammar.
///
/// Mathematically restricts every `posting.account` to:
/// `ActiveAccounts U {"__UNCERTAIN__", "__PROPOSE_NEW__"}` (when
/// [includeSentinels] is `true`).
String compileTallyGbnf(
  Iterable<String> activeAccounts, {
  Iterable<String>? activeCurrencies,
  bool includeSentinels = true,
}) {
  final dedupAccounts =
      activeAccounts
          .map((a) => a.trim())
          .where((a) => a.isNotEmpty)
          .toSet()
          .toList()
        ..sort(compareCodePoints);

  if (includeSentinels) {
    for (final sentinel in const [
      tallyUncertainAccount,
      tallyProposeNewAccount,
    ]) {
      if (!dedupAccounts.contains(sentinel)) {
        dedupAccounts.add(sentinel);
      }
    }
  }

  if (dedupAccounts.isEmpty) {
    throw ArgumentError(
      'Cannot compile GBNF grammar with an empty account list.',
    );
  }

  final accountAlts = dedupAccounts.map(_gbnfEscapeJsonString).join(' | ');

  final String currencyRule;
  final rawCurrencies = activeCurrencies?.toList(growable: false);
  if (rawCurrencies != null && rawCurrencies.isNotEmpty) {
    final dedupCurrencies =
        rawCurrencies
            .map((c) => c.trim())
            .where((c) => c.isNotEmpty)
            .toSet()
            .toList()
          ..sort(compareCodePoints);
    if (dedupCurrencies.isEmpty) {
      throw ArgumentError('activeCurrencies must not be empty when provided.');
    }
    currencyRule = dedupCurrencies.map(_gbnfEscapeJsonString).join(' | ');
  } else {
    currencyRule = r'"\"" [A-Z] [A-Z0-9._-]* "\""';
  }

  final lines = <String>[
    r'root ::= ws "{" ws date-kv "," ws time-kv "," ws flag-kv "," ws payee-kv "," ws narration-kv "," ws postings-kv "," ws tags-kv "," ws links-kv "," ws meta-kv "," ws confidence-kv "," ws suggested-account-kv "," ws note-kv ws "}" ws',
    r'date-kv ::= "\"date\"" ws ":" ws date-str',
    r'time-kv ::= "\"time\"" ws ":" ws ( "null" | time-str )',
    r'flag-kv ::= "\"flag\"" ws ":" ws ( "\"*\"" | "\"!\"" )',
    r'payee-kv ::= "\"payee\"" ws ":" ws string',
    r'narration-kv ::= "\"narration\"" ws ":" ws string',
    r'postings-kv ::= "\"postings\"" ws ":" ws "[" ws posting ( "," ws posting )+ ws "]"',
    r'posting ::= "{" ws "\"account\"" ws ":" ws account-enum "," ws "\"amount\"" ws ":" ws decimal-str "," ws "\"currency\"" ws ":" ws currency-val ( "," ws "\"unit_price\"" ws ":" ws price-or-null )? ( "," ws "\"total_price\"" ws ":" ws price-or-null )? ( "," ws "\"comment\"" ws ":" ws string-or-null )? ws "}"',
    'account-enum ::= $accountAlts',
    'currency-val ::= $currencyRule',
    r'price-or-null ::= "null" | price-obj',
    r'price-obj ::= "{" ws "\"amount\"" ws ":" ws pos-decimal-str "," ws "\"currency\"" ws ":" ws currency-val ws "}"',
    r'tags-kv ::= "\"tags\"" ws ":" ws tag-array',
    r'links-kv ::= "\"links\"" ws ":" ws tag-array',
    r'tag-array ::= "[" ws ( tag-str ( "," ws tag-str )* )? ws "]"',
    r'tag-str ::= "\"" [A-Za-z0-9_./-]+ "\""',
    r'meta-kv ::= "\"meta\"" ws ":" ws meta-obj',
    r'meta-obj ::= "{" ws ( meta-pair ( "," ws meta-pair )* )? ws "}"',
    r'meta-pair ::= meta-key ws ":" ws string',
    r'meta-key ::= "\"" [A-Za-z_] [A-Za-z0-9_-]* "\""',
    r'confidence-kv ::= "\"confidence\"" ws ":" ws ( "\"high\"" | "\"medium\"" | "\"low\"" )',
    r'suggested-account-kv ::= "\"suggested_account\"" ws ":" ws string-or-null',
    r'note-kv ::= "\"note\"" ws ":" ws string-or-null',
    r'date-str ::= "\"" [0-9] [0-9] [0-9] [0-9] "-" [0-9] [0-9] "-" [0-9] [0-9] "\""',
    r'time-str ::= "\"" [0-9] [0-9] ":" [0-9] [0-9] ( ":" [0-9] [0-9] )? "\""',
    r'decimal-str ::= "\"" "-"? ( "0" | [1-9] [0-9]* ) ( "." [0-9]+ )? "\""',
    r'pos-decimal-str ::= "\"" ( "0" | [1-9] [0-9]* ) ( "." [0-9]+ )? "\""',
    r'string-or-null ::= "null" | string',
    r'string ::= "\"" char* "\""',
    r'char ::= [^"\\\x00-\x1F] | "\\" ( ["\\/bfnrt] | "u" [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F] )',
    r'ws ::= [ \t\n\r]*',
  ];

  return '${lines.join('\n')}\n';
}

String _stripLiteralsAndClasses(String expr) {
  final out = StringBuffer();
  var i = 0;
  final n = expr.length;
  var inQuote = false;
  var inClass = false;
  while (i < n) {
    final ch = expr[i];
    if (inQuote) {
      if (ch == r'\' && i + 1 < n) {
        i += 2;
        continue;
      }
      if (ch == '"') inQuote = false;
      i++;
    } else if (inClass) {
      if (ch == r'\' && i + 1 < n) {
        i += 2;
        continue;
      }
      if (ch == ']') inClass = false;
      i++;
    } else {
      if (ch == '"') {
        inQuote = true;
        out.write(' ');
        i++;
      } else if (ch == '[') {
        inClass = true;
        out.write(' ');
        i++;
      } else {
        out.write(ch);
        i++;
      }
    }
  }
  return out.toString();
}

/// Validates syntax, balanced delimiters, rule closure, and sentinel presence
/// in a compiled GBNF grammar.
TallyGbnfCheckResult validateTallyGbnf(
  String grammar, {
  bool expectSentinels = true,
}) {
  final errors = <String>[];
  final defined = <String, String>{};

  final rawLines = const LineSplitter().convert(grammar);
  for (var idx = 0; idx < rawLines.length; idx++) {
    final lineno = idx + 1;
    final line = rawLines[idx].trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final match = _ruleDefRe.firstMatch(line);
    if (match == null) {
      errors.add('Line $lineno: invalid GBNF rule syntax.');
      continue;
    }
    final name = match.group(1)!;
    final rhs = match.group(2)!;
    if (defined.containsKey(name)) {
      errors.add("Line $lineno: duplicate rule '$name'.");
    }
    defined[name] = rhs;
  }

  if (!defined.containsKey('root')) {
    errors.add("Missing required 'root' rule.");
  }

  for (final entry in defined.entries) {
    final name = entry.key;
    final rhs = entry.value;
    var inQuote = false;
    var inClass = false;
    var parenDepth = 0;
    var i = 0;
    while (i < rhs.length) {
      final ch = rhs[i];
      if (inQuote) {
        if (ch == r'\' && i + 1 < rhs.length) {
          i += 2;
          continue;
        }
        if (ch == '"') inQuote = false;
      } else if (inClass) {
        if (ch == r'\' && i + 1 < rhs.length) {
          i += 2;
          continue;
        }
        if (ch == ']') inClass = false;
      } else {
        if (ch == '"') {
          inQuote = true;
        } else if (ch == '[') {
          inClass = true;
        } else if (ch == '(') {
          parenDepth++;
        } else if (ch == ')') {
          parenDepth--;
          if (parenDepth < 0) {
            errors.add("Rule '$name': unmatched ')'.");
            break;
          }
        }
      }
      i++;
    }
    if (inQuote) errors.add("Rule '$name': unterminated string literal.");
    if (inClass) errors.add("Rule '$name': unterminated character class.");
    if (parenDepth != 0) errors.add("Rule '$name': unbalanced parentheses.");

    final stripped = _stripLiteralsAndClasses(rhs);
    for (final m in _ruleRefRe.allMatches(stripped)) {
      final ref = m.group(1)!;
      if (!defined.containsKey(ref)) {
        errors.add("Rule '$name' references undefined rule '$ref'.");
      }
    }
  }

  final acctRhs = defined['account-enum'] ?? '';
  final acctCount = acctRhs.isEmpty ? 0 : '|'.allMatches(acctRhs).length + 1;
  if (expectSentinels) {
    if (!acctRhs.contains(tallyUncertainAccount)) {
      errors.add("account-enum is missing sentinel '$tallyUncertainAccount'.");
    }
    if (!acctRhs.contains(tallyProposeNewAccount)) {
      errors.add("account-enum is missing sentinel '$tallyProposeNewAccount'.");
    }
  }

  return TallyGbnfCheckResult(
    valid: errors.isEmpty,
    errors: List.unmodifiable(errors),
    ruleCount: defined.length,
    accountCount: acctCount,
  );
}
