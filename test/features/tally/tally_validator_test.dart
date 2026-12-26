import 'package:decimal/decimal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zhang_app/features/tally/tally.dart';

const _sampleAccounts = <String>[
  'Assets:Bank:Checking',
  'Assets:Cash:JPY',
  'Assets:Receivables:Friends',
  'Liabilities:CreditCard:Visa',
  'Expenses:Food:DiningOut',
  'Expenses:食費:外食',
  'Expenses:生活:餐饮',
  'Expenses:Travel:Transit',
  'Income:Salary',
];

void main() {
  group('extractTallyJsonObject', () {
    test('strips thinking blocks, markdown fences, and surrounding prose', () {
      const wrapped = '''
<think>
some reasoning
</think>
```json
{"date": "2026-12-26", "flag": "*", "payee": "Cafe"}
```
''';
      final parsed = extractTallyJsonObject(wrapped);
      expect(parsed, isNotNull);
      expect(parsed!['payee'], 'Cafe');

      expect(extractTallyJsonObject('prefix {"a": 1} suffix'), {'a': 1});
      expect(extractTallyJsonObject('not json at all'), isNull);
      expect(extractTallyJsonObject('[1, 2, 3]'), isNull);
    });
  });

  group('Gates 1-4 deterministic validator', () {
    test('valid single-currency transaction passes all four gates', () {
      final raw = <String, Object?>{
        'date': '2026-05-14',
        'time': '12:30:00',
        'flag': '*',
        'payee': '一蘭ラーメン 渋谷店',
        'narration': 'Lunch ramen',
        'postings': [
          {'account': 'Expenses:食費:外食', 'amount': '1280', 'currency': 'JPY'},
          {'account': 'Assets:Cash:JPY', 'amount': '-1280', 'currency': 'JPY'},
        ],
        'tags': ['ramen', 'tokyo'],
        'links': ['rcpt-20260514'],
        'meta': {'channel': 'receipt_ocr'},
        'confidence': 'high',
        'suggested_account': null,
        'note': null,
      };
      final report = validateTallyTransaction(
        raw,
        openAccounts: _sampleAccounts,
        sourceText: '2026/05/14 12:30 一蘭ラーメン 合計 ¥1,280 (税込)',
      );
      expect(report.valid, isTrue, reason: report.formatFeedback());
      expect(report.gateResults.values.every((v) => v), isTrue);
      expect(report.sanitizedTags, ['ramen', 'tokyo']);
      expect(report.hasSentinel, isFalse);
    });

    test('Gate 1 rejects invalid calendar dates, numeric JSON amounts, and unknown keys', () {
      final raw = <String, Object?>{
        'date': '2026-02-30',
        'flag': '*',
        'payee': 'Shop',
        'narration': '',
        'postings': [
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': 50,
            'currency': 'USD',
          },
          {
            'account': 'Assets:Bank:Checking',
            'amount': '-50',
            'currency': 'USD',
          },
        ],
        'confidence': 'high',
        'extra_field': 'boom',
      };
      final report = validateTallyTransaction(
        raw,
        openAccounts: _sampleAccounts,
      );
      expect(report.valid, isFalse);
      expect(report.gateResults['schema'], isFalse);
      final codes = {for (final i in report.issues) i.code};
      expect(codes, contains('INVALID_CALENDAR_DATE'));
      expect(codes, contains('INVALID_AMOUNT'));
      expect(codes, contains('UNKNOWN_FIELDS'));
    });

    test('Gate 2 catches hallucinated amounts and date-digit confusion', () {
      final raw = <String, Object?>{
        'date': '2026-05-14',
        'flag': '*',
        'payee': 'Cafe',
        'narration': 'Coffee',
        'postings': [
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': '2026',
            'currency': 'JPY',
          },
          {'account': 'Assets:Cash:JPY', 'amount': '-2026', 'currency': 'JPY'},
        ],
        'confidence': 'high',
      };
      final report = validateTallyTransaction(
        raw,
        openAccounts: _sampleAccounts,
        sourceText: '2026-05-14 Paid ¥580 at Cafe',
      );
      expect(report.valid, isFalse);
      expect(report.gateResults['numeric_anchor'], isFalse);
      expect(report.issues.map((i) => i.code), contains('UNANCHORED_AMOUNT'));
    });

    test('Gate 2 supports AA splits (including 3-way rounding), fullwidth digits, Euro commas, and tax', () {
      final aaRaw = <String, Object?>{
        'date': '2026-06-01',
        'flag': '*',
        'payee': '海底捞',
        'narration': '3人AA聚餐',
        'postings': [
          {'account': 'Expenses:生活:餐饮', 'amount': '33.34', 'currency': 'CNY'},
          {
            'account': 'Assets:Receivables:Friends',
            'amount': '66.66',
            'currency': 'CNY',
          },
          {
            'account': 'Liabilities:CreditCard:Visa',
            'amount': '-100.00',
            'currency': 'CNY',
          },
        ],
        'confidence': 'high',
      };
      final report = validateTallyTransaction(
        aaRaw,
        openAccounts: _sampleAccounts,
        sourceText: '海底捞 100 元，3人AA',
      );
      expect(report.valid, isTrue, reason: report.formatFeedback());

      final extracted = extractTallySourceNumbers(
        '2026-05-14 合計 １，３８２円 (税10%) / EUR 12,50',
      );
      expect(extracted.numbers, contains(Decimal.parse('1382')));
      expect(extracted.numbers, contains(Decimal.parse('12.50')));
      expect(extracted.numbers, isNot(contains(Decimal.parse('2026'))));
      expect(extracted.percents, contains(Decimal.parse('10')));
    });

    test('Gate 3 uses exact Decimal balance and rejects 0.01 imbalance or all-zero entries', () {
      final unbalanced = <String, Object?>{
        'date': '2026-05-14',
        'flag': '*',
        'payee': 'Cafe',
        'narration': 'Coffee',
        'postings': [
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': '47.86',
            'currency': 'USD',
          },
          {
            'account': 'Liabilities:CreditCard:Visa',
            'amount': '-47.85',
            'currency': 'USD',
          },
        ],
        'confidence': 'high',
      };
      final report = validateTallyTransaction(
        unbalanced,
        openAccounts: _sampleAccounts,
        sourceText: 'Charged 47.86 and 47.85',
      );
      expect(report.valid, isFalse);
      expect(report.gateResults['balance'], isFalse);
      expect(report.issues.map((i) => i.code), contains('UNBALANCED_CURRENCY'));

      // Exact Decimal precision (0.1 + 0.2 == 0.3 with zero floating-point drift).
      final decimalPrecision = <String, Object?>{
        'date': '2026-05-14',
        'flag': '*',
        'payee': 'Shop',
        'narration': 'Items',
        'postings': [
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': '0.10',
            'currency': 'USD',
          },
          {
            'account': 'Expenses:Travel:Transit',
            'amount': '0.20',
            'currency': 'USD',
          },
          {
            'account': 'Assets:Bank:Checking',
            'amount': '-0.30',
            'currency': 'USD',
          },
        ],
        'confidence': 'high',
      };
      final precisionReport = validateTallyTransaction(
        decimalPrecision,
        openAccounts: _sampleAccounts,
        sourceText: 'Items 0.10 and 0.20',
      );
      expect(
        precisionReport.valid,
        isTrue,
        reason: precisionReport.formatFeedback(),
      );
    });

    test(
      'Gate 3 validates cross-currency unit_price (@) and total_price (@@)',
      () {
        final totalPriceRaw = <String, Object?>{
          'date': '2026-07-10',
          'flag': '*',
          'payee': 'Cloud Hosting',
          'narration': 'Monthly server',
          'postings': [
            {
              'account': 'Expenses:Food:DiningOut',
              'amount': '100.00',
              'currency': 'USD',
              'total_price': {'amount': '15450', 'currency': 'JPY'},
            },
            {
              'account': 'Liabilities:CreditCard:Visa',
              'amount': '-15450',
              'currency': 'JPY',
            },
          ],
          'confidence': 'high',
        };
        final totalReport = validateTallyTransaction(
          totalPriceRaw,
          openAccounts: _sampleAccounts,
          sourceText: 'Billed 100.00 USD (15,450 JPY) to Visa',
        );
        expect(totalReport.valid, isTrue, reason: totalReport.formatFeedback());

        final unitPriceRaw = <String, Object?>{
          'date': '2026-07-11',
          'flag': '*',
          'payee': 'FX Desk',
          'narration': 'USD purchase',
          'postings': [
            {
              'account': 'Assets:Bank:Checking',
              'amount': '100',
              'currency': 'USD',
              'unit_price': {'amount': '7.25', 'currency': 'CNY'},
            },
            {
              'account': 'Assets:Cash:JPY',
              'amount': '-725.00',
              'currency': 'CNY',
            },
          ],
          'confidence': 'high',
        };
        final unitReport = validateTallyTransaction(
          unitPriceRaw,
          openAccounts: _sampleAccounts,
          sourceText: 'Exchanged 100 USD at rate 7.25 for 725.00 CNY',
        );
        expect(unitReport.valid, isTrue, reason: unitReport.formatFeedback());
      },
    );

    test('Gate 4 intercepts hallucinated/closed accounts and enforces sentinel consistency', () {
      final hallucinated = <String, Object?>{
        'date': '2026-05-14',
        'flag': '*',
        'payee': 'Vet Clinic',
        'narration': 'Checkup',
        'postings': [
          {
            'account': 'Expenses:Pets:Medical',
            'amount': '350',
            'currency': 'CNY',
          },
          {
            'account': 'Assets:Bank:Checking',
            'amount': '-350',
            'currency': 'CNY',
          },
        ],
        'confidence': 'high',
      };
      final halReport = validateTallyTransaction(
        hallucinated,
        openAccounts: _sampleAccounts,
        sourceText: 'Paid 350 CNY at Vet Clinic',
      );
      expect(halReport.valid, isFalse);
      expect(halReport.gateResults['accounts'], isFalse);
      expect(
        halReport.issues.map((i) => i.code),
        contains('ACCOUNT_DOES_NOT_EXIST'),
      );

      final validSentinel = <String, Object?>{
        'date': '2026-05-14',
        'flag': '!',
        'payee': 'Happy Paws Vet',
        'narration': 'Pet vaccine',
        'postings': [
          {
            'account': tallyProposeNewAccount,
            'amount': '350',
            'currency': 'CNY',
          },
          {
            'account': 'Assets:Bank:Checking',
            'amount': '-350',
            'currency': 'CNY',
          },
        ],
        'confidence': 'low',
        'suggested_account': 'Expenses:Pets:Medical',
      };
      final allowedReport = validateTallyTransaction(
        validSentinel,
        openAccounts: _sampleAccounts,
        sourceText: 'Paid 350 CNY at Happy Paws Vet',
        allowSentinels: true,
      );
      expect(
        allowedReport.valid,
        isTrue,
        reason: allowedReport.formatFeedback(),
      );
      expect(allowedReport.hasSentinel, isTrue);
      expect(allowedReport.sentinelsUsed, [tallyProposeNewAccount]);

      final strictReport = validateTallyTransaction(
        validSentinel,
        openAccounts: _sampleAccounts,
        sourceText: 'Paid 350 CNY at Happy Paws Vet',
        allowSentinels: false,
      );
      expect(strictReport.valid, isFalse);
      expect(
        strictReport.issues.map((i) => i.code),
        contains('UNRESOLVED_SENTINEL'),
      );

      // Sentinel with flag='*' and confidence='high' rejected in Gate 1.
      final badSentinel = Map<String, Object?>.from(validSentinel)
        ..['flag'] = '*'
        ..['confidence'] = 'high';
      final badReport = validateTallyTransaction(
        badSentinel,
        openAccounts: _sampleAccounts,
      );
      expect(badReport.valid, isFalse);
      final badCodes = {for (final i in badReport.issues) i.code};
      expect(badCodes, contains('SENTINEL_REQUIRES_EXCLAMATION_FLAG'));
      expect(badCodes, contains('SENTINEL_CANNOT_BE_HIGH_CONFIDENCE'));
    });

    test('parseAndValidateTallyOutput rejects invalid JSON cleanly', () {
      final report = parseAndValidateTallyOutput(
        'not valid json',
        openAccounts: _sampleAccounts,
      );
      expect(report.valid, isFalse);
      expect(report.issues.single.code, 'INVALID_JSON');
    });

    test('sanitizeTallyTags cleans tags using normalizeTag', () {
      expect(
        sanitizeTallyTags([
          '#trip:2026',
          'work lunch',
          'trip-2026',
          '  ',
          'a"b',
        ]),
        ['trip-2026', 'work-lunch', 'a-b'],
      );
    });
  });
}
