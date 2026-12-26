import 'dart:convert';
import 'dart:io';

import 'package:decimal/decimal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zhang_app/data/api/idempotency.dart';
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

    test('rejects single-element object arrays (bare or with prose) and preserves <think> inside valid JSON strings', () {
      expect(extractTallyJsonObject('[{"payee": "Cafe"}]'), isNull);
      expect(
        extractTallyJsonObject('Here is the output: [{"payee": "Y"}]'),
        isNull,
      );
      expect(extractTallyJsonObject('Here is the output: {"payee": "Y"}'), {
        'payee': 'Y',
      });
      expect(
        extractTallyJsonObject(
          '{"payee": "x<think>y</think>z", "narration": "kept"}',
        ),
        {'payee': 'x<think>y</think>z', 'narration': 'kept'},
      );
      expect(
        extractTallyJsonObject(
          '<think>outer</think>\n{"payee": "x<think>inner</think>z"}',
        ),
        {'payee': 'x<think>inner</think>z'},
      );
    });

    test('scans balanced outer JSON boundaries for log prefixes, trailing tags, and truncated arrays', () {
      const validTxJson =
          '{"date":"2026-12-26","time":null,"flag":"*","payee":"Cafe","narration":"Coffee",'
          '"postings":[{"account":"Expenses:Food:DiningOut","amount":"15.00","currency":"USD"},'
          '{"account":"Liabilities:CreditCard:Visa","amount":"-15.00","currency":"USD"}],'
          '"tags":[],"links":[],"meta":{},"confidence":"high","suggested_account":null,"note":null}';

      // Arrays (even with log prefixes, trailing tags, or truncation) and
      // multiple top-level JSON values (e.g. `J J`, `J [J]`) must be rejected.
      const escapedTxJson =
          '{"date":"2026-12-26","time":null,"flag":"*","payee":"Cafe \\"A\\" [1] {2}\\\\","narration":"Coffee",'
          '"postings":[{"account":"Expenses:Food:DiningOut","amount":"15.00","currency":"USD"},'
          '{"account":"Liabilities:CreditCard:Visa","amount":"-15.00","currency":"USD"}],'
          '"tags":[],"links":[],"meta":{},"confidence":"high","suggested_account":null,"note":null}';

      for (final rejectedText in [
        '[Log] [$validTxJson]',
        '[$validTxJson] [done]',
        '[$validTxJson',
        '[Log] [$validTxJson',
        'Here is: [$validTxJson]',
        '$validTxJson $validTxJson',
        '$validTxJson\n$validTxJson',
        '$validTxJson [$validTxJson]',
        '[Log] $validTxJson $validTxJson [done]',
        '[Log] $validTxJson [$validTxJson]',
        '$validTxJson [$validTxJson',
        '$validTxJson [1,2',
        '$validTxJson [',
        '$validTxJson {"date":',
        '$escapedTxJson $escapedTxJson',
        '$escapedTxJson [$escapedTxJson]',
        '[Log] [$escapedTxJson]',
      ]) {
        expect(
          extractTallyJsonObject(rejectedText),
          isNull,
          reason: 'extractTallyJsonObject must reject: $rejectedText',
        );
        final report = parseAndValidateTallyOutput(
          rejectedText,
          openAccounts: _sampleAccounts,
          sourceText: 'Cafe 15.00 USD',
        );
        expect(report.valid, isFalse, reason: 'Must reject $rejectedText');
      }

      // Plain prose or non-JSON log prefixes/suffixes around a unique top-level
      // object (including escaped quotes, backslashes, and brackets in strings)
      // still pass.
      for (final rawText in [
        'Here is: $validTxJson',
        '[Log] $validTxJson',
        '[Log] $validTxJson [done]',
        '[Log] $escapedTxJson [done]',
      ]) {
        final parsed = extractTallyJsonObject(rawText);
        expect(parsed, isNotNull, reason: 'Should parse $rawText');
        final report = parseAndValidateTallyOutput(
          rawText,
          openAccounts: _sampleAccounts,
          sourceText: 'Cafe 15.00 USD',
        );
        expect(
          report.valid,
          isTrue,
          reason: '$rawText should pass: ${report.formatFeedback()}',
        );
      }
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

    test('Gate 1 rejects reserved idempotency-key metadata (including trimmed variants) while keeping normal meta', () {
      for (final reservedKey in [
        Idempotency.metaKey,
        ' ${Idempotency.metaKey} ',
      ]) {
        final raw = <String, Object?>{
          'date': '2026-12-26',
          'flag': '*',
          'payee': 'Cafe',
          'narration': 'Latte',
          'postings': [
            {
              'account': 'Expenses:Food:DiningOut',
              'amount': '20',
              'currency': 'CNY',
            },
            {
              'account': 'Assets:Bank:Checking',
              'amount': '-20',
              'currency': 'CNY',
            },
          ],
          'meta': {reservedKey: 'injected', 'channel': 'freeform'},
          'confidence': 'high',
        };
        final report = validateTallyTransaction(
          raw,
          openAccounts: _sampleAccounts,
          sourceText: 'Paid 20 at Cafe',
        );
        expect(report.valid, isFalse);
        expect(report.gateResults['schema'], isFalse);
        expect(report.issues.map((i) => i.code), contains('RESERVED_META_KEY'));
      }
    });

    test('Gate 3 rejects 0.01 imbalance on total_price (@@) in both directions while keeping unit_price (@) tolerance', () {
      final forwardBad = <String, Object?>{
        'date': '2026-07-10',
        'flag': '*',
        'payee': 'Host',
        'narration': 'Server',
        'postings': [
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': '100.00',
            'currency': 'USD',
            'total_price': {'amount': '725.00', 'currency': 'CNY'},
          },
          {
            'account': 'Liabilities:CreditCard:Visa',
            'amount': '-725.01',
            'currency': 'CNY',
          },
        ],
        'confidence': 'high',
      };
      final forwardReport = validateTallyTransaction(
        forwardBad,
        openAccounts: _sampleAccounts,
        sourceText: '100.00 USD 725.00 CNY 725.01 CNY',
      );
      expect(forwardReport.valid, isFalse);
      expect(forwardReport.gateResults['balance'], isFalse);
      expect(
        forwardReport.issues.map((i) => i.code),
        contains('UNBALANCED_CURRENCY'),
      );

      final reverseBad = <String, Object?>{
        'date': '2026-07-10',
        'flag': '*',
        'payee': 'Refund',
        'narration': 'Server refund',
        'postings': [
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': '-100.00',
            'currency': 'USD',
            'total_price': {'amount': '725.00', 'currency': 'CNY'},
          },
          {
            'account': 'Liabilities:CreditCard:Visa',
            'amount': '725.01',
            'currency': 'CNY',
          },
        ],
        'confidence': 'high',
      };
      final reverseReport = validateTallyTransaction(
        reverseBad,
        openAccounts: _sampleAccounts,
        sourceText: '100.00 USD 725.00 CNY 725.01 CNY',
      );
      expect(reverseReport.valid, isFalse);
      expect(reverseReport.gateResults['balance'], isFalse);

      final exactReverse = <String, Object?>{
        'date': '2026-07-10',
        'flag': '*',
        'payee': 'Refund',
        'narration': 'Server refund',
        'postings': [
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': '-100.00',
            'currency': 'USD',
            'total_price': {'amount': '725.00', 'currency': 'CNY'},
          },
          {
            'account': 'Liabilities:CreditCard:Visa',
            'amount': '725.00',
            'currency': 'CNY',
          },
        ],
        'confidence': 'high',
      };
      expect(
        validateTallyTransaction(
          exactReverse,
          openAccounts: _sampleAccounts,
          sourceText: '100.00 USD 725.00 CNY',
        ).valid,
        isTrue,
      );

      final unitWithinTol = <String, Object?>{
        'date': '2026-07-11',
        'flag': '*',
        'payee': 'FX',
        'narration': 'Rounding',
        'postings': [
          {
            'account': 'Assets:Bank:Checking',
            'amount': '3',
            'currency': 'USD',
            'unit_price': {'amount': '3.333', 'currency': 'CNY'},
          },
          {'account': 'Assets:Cash:JPY', 'amount': '-10.00', 'currency': 'CNY'},
        ],
        'confidence': 'high',
      };
      expect(
        validateTallyTransaction(
          unitWithinTol,
          openAccounts: _sampleAccounts,
          sourceText: '3 USD at 3.333 for 10.00 CNY',
        ).valid,
        isTrue,
      );

      final unitExceedsTol = <String, Object?>{
        'date': '2026-07-11',
        'flag': '*',
        'payee': 'FX',
        'narration': 'Too far off',
        'postings': [
          {
            'account': 'Assets:Bank:Checking',
            'amount': '3',
            'currency': 'USD',
            'unit_price': {'amount': '3.333', 'currency': 'CNY'},
          },
          {'account': 'Assets:Cash:JPY', 'amount': '-10.02', 'currency': 'CNY'},
        ],
        'confidence': 'high',
      };
      final unitBadReport = validateTallyTransaction(
        unitExceedsTol,
        openAccounts: _sampleAccounts,
        sourceText: '3 USD at 3.333 for 10.02 CNY',
      );
      expect(unitBadReport.valid, isFalse);
      expect(unitBadReport.gateResults['balance'], isFalse);
    });

    test('Gates 1, 2, and 3 block zero-amount postings with prices and handle 0/-0.00/all-zero', () {
      final exploitRaw = <String, Object?>{
        'date': '2026-12-26',
        'flag': '*',
        'payee': 'Shop',
        'narration': '',
        'postings': [
          {
            'account': 'Assets:Bank:Checking',
            'amount': '-100',
            'currency': 'CNY',
          },
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': '0',
            'currency': 'USD',
            'total_price': {'amount': '37', 'currency': 'CNY'},
          },
          {
            'account': 'Expenses:Travel:Transit',
            'amount': '-0.00',
            'currency': 'USD',
            'total_price': {'amount': '63', 'currency': 'CNY'},
          },
        ],
        'confidence': 'high',
      };
      final fullReport = validateTallyTransaction(
        exploitRaw,
        openAccounts: _sampleAccounts,
        sourceText: 'paid 100',
      );
      expect(fullReport.valid, isFalse);
      expect(fullReport.gateResults['schema'], isFalse);
      expect(
        fullReport.issues.map((i) => i.code),
        contains('ZERO_AMOUNT_WITH_PRICE'),
      );

      final exploitIr = TallyTransactionIr.fromJson(exploitRaw);
      final g2 = validateTallyGate2NumericAnchor(exploitIr, 'paid 100');
      expect(g2.map((i) => i.code), contains('UNANCHORED_TOTAL_PRICE'));
      final g3 = validateTallyGate3Balance(exploitIr);
      expect(g3.map((i) => i.code), contains('ZERO_AMOUNT_WITH_PRICE'));
      expect(g3.map((i) => i.code), contains('UNBALANCED_CURRENCY'));

      final zeroUnitPrice = <String, Object?>{
        'date': '2026-12-26',
        'flag': '*',
        'payee': 'Shop',
        'narration': '',
        'postings': [
          {
            'account': 'Assets:Bank:Checking',
            'amount': '-100',
            'currency': 'CNY',
          },
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': '100',
            'currency': 'CNY',
          },
          {
            'account': 'Expenses:Travel:Transit',
            'amount': '-0.00',
            'currency': 'USD',
            'unit_price': {'amount': '7.25', 'currency': 'CNY'},
          },
        ],
        'confidence': 'high',
      };
      final zeroUnitReport = validateTallyTransaction(
        zeroUnitPrice,
        openAccounts: _sampleAccounts,
        sourceText: 'paid 100 at 7.25',
      );
      expect(zeroUnitReport.valid, isFalse);
      expect(
        zeroUnitReport.issues.map((i) => i.code),
        contains('ZERO_AMOUNT_WITH_PRICE'),
      );

      final mixedPlainZero = <String, Object?>{
        'date': '2026-12-26',
        'flag': '*',
        'payee': 'Shop',
        'narration': '',
        'postings': [
          {
            'account': 'Assets:Bank:Checking',
            'amount': '-100',
            'currency': 'CNY',
          },
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': '100',
            'currency': 'CNY',
          },
          {
            'account': 'Expenses:Travel:Transit',
            'amount': '0',
            'currency': 'CNY',
          },
        ],
        'confidence': 'high',
      };
      expect(
        validateTallyTransaction(
          mixedPlainZero,
          openAccounts: _sampleAccounts,
          sourceText: 'paid 100',
        ).valid,
        isTrue,
      );

      final allZero = <String, Object?>{
        'date': '2026-12-26',
        'flag': '*',
        'payee': 'Shop',
        'narration': '',
        'postings': [
          {'account': 'Assets:Bank:Checking', 'amount': '0', 'currency': 'CNY'},
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': '-0.00',
            'currency': 'CNY',
          },
        ],
        'confidence': 'high',
      };
      final allZeroReport = validateTallyTransaction(
        allZero,
        openAccounts: _sampleAccounts,
        sourceText: 'paid 100',
      );
      expect(allZeroReport.valid, isFalse);
      expect(allZeroReport.gateResults['balance'], isFalse);
      expect(
        allZeroReport.issues.map((i) => i.code),
        contains('ZERO_TRANSACTION'),
      );
    });

    test('Gate 2 strips labeled receipt/SMS identifiers (fixtures 04, 06, 20) while keeping real totals', () {
      final bundle = jsonDecode(
        File('test/fixtures/tally/golden_snapshots_v1.json').readAsStringSync(),
      ) as Map<String, Object?>;
      final casesById = <String, Map<String, Object?>>{
        for (final c in (bundle['cases'] as List).cast<Map<String, Object?>>())
          c['id'] as String: c,
      };

      Map<String, Object?> makeTwoLeg(String amount, String currency) => {
        'date': '2026-12-26',
        'flag': '*',
        'payee': 'Merchant',
        'narration': '',
        'postings': [
          {
            'account': 'Expenses:Food:DiningOut',
            'amount': amount,
            'currency': currency,
          },
          {
            'account': 'Liabilities:CreditCard:Visa',
            'amount': '-$amount',
            'currency': currency,
          },
        ],
        'confidence': 'high',
      };

      final cases = <(String id, String badId, String goodTotal, String cur)>[
        ('04_zh_receipt_ocr_dirty', '420000192837', '62.80', 'CNY'),
        ('06_en_receipt_ocr_restaurant', '4242', '14.75', 'USD'),
        ('20_email_sms_bank_notification', '8821', '128.00', 'CNY'),
      ];

      for (final (id, badId, goodTotal, cur) in cases) {
        final rawText =
            ((casesById[id]!['input'] as Map)['raw_text']) as String;

        final badReport = validateTallyTransaction(
          makeTwoLeg(badId, cur),
          openAccounts: _sampleAccounts,
          sourceText: rawText,
        );
        expect(
          badReport.valid,
          isFalse,
          reason: '$id should reject identifier $badId as amount',
        );
        expect(badReport.gateResults['numeric_anchor'], isFalse);
        expect(
          badReport.issues.map((i) => i.code),
          contains('UNANCHORED_AMOUNT'),
        );

        final goodReport = validateTallyTransaction(
          makeTwoLeg(goodTotal, cur),
          openAccounts: _sampleAccounts,
          sourceText: rawText,
        );
        expect(
          goodReport.valid,
          isTrue,
          reason:
              '$id should accept real total $goodTotal: ${goodReport.formatFeedback()}',
        );
      }

      const sameValueElsewhere = 'VISA **** 4242\nTOTAL USD 4242.00';
      expect(
        validateTallyTransaction(
          makeTwoLeg('4242.00', 'USD'),
          openAccounts: _sampleAccounts,
          sourceText: sameValueElsewhere,
        ).valid,
        isTrue,
      );

      // Single-pass span masking prevents label re-attachment onto trailing
      // real amounts and strips date-prefixed IDs & card last-4 variants.
      final fixture04DateId =
          ((casesById['04_zh_receipt_ocr_dirty']!['input'] as Map)['raw_text']
                  as String)
              .replaceFirst(
                '微信支付流水号 420000192837',
                '微信支付流水号 2026-12-25-420000192837',
              );
      final fixture20Wei =
          ((casesById['20_email_sms_bank_notification']!['input']
                      as Map)['raw_text']
                  as String)
              .replaceFirst('尾号8821', '尾号为8821');

      final regressions =
          <
            (
              String name,
              String text,
              String currency,
              String goodAmount,
              List<String> badAmounts,
            )
          >[
            (
              'labeled masked card before comma amount',
              '银行卡号 **** 8821 123,456.78元',
              'CNY',
              '123456.78',
              ['8821', '456.78'],
            ),
            (
              'labeled masked card before decimal amount',
              '银行卡号 **** 8821 128.00元',
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'compact last-4 mask before comma integer amount',
              '尾号****8821 123,456元',
              'CNY',
              '123456',
              ['8821', '456'],
            ),
            (
              'fixture 04 date-prefixed WeChat serial number',
              fixture04DateId,
              'CNY',
              '62.80',
              ['420000192837'],
            ),
            (
              'English date-prefixed Transaction ID on separate line',
              'TOTAL 14.75\nTransaction ID: 2026-12-26-937812',
              'USD',
              '14.75',
              ['937812'],
            ),
            (
              'fixture 20 尾号为8821 variant',
              fixture20Wei,
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'parenthesized fullwidth card last-4 variant',
              '信用卡尾号（8821）消费128元',
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'multiline masked card before comma amount on next line',
              '银行卡号 **** 8821\n123,456.78元',
              'CNY',
              '123456.78',
              ['8821', '456.78'],
            ),
            (
              'fullwidth comma between card last-4 and date+amount',
              '【招商银行】信用卡尾号8821，12月26日10:15消费人民币128.00元（星巴克）',
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'fullwidth comma between bank card last-4 and amount',
              '银行卡尾号8821，128.00元',
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'fullwidth digits and fullwidth comma between last-4 and amount',
              '信用卡尾号８８２１，１２８．００元',
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'fullwidth comma between masked card number and amount',
              '卡号 **** 8821，128.00元',
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'ASCII comma between card last-4 and date+amount',
              '信用卡尾号8821,12月26日10:15消费人民币128.00元',
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'ASCII comma between card last-4 and decimal amount',
              '银行卡尾号8821,128.00元',
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'ASCII comma between masked card number and decimal amount',
              '卡号 **** 8821,128.00元',
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'fixture 04 newline between WeChat serial label and number',
              ((casesById['04_zh_receipt_ocr_dirty']!['input']
                          as Map)['raw_text']
                      as String)
                  .replaceFirst(
                    '微信支付流水号 420000192837',
                    '微信支付流水号\n420000192837',
                  ),
              'CNY',
              '62.80',
              ['420000192837'],
            ),
            (
              'fixture 06 newline between VISA mask and last-4 digits',
              ((casesById['06_en_receipt_ocr_restaurant']!['input']
                          as Map)['raw_text']
                      as String)
                  .replaceFirst('VISA **** 4242', 'VISA ****\n4242'),
              'USD',
              '14.75',
              ['4242'],
            ),
            (
              'newline between Transaction ID label and date-prefixed ID',
              'TOTAL 14.75\nTransaction ID:\n2026-12-25-420000192837',
              'USD',
              '14.75',
              ['420000192837'],
            ),
            // Mixed-width thousands grouping with fullwidth comma: full amount
            // must pass and split fragments must be rejected.
            (
              'mixed-width fullwidth comma with yen symbol and decimal',
              '实付 ￥1，280.50元',
              'CNY',
              '1280.50',
              ['1', '280.50'],
            ),
            (
              'mixed-width fullwidth leading digit + halfwidth trailing group',
              '合計 １，382円',
              'JPY',
              '1382',
              ['1', '382'],
            ),
            (
              'mixed-width halfwidth leading digit + fullwidth trailing group',
              '合計 1，３８２円',
              'JPY',
              '1382',
              ['1', '382'],
            ),
            (
              'labeled masked card before mixed-width fullwidth comma amount',
              '银行卡号 **** 8821 123，456.78元',
              'CNY',
              '123456.78',
              ['8821', '123', '456.78'],
            ),
            // Parenthesized and colon-separated card tails (English & CJK).
            (
              'VISA Card with parenthesized last-4',
              'TOTAL 14.75 USD\nVISA Card (4242)',
              'USD',
              '14.75',
              ['4242'],
            ),
            (
              'Card with colon-separated last-4',
              'TOTAL 14.75 USD\nCard: 4242',
              'USD',
              '14.75',
              ['4242'],
            ),
            (
              'Card with fullwidth colon last-4',
              'TOTAL 14.75 USD\nCard：4242',
              'USD',
              '14.75',
              ['4242'],
            ),
            (
              'Chinese credit card with halfwidth parens last-4',
              '信用卡(8821) 消费128.00元',
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'Chinese credit card with fullwidth parens last-4',
              '信用卡（8821）消费128.00元',
              'CNY',
              '128.00',
              ['8821'],
            ),
            (
              'Chinese bank card with colon last-4',
              '银行卡: 8821，消费128.00元',
              'CNY',
              '128.00',
              ['8821'],
            ),
            // Real amount preceding an explicit mask must never be swallowed.
            (
              'real amount with yen symbol before card mask',
              '实付 ¥1280 **** 4242',
              'CNY',
              '1280',
              ['4242'],
            ),
            (
              'real amount after payment label before card mask',
              '实付 1280 **** 4242',
              'CNY',
              '1280',
              ['4242'],
            ),
            (
              'explicit card-number label with 6-digit BIN before mask',
              '卡号 622202 **** 8821 实付 ¥1280',
              'CNY',
              '1280',
              ['622202', '8821'],
            ),
            // Card-brand / hyphen-connected BIN prefixes before masked card.
            (
              'VISA hyphen-connected 4-digit BIN before mask',
              'TOTAL 14.75 USD\nVISA 4111-****-4242',
              'USD',
              '14.75',
              ['4111', '4242'],
            ),
            (
              'VISA space-separated 6-digit BIN before mask',
              'TOTAL 14.75 USD\nVISA 411111 **** 4242',
              'USD',
              '14.75',
              ['411111', '4242'],
            ),
            (
              'bare hyphen-connected 4-digit BIN before mask',
              'TOTAL 14.75 USD\n4111-****-4242',
              'USD',
              '14.75',
              ['4111', '4242'],
            ),
            // Prefixed currency of the next amount must not shield identifiers.
            (
              'WeChat serial followed by prefixed CNY amount',
              '微信支付流水号 420000192837 CNY 62.80',
              'CNY',
              '62.80',
              ['420000192837'],
            ),
            (
              'credit card last-4 followed by prefixed USD amount',
              '信用卡尾号8821 USD 14.75',
              'USD',
              '14.75',
              ['8821'],
            ),
            (
              'masked VISA card followed by prefixed USD amount',
              'TOTAL 14.75 USD\nVISA **** 4242 USD 14.75',
              'USD',
              '14.75',
              ['4242'],
            ),
            // Explicit last-4, masked card, and serial identifiers followed by
            // ISO currency + date/time must NOT inherit the `Card:` date/time
            // exception.
            (
              'credit card last-4 followed by USD and time with real total',
              'TOTAL 14.75 USD\n信用卡尾号8821 USD 10:15',
              'USD',
              '14.75',
              ['8821'],
            ),
            (
              'masked VISA card followed by USD and time with real total',
              'TOTAL 14.75 USD\nVISA **** 4242 USD 10:15',
              'USD',
              '14.75',
              ['4242'],
            ),
            (
              'WeChat serial followed by CNY and date with real total',
              'TOTAL 62.80 CNY\n微信支付流水号 420000192837 CNY 2026-12-25',
              'CNY',
              '62.80',
              ['420000192837'],
            ),
            // European decimal amounts with sentence-ending period or ellipsis.
            (
              'European decimal followed by sentence period',
              'Paid EUR 12,50.',
              'EUR',
              '12.50',
              ['12'],
            ),
            (
              'European decimal followed by ellipsis',
              'Paid EUR 12,50...',
              'EUR',
              '12.50',
              ['12'],
            ),
            (
              'European thousands+decimal followed by sentence period',
              '实付 €1.234,56.',
              'EUR',
              '1234.56',
              ['1.234', '1', '234'],
            ),
            (
              'European decimal without trailing punctuation',
              'Paid €12,50',
              'EUR',
              '12.50',
              ['12'],
            ),
          ];

      for (final (name, text, cur, goodAmt, badAmts) in regressions) {
        final goodReport = validateTallyTransaction(
          makeTwoLeg(goodAmt, cur),
          openAccounts: _sampleAccounts,
          sourceText: text,
        );
        expect(
          goodReport.valid,
          isTrue,
          reason:
              '$name should accept $goodAmt: ${goodReport.formatFeedback()}',
        );
        for (final badAmt in badAmts) {
          final badReport = validateTallyTransaction(
            makeTwoLeg(badAmt, cur),
            openAccounts: _sampleAccounts,
            sourceText: text,
          );
          expect(badReport.valid, isFalse, reason: '$name must reject $badAmt');
          expect(badReport.gateResults['numeric_anchor'], isFalse);
        }
      }

      // Reverse protection: real decimal/currency/grouped amounts on the line
      // after a bare label or mask, or payment-method amount lines, must never
      // be masked out.
      final reverseProtections =
          <(String name, String text, String currency, String goodAmount)>[
            (
              'serial label followed by decimal amount on next line',
              '微信支付流水号\n62.80',
              'CNY',
              '62.80',
            ),
            (
              'order label followed by yen amount on next line',
              '交易单号：\n¥62.80',
              'CNY',
              '62.80',
            ),
            (
              'mask followed by decimal+currency on next line',
              'VISA ****\n14.75 USD',
              'USD',
              '14.75',
            ),
            (
              'mask followed by dollar amount on next line',
              'VISA ****\n\$14.75',
              'USD',
              '14.75',
            ),
            (
              'mask followed by grouped integer on next line',
              'VISA ****\n1,280',
              'JPY',
              '1280',
            ),
            (
              'bare payment method Card + integer amount with currency',
              'Card 1280 JPY',
              'JPY',
              '1280',
            ),
            (
              'bare payment method Card + dollar amount',
              'Card \$14.75',
              'USD',
              '14.75',
            ),
            (
              'bare payment method Card + decimal amount with currency',
              'Card 14.75 USD',
              'USD',
              '14.75',
            ),
            (
              'Chinese payment method credit card + decimal yuan amount',
              '信用卡 128.00元',
              'CNY',
              '128.00',
            ),
            (
              'Card with colon + integer amount with currency unit',
              'Card: 1280 JPY',
              'JPY',
              '1280',
            ),
            (
              'Card with colon + integer amount with currency unit before time',
              'Card: 1280 JPY 10:15',
              'JPY',
              '1280',
            ),
            (
              'Card with colon + integer amount with currency unit before date',
              'Card: 1280 JPY 2026-12-25',
              'JPY',
              '1280',
            ),
            (
              'Card with colon + dollar amount',
              'Card: \$14.75',
              'USD',
              '14.75',
            ),
          ];

      for (final (name, text, cur, goodAmt) in reverseProtections) {
        final report = validateTallyTransaction(
          makeTwoLeg(goodAmt, cur),
          openAccounts: _sampleAccounts,
          sourceText: text,
        );
        expect(
          report.valid,
          isTrue,
          reason: '$name must preserve $goodAmt: ${report.formatFeedback()}',
        );
      }

      // Explicit identifier labels followed by ISO currency + date/time must
      // remain masked even when no other amount is present.
      final standaloneIdentifierDates =
          <(String name, String text, String currency, String badAmount)>[
            (
              'standalone last-4 followed by USD and time',
              '信用卡尾号8821 USD 10:15',
              'USD',
              '8821',
            ),
            (
              'standalone masked VISA followed by USD and time',
              'VISA **** 4242 USD 10:15',
              'USD',
              '4242',
            ),
            (
              'standalone WeChat serial followed by CNY and date',
              '微信支付流水号 420000192837 CNY 2026-12-25',
              'CNY',
              '420000192837',
            ),
          ];

      for (final (name, text, cur, badAmt) in standaloneIdentifierDates) {
        final report = validateTallyTransaction(
          makeTwoLeg(badAmt, cur),
          openAccounts: _sampleAccounts,
          sourceText: text,
        );
        expect(report.valid, isFalse, reason: '$name must reject $badAmt');
        expect(report.gateResults['numeric_anchor'], isFalse);
      }
    });
  });
}
