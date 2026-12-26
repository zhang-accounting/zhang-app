import 'package:decimal/decimal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zhang_app/features/tally/tally.dart';
import 'package:zhang_app/features/transaction_new/transaction_history.dart';

void main() {
  group('normalizeNfkc', () {
    test(
      'normalizes fullwidth ASCII, spaces, currency, and halfwidth katakana',
      () {
        expect(normalizeNfkc('１，３８２円　ＡＢＣ'), '1,382円 ABC');
        expect(normalizeNfkc('￥６２．８０'), '¥62.80');
        expect(normalizeNfkc('ｾﾌﾞﾝ-ｲﾚﾌﾞﾝ ﾗｰﾒﾝ ﾊﾟﾝ ｳﾞ'), 'セブン-イレブン ラーメン パン ヴ');
      },
    );
  });

  group('deterministic KV prefix ordering and large CoA pruning', () {
    test('<=150 accounts preserve all accounts in deterministic order for KV cache hits', () {
      final accountsA = [
        'Expenses:Food:Coffee',
        'Assets:WeChat',
        'Assets:Bank:CMB',
        'Expenses:Food:Dining',
        'Assets:WeChat', // duplicate
      ];
      final accountsB = [
        'Assets:Bank:CMB',
        'Expenses:Food:Dining',
        'Assets:WeChat',
        'Expenses:Food:Coffee',
      ];

      final recalledA = recallTallyAccounts('coffee 20', accountsA);
      final recalledB = recallTallyAccounts('dinner 80', accountsB);
      expect(recalledA, equals(recalledB));
      expect(recalledA, [
        'Assets:Bank:CMB',
        'Assets:WeChat',
        'Expenses:Food:Coffee',
        'Expenses:Food:Dining',
      ]);

      final promptA = buildTallyChatMlPrompt(
        systemPrompt: buildTallySystemPrompt(recalledA, defaultCurrency: 'CNY'),
        userPrompt: buildTallyUserPrompt('coffee 20'),
      );
      final promptB = buildTallyChatMlPrompt(
        systemPrompt: buildTallySystemPrompt(recalledB, defaultCurrency: 'CNY'),
        userPrompt: buildTallyUserPrompt('dinner 80'),
      );
      expect(promptA.systemPrefix, equals(promptB.systemPrefix));
      expect(promptA.systemPrefixHash, equals(promptB.systemPrefixHash));
      expect(promptA.userSuffix, isNot(equals(promptB.userSuffix)));
    });

    test('>150 accounts prune to Top-50 while guaranteeing source and fallback funding accounts', () {
      final largeCoa = <String>[
        for (var i = 0; i < 180; i++)
          'Expenses:Misc:Cat${i.toString().padLeft(3, '0')}',
        'Expenses:Food:Coffee',
        'Expenses:食費:外食:ラーメン',
        'Assets:Bank:CMB',
        'Assets:WeChat',
        'Liabilities:CreditCard:Visa',
      ];

      final recalled = recallTallyAccounts(
        '一蘭ラーメン 1280円',
        largeCoa,
        accountNotes: const {'Assets:Bank:CMB': '招商银行储蓄卡'},
        sourceAccount: 'Assets:WeChat',
        fallbackFundingAccounts: const [
          'Assets:Bank:CMB',
          'Liabilities:CreditCard:Visa',
        ],
      );

      expect(recalled.length, lessThanOrEqualTo(tallyDefaultRecallTopK));
      expect(recalled, contains('Expenses:食費:外食:ラーメン'));
      expect(recalled, contains('Assets:WeChat'));
      expect(recalled, contains('Assets:Bank:CMB'));
      expect(recalled, contains('Liabilities:CreditCard:Visa'));

      // Deterministic Unicode code-point sort order.
      final sortedCopy = [...recalled]..sort(compareCodePoints);
      expect(recalled, equals(sortedCopy));
    });
  });

  group('high-threshold few-shot retrieval (>= 0.45)', () {
    final history = [
      HistoryEntry(
        datetime: DateTime(2026, 12, 20, 9, 15),
        payee: '瑞幸咖啡',
        narration: '生椰拿铁',
        postings: [
          HistoryPosting('Expenses:Food:Coffee', Decimal.parse('16.50'), 'CNY'),
          HistoryPosting('Assets:WeChat', Decimal.parse('-16.50'), 'CNY'),
        ],
      ),
      HistoryEntry(
        datetime: DateTime(2026, 12, 22, 10, 0),
        payee: '瑞幸咖啡',
        narration: '生椰拿铁',
        postings: [
          HistoryPosting('Expenses:Food:Coffee', Decimal.parse('18.00'), 'CNY'),
          HistoryPosting('Assets:WeChat', Decimal.parse('-18.00'), 'CNY'),
        ],
      ),
      HistoryEntry(
        datetime: DateTime(2026, 12, 23, 18, 30),
        payee: '瑞幸咖啡',
        narration: '厚乳拿铁',
        postings: [
          HistoryPosting('Expenses:Food:Coffee', Decimal.parse('19.90'), 'CNY'),
          HistoryPosting('Assets:WeChat', Decimal.parse('-19.90'), 'CNY'),
        ],
      ),
      HistoryEntry(
        datetime: DateTime(2026, 12, 21, 19, 0),
        payee: '海底捞',
        narration: '聚餐',
        postings: [
          HistoryPosting(
            'Expenses:Food:Dining',
            Decimal.parse('240.00'),
            'CNY',
          ),
          HistoryPosting('Assets:Bank:CMB', Decimal.parse('-240.00'), 'CNY'),
        ],
      ),
      HistoryEntry(
        datetime: DateTime(2026, 12, 19, 8, 30),
        payee: '北京地铁',
        narration: '通勤',
        postings: [
          HistoryPosting(
            'Expenses:Transport:Subway',
            Decimal.parse('6.00'),
            'CNY',
          ),
          HistoryPosting('Assets:WeChat', Decimal.parse('-6.00'), 'CNY'),
        ],
      ),
    ];

    test('injects at most Top-2 matches when similarity >= 0.45', () {
      final matches = retrieveTallyFewShotFromHistory(
        '瑞幸咖啡 生椰拿铁 16.5',
        history,
        sourceAccount: 'Assets:WeChat',
        activeAccounts: const ['Expenses:Food:Coffee', 'Assets:WeChat'],
      );
      expect(matches, hasLength(2));
      expect(
        matches.every((m) => m.score >= tallyDefaultFewShotMinScore),
        isTrue,
      );
      expect(matches.first.entry.payee, '瑞幸咖啡');
      expect(matches.first.entry.irDict, isNotNull);
    });

    test('drops low-similarity entries below 0.45 to protect __PROPOSE_NEW__ recall', () {
      final matches = retrieveTallyFewShotFromHistory(
        '宠物医院给猫打疫苗 350元',
        history,
        sourceAccount: 'Assets:Bank:CMB',
        activeAccounts: const [
          'Expenses:Food:Coffee',
          'Assets:WeChat',
          'Assets:Bank:CMB',
        ],
      );
      expect(matches, isEmpty);
    });

    test('filters out historical entries targeting closed/non-active accounts, closed source accounts, or unbalanced postings', () {
      final matchesClosedTarget = retrieveTallyFewShotFromHistory(
        '瑞幸咖啡 生椰拿铁 16.5',
        history,
        sourceAccount: 'Assets:WeChat',
        activeAccounts: const ['Assets:WeChat', 'Expenses:Food:Dining'],
      );
      expect(matchesClosedTarget, isEmpty);

      final matchesClosedSource = retrieveTallyFewShotFromHistory(
        '瑞幸咖啡 生椰拿铁 16.5',
        history,
        sourceAccount: 'Assets:Bank:CMB',
        activeAccounts: const ['Expenses:Food:Coffee', 'Assets:Bank:CMB'],
      );
      expect(matchesClosedSource, isEmpty);

      final brokenHistory = [
        HistoryEntry(
          datetime: DateTime(2026, 12, 24),
          payee: '瑞幸咖啡',
          narration: '生椰拿铁',
          postings: [
            HistoryPosting(
              'Expenses:Food:Coffee',
              Decimal.parse('16.50'),
              'CNY',
            ),
            HistoryPosting('Assets:WeChat', Decimal.parse('-15.00'), 'CNY'),
          ],
        ),
        HistoryEntry(
          datetime: DateTime(2026, 12, 25),
          payee: '瑞幸咖啡',
          narration: '生椰拿铁',
          postings: [
            HistoryPosting(
              'Expenses:Food:Coffee',
              Decimal.parse('16.50'),
              'CNY',
            ),
          ],
        ),
      ];
      expect(
        retrieveTallyFewShotFromHistory(
          '瑞幸咖啡 生椰拿铁 16.5',
          brokenHistory,
          sourceAccount: 'Assets:WeChat',
          activeAccounts: const ['Expenses:Food:Coffee', 'Assets:WeChat'],
        ),
        isEmpty,
      );
    });
  });

  group('resolveTallySourceAccount', () {
    const accounts = [
      TallyAccountContext(name: 'Assets:Bank:CMB', alias: '招商银行储蓄卡'),
      TallyAccountContext(name: 'Assets:WeChat', alias: '微信支付'),
      TallyAccountContext(name: 'Liabilities:CreditCard:Visa', alias: '招行Visa'),
      TallyAccountContext(name: 'Assets:OldCard', alias: '旧卡', isOpen: false),
    ];

    test('matches funding account mentioned by alias or segment and ignores closed accounts', () {
      expect(
        resolveTallySourceAccount(
          '微信支付 买咖啡 20',
          accounts,
          defaultFunding: 'Assets:Bank:CMB',
        ),
        'Assets:WeChat',
      );
      expect(
        resolveTallySourceAccount(
          '用招行Visa刷卡 100',
          accounts,
          defaultFunding: 'Assets:WeChat',
        ),
        'Liabilities:CreditCard:Visa',
      );
      // Closed account mentioned in text must not be selected.
      expect(
        resolveTallySourceAccount(
          '旧卡消费 50',
          accounts,
          defaultFunding: 'Assets:Bank:CMB',
        ),
        'Assets:Bank:CMB',
      );
      // Unmentioned funding falls back to open defaultFunding.
      expect(
        resolveTallySourceAccount(
          '买咖啡 20',
          accounts,
          defaultFunding: 'Assets:Bank:CMB',
        ),
        'Assets:Bank:CMB',
      );
      // Closed or nonexistent defaultFunding must return null rather than leaking.
      expect(
        resolveTallySourceAccount(
          '买咖啡 20',
          accounts,
          defaultFunding: 'Assets:OldCard',
        ),
        isNull,
      );
      expect(
        resolveTallySourceAccount(
          '买咖啡 20',
          accounts,
          defaultFunding: 'Assets:DoesNotExist',
        ),
        isNull,
      );
    });
  });

  group('GBNF compiler and validator edge cases', () {
    test('escapes special characters and preserves exact 12-key order', () {
      final grammar = compileTallyGbnf(
        const [
          'Assets:Bank:Checking',
          'Expenses:Food:Cafe_24-7.v2',
          'Expenses:食費:ラーメン',
        ],
        activeCurrencies: const ['JPY', 'CNY'],
      );
      final check = validateTallyGbnf(grammar, expectSentinels: true);
      expect(check.valid, isTrue, reason: '${check.errors}');
      expect(check.accountCount, 5);
      expect(grammar, contains(tallyUncertainAccount));
      expect(grammar, contains(tallyProposeNewAccount));
      // Exact 12-key order in root rule.
      expect(
        grammar.split('\n').first,
        contains(
          'date-kv "," ws time-kv "," ws flag-kv "," ws payee-kv "," ws '
          'narration-kv "," ws postings-kv "," ws tags-kv "," ws links-kv '
          '"," ws meta-kv "," ws confidence-kv "," ws suggested-account-kv '
          '"," ws note-kv',
        ),
      );
      // No {m,n} quantifiers that break older llama.cpp builds.
      expect(grammar, isNot(contains('{0,23}')));
    });

    test('throws on empty accounts without sentinels or blank currencies', () {
      expect(
        () => compileTallyGbnf(const [], includeSentinels: false),
        throwsArgumentError,
      );
      expect(
        () => compileTallyGbnf(
          const ['Assets:Cash'],
          activeCurrencies: const ['   '],
        ),
        throwsArgumentError,
      );
    });

    test('validateTallyGbnf catches undefined rules, missing sentinels, and syntax errors', () {
      const broken =
          'root ::= undefined-rule\naccount-enum ::= "\\"Assets:Cash\\""\n';
      final check = validateTallyGbnf(broken, expectSentinels: true);
      expect(check.valid, isFalse);
      expect(check.errors.any((e) => e.contains('undefined-rule')), isTrue);
      expect(
        check.errors.any((e) => e.contains(tallyUncertainAccount)),
        isTrue,
      );
      expect(
        check.errors.any((e) => e.contains(tallyProposeNewAccount)),
        isTrue,
      );
    });
  });
}
