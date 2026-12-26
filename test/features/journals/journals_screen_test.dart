import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/builtin_fake.dart';
import 'fake_server.dart';
import 'journal_test_utils.dart';
import 'screen_test_utils.dart';

/// `/journals` requests of the Journal tab (Home asks for size=10).
List<RequestOptions> journalTabRequests(FakeZhangServer server) =>
    server.requestsTo('/journals').where((r) => r.uri.queryParameters['size'] == '50').toList();

Future<void> openJournalTab(WidgetTester tester) async {
  await tester.tap(find.text('Journal'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('journal: month headers, day groups, infinite scroll loads page 2', (tester) async {
    final server = FakeZhangServer(journals: generateExpenses(80));
    await pumpApp(tester, server);
    await openJournalTab(tester);

    expect(find.byKey(const ValueKey('journal.item.id-0')), findsOneWidget);
    expect(find.text('September 2023'), findsOneWidget);
    // Month header totals come from the summary endpoint.
    expect(find.text('Exp ¥798.68'), findsWidgets);
    expect(find.text('Inc ¥436.00'), findsWidgets);
    expect(find.textContaining('Not in total'), findsNothing);
    // Day header with the day's net (two expenses of 1 and 2 on 2023-09-30).
    expect(
      find.descendant(of: find.byKey(const ValueKey('journal.day.2023-09-30')), matching: find.text('−¥3.00')),
      findsOneWidget,
    );
    expect(journalTabRequests(server), hasLength(1));

    // Scroll to the end: the footer loads page 2.
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('journal.item.id-79')),
      600,
      scrollable: find.descendant(of: find.byKey(const PageStorageKey('journal.list')), matching: find.byType(Scrollable)),
      maxScrolls: 100,
    );
    await tester.pumpAndSettle();
    final journalRequests = journalTabRequests(server);
    expect(journalRequests, hasLength(2));
    expect(journalRequests.last.uri.queryParameters['page'], '2');
    expect(find.text('August 2023'), findsWidgets);
  });

  testWidgets('journal: type chips filter client-side, tapping a row opens the detail', (tester) async {
    final server = FakeZhangServer(
      journals: [
        expenseJson('e1', '2023-09-30T12:00:00', payee: 'Cafe'),
        txnJson(
          id: 'i1',
          datetime: '2023-09-29T09:00:00',
          payee: 'Boss',
          narration: 'Salary',
          tags: ['work'],
          links: ['payslip-9'],
          metas: [
            {'key': 'source', 'value': 'zhang-app'},
          ],
          postings: [('Income:Salary', '-1000', 'CNY'), ('Assets:Bank', '1000', 'CNY')],
          implicit: {1},
        ),
        balanceCheckJson(id: 'b1', datetime: '2023-09-28T23:00:00', checked: '100.00'),
      ],
    );
    await pumpApp(tester, server);
    await openJournalTab(tester);
    expect(find.text('Cafe'), findsOneWidget);
    expect(find.text('Boss'), findsOneWidget);
    expect(find.text('Balance check'), findsOneWidget);

    await tester.tap(find.byKey(const Key('journal.type.income')));
    await tester.pumpAndSettle();
    expect(find.text('Cafe'), findsNothing);
    expect(find.text('Balance check'), findsNothing);
    expect(find.text('Boss'), findsOneWidget);
    expect(find.text('+¥1,000.00'), findsWidgets);
    expect(journalTabRequests(server), hasLength(1));

    await tester.tap(find.text('Boss'));
    await tester.pumpAndSettle();
    expect(find.text('Transaction'), findsOneWidget);
    expect(find.byKey(const Key('trx.subtitle')), findsOneWidget);
    expect(find.text('Boss · Salary'), findsOneWidget);
    expect(find.text('Income:Salary'), findsOneWidget);
    expect(find.text('#work'), findsOneWidget);
    expect(find.text('^payslip-9'), findsOneWidget);
    expect(find.text('auto'), findsOneWidget);

    // Copy as text.
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.tap(find.byKey(const Key('trx.copy')));
    await tester.pumpAndSettle();
    expect(copied, startsWith('2023-09-29 09:00:00 * "Boss" "Salary" #work ^payslip-9\n  source: "zhang-app"'));
    expect(find.text('Copied to clipboard'), findsOneWidget);
  });

  testWidgets('journal: balance checks show the asserted amount; a pad absorbs its check', (tester) async {
    final server = FakeZhangServer(
      journals: [
        balanceCheckJson(id: 'bad', datetime: '2023-09-28T23:00:00', asserted: '100', checked: '146094.50', sequence: 9),
        balanceCheckJson(id: 'ok', datetime: '2023-09-27T23:00:00', asserted: '500', checked: '500', sequence: 8),
        balanceCheckJson(id: 'padcheck', datetime: '2023-09-26T01:00:00', account: 'Assets:Bank', asserted: '700', checked: '700', sequence: 7),
        balancePadJson(id: 'pad', datetime: '2023-09-26T01:00:00', account: 'Assets:Bank', amount: '700', sequence: 6),
      ],
    );
    await pumpApp(tester, server);
    await openJournalTab(tester);

    final bad = find.byKey(const Key('journal.row.bad'));
    expect(find.descendant(of: bad, matching: find.text('Balance check failed')), findsOneWidget);
    expect(find.descendant(of: bad, matching: find.text('¥100.00')), findsOneWidget);
    final ok = find.byKey(const Key('journal.row.ok'));
    expect(find.descendant(of: ok, matching: find.text('Balance check')), findsOneWidget);
    expect(find.descendant(of: ok, matching: find.text('¥500.00')), findsOneWidget);
    // `balance … with pad`: one row for the pad, its check folded in.
    expect(find.byKey(const Key('journal.row.padcheck')), findsNothing);
    final pad = find.byKey(const Key('journal.row.pad'));
    expect(find.descendant(of: pad, matching: find.text('Balance pad')), findsOneWidget);
    expect(find.descendant(of: pad, matching: find.text('+¥700.00')), findsOneWidget);
    expect(find.descendant(of: pad, matching: find.textContaining('to ¥700.00')), findsOneWidget);

    await tester.tap(bad);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.byKey(const Key('trx.amount'))).data, '¥100.00');
    expect(find.text('Balance check failed'), findsOneWidget);
    expect(find.text('Actual balance ¥146,094.50'), findsOneWidget);
    expect(find.text('Difference −¥145,994.50'), findsOneWidget);
  });

  testWidgets('journal: keyword search goes to the server; no match offers clearing', (tester) async {
    final server = FakeZhangServer(journals: generateExpenses(5));
    await pumpApp(tester, server);
    await openJournalTab(tester);

    await tester.tap(find.byKey(const Key('journal.searchToggle')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('journal.search')), 'nothing-matches');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(journalTabRequests(server).last.uri.queryParameters['keyword'], 'nothing-matches');
    expect(find.text('No matching transactions'), findsOneWidget);

    await tester.tap(find.byKey(const Key('journal.clearFilters')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('journal.item.id-0')), findsOneWidget);
  });

  testWidgets('journal: empty ledger', (tester) async {
    final server = FakeZhangServer(journals: []);
    await pumpApp(tester, server);
    await openJournalTab(tester);
    expect(find.text('No transactions yet'), findsOneWidget);
  });

  testWidgets('journal: a failing next page shows retry in the footer', (tester) async {
    final server = FakeZhangServer(journals: generateExpenses(60))..failingPages = {2};
    await pumpApp(tester, server);
    await openJournalTab(tester);
    final list = find.descendant(
      of: find.byKey(const PageStorageKey('journal.list')),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(find.byKey(const Key('journal.loadMoreRetry')), 600, scrollable: list);
    await tester.pumpAndSettle();
    expect(find.text('Failed to load more'), findsOneWidget);

    server.failingPages = {};
    await tester.tap(find.byKey(const Key('journal.loadMoreRetry')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.byKey(const ValueKey('journal.item.id-59')), 600, scrollable: list);
    expect(find.text('Failed to load more'), findsNothing);
  });

  testWidgets('journal: month header shows unconverted foreign currencies with currency codes', (tester) async {
    Map<String, Object?> inv(List<(String, String)> items) => {
      'positions': [
        for (final (n, c) in items)
          {
            'units': {'number': n, 'currency': c},
            'cost': null,
          },
      ],
    };
    final commodities = [
      {'name': 'CNY', 'precision': 2, 'prefix': '¥', 'rounding': 'RoundDown', 'total_amount': '0'},
      {'name': 'JPY', 'precision': 0, 'prefix': '¥', 'rounding': 'RoundDown', 'total_amount': '0'},
      {'name': 'USD', 'precision': 2, 'prefix': '\$', 'rounding': 'RoundDown', 'total_amount': '0'},
    ];

    // 1. Foreign currency only (no price).
    final foreignOnly = FakeZhangServer(journals: generateExpenses(2), commodities: commodities);
    foreignOnly.builtins.answers['report.flows'] = (_) => {
      ...batchResult('statistic_summary.json', 2),
      'rows': [
        ['Expenses', inv([('2480', 'JPY')]), inv([('2480', 'JPY')])],
      ],
    };
    await pumpApp(tester, foreignOnly);
    await openJournalTab(tester);
    expect(find.text('Exp ¥0.00'), findsOneWidget);
    expect(find.byKey(const Key('journal.month.2023-09.unconverted')), findsOneWidget);
    expect(find.text('Not in total (no price): Exp 2,480 JPY'), findsOneWidget);

    // 2. Mixed currencies (CNY + unpriced JPY expense and USD income).
    final mixed = FakeZhangServer(journals: generateExpenses(2), commodities: commodities);
    mixed.builtins.answers['report.flows'] = (_) => {
      ...batchResult('statistic_summary.json', 2),
      'rows': [
        [
          'Expenses',
          inv([('500', 'CNY'), ('1200', 'JPY')]),
          inv([('500', 'CNY'), ('1200', 'JPY')]),
        ],
        [
          'Income',
          inv([('-800', 'CNY'), ('-300', 'USD')]),
          inv([('-800', 'CNY'), ('-300', 'USD')]),
        ],
      ],
    };
    await pumpApp(tester, mixed);
    await openJournalTab(tester);
    expect(find.text('Exp ¥500.00'), findsOneWidget);
    expect(find.text('Inc ¥800.00'), findsOneWidget);
    expect(find.text('Not in total (no price): Exp 1,200 JPY · Inc 300.00 USD'), findsOneWidget);
  });
}
