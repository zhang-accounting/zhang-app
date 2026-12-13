import 'package:decimal/decimal.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zhang_app/data/models/commodity.dart';
import 'package:zhang_app/data/repositories/ledger_data_providers.dart';
import 'package:zhang_app/features/accounts/account_detail_screen.dart';
import 'package:zhang_app/features/stats/report_period.dart';
import 'package:zhang_app/features/stats/reports_providers.dart';

import '../../helpers/builtin_fake.dart';
import '../../helpers/fake_adapter.dart';
import '../../helpers/fixtures.dart';
import '../accounts/ledger_app_harness.dart';

/// `report.account_totals` for Income (two accounts), in the captured
/// column layout.
Map<String, Object?> _incomeTotals() {
  Map<String, Object?> inv(String n) => {
    'positions': [
      {
        'units': {'number': n, 'currency': 'CNY'},
        'cost': null,
      },
    ],
  };
  return {
    ...batchResult('statistic_rank.json', 0),
    'rows': [
      ['Income:Salary', inv('-200'), inv('-200')],
      ['Income:Publisher:A', inv('-148'), inv('-148')],
    ],
  };
}

FakeBuiltins _builtins() => FakeBuiltins({
  'report.account_totals': (p) =>
      p['type'] == 'Income' ? _incomeTotals() : batchResult('statistic_rank.json', 0),
});

ResponseBody _route(String path, RequestOptions o) => switch (path) {
  '/statistic/graph' => jsonResponse(fixture('statistic_graph.json')),
  '/accounts' => data(const []),
  _ when path.endsWith('/journals') => jsonResponse(fixture('account_journals.json')),
  _ when path.startsWith('/accounts/') => jsonResponse(fixture('account_detail.json')),
  _ => jsonResponse({'message': 'not found'}, status: 404),
};

Finder _key(String k) => find.byKey(Key(k));

String _text(WidgetTester tester, String key) => tester.widget<Text>(_key(key)).data!;

/// Scrolls the reports list until [finder] is built, then fully on screen.
Future<void> _show(WidgetTester tester, Finder finder, {double delta = 200}) async {
  final list = find.descendant(of: _key('reports.list'), matching: find.byType(Scrollable)).first;
  await tester.scrollUntilVisible(finder, delta, scrollable: list);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('reports: KPIs, bars, donut, drill-down, open account, step period', (tester) async {
    final builtins = _builtins();
    final (container, adapter) = await pumpLedgerApp(
      tester,
      _route,
      now: DateTime(2023, 9, 15, 10),
      builtins: builtins,
    );
    await tester.tap(find.text('Reports'));
    await tester.pumpAndSettle();

    expect(_text(tester, 'reports.periodLabel'), 'September 2023');
    expect(builtins.callsTo('report.flows').last.params, {
      'from': '2023-09-01',
      'to': '2023-09-30',
      'currency': 'CNY',
    });
    expect(builtins.callsTo('report.account_totals').last.params['type'], 'Expenses');
    final graphReq = adapter.requests.lastWhere((r) => r.path == '/statistic/graph');
    expect(graphReq.queryParameters, {'from': '2023-09-01', 'to': '2023-09-30', 'interval': 'Day'});

    // KPIs from the summary: income flipped to positive, net = income − expense.
    expect(
      find.descendant(of: _key('reports.kpi.income'), matching: find.text('¥436.00')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: _key('reports.kpi.expense'), matching: find.text('¥798.68')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: _key('reports.kpi.net'), matching: find.text('−¥362.68')),
      findsOneWidget,
    );
    expect(_key('reports.kpi.unconverted'), findsNothing);

    expect(_key('reports.cashflowChart'), findsOneWidget);

    await _show(tester, _key('reports.donut'), delta: 200);
    expect(_text(tester, 'reports.donutTotal'), '¥798.68');
    expect(_key('reports.rank.unconverted'), findsNothing);

    // Top level aggregates to the 2nd segment; PersonalDiet drills down.
    await _show(tester, _key('reports.rank.Expenses:PersonalDiet'), delta: 200);
    await tester.tap(_key('reports.rank.Expenses:PersonalDiet'));
    await tester.pumpAndSettle();
    expect(_key('reports.crumb.Expenses'), findsOneWidget);
    expect(_key('reports.rank.Expenses:PersonalDiet:Lunch'), findsOneWidget);
    expect(_key('reports.rank.Expenses:Clothing'), findsNothing);

    // Leaf → account detail inside the Reports tab.
    await tester.tap(_key('reports.rank.Expenses:PersonalDiet:Lunch'));
    await tester.pumpAndSettle();
    expect(find.byType(AccountDetailScreen), findsOneWidget);
    expect(
      adapter.requests.any((r) => r.path == '/accounts/Expenses%3APersonalDiet%3ALunch/journals'),
      isTrue,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();

    // Breadcrumb back to the top.
    await _show(tester, _key('reports.rankUp'), delta: -200);
    await tester.tap(_key('reports.rankUp'));
    await tester.pumpAndSettle();
    expect(_key('reports.crumb.Expenses'), findsNothing);
    await _show(tester, _key('reports.rank.Expenses:Clothing'), delta: 200);

    // Income segment.
    await _show(tester, _key('reports.rankType'), delta: -200);
    await tester.tap(find.descendant(of: _key('reports.rankType'), matching: find.text('Income')));
    await tester.pumpAndSettle();
    expect(builtins.callsTo('report.account_totals').last.params['type'], 'Income');
    await _show(tester, _key('reports.rank.Income:Salary'), delta: 200);
    expect(
      find.descendant(of: _key('reports.rank.Income:Salary'), matching: find.text('¥200.00')),
      findsOneWidget,
    );

    // Step to the previous month.
    await _show(tester, _key('reports.prevPeriod'), delta: -300);
    await tester.tap(_key('reports.prevPeriod'));
    await tester.pumpAndSettle();
    expect(_text(tester, 'reports.periodLabel'), 'August 2023');
    expect(container.read(reportPeriodProvider), ReportPeriod.month(DateTime(2023, 8)));
    expect(builtins.callsTo('report.flows').last.params['from'], '2023-08-01');
    expect(builtins.callsTo('report.flows').last.params['to'], '2023-08-31');
    // The fixture graph has no August postings → empty state instead of axes.
    expect(_key('reports.cashflowEmpty'), findsOneWidget);

    // Next is allowed back to September but not into the future.
    await tester.tap(_key('reports.nextPeriod'));
    await tester.pumpAndSettle();
    expect(_text(tester, 'reports.periodLabel'), 'September 2023');
    expect(tester.widget<IconButton>(_key('reports.nextPeriod')).onPressed, isNull);

    // Year view.
    final year = find.descendant(of: _key('reports.periodKind'), matching: find.text('Year'));
    await _show(tester, year, delta: -300);
    await tester.tap(year);
    await tester.pumpAndSettle();
    expect(_text(tester, 'reports.periodLabel'), '2023');
    expect(_key('reports.cashflowChart'), findsOneWidget);
  });

  testWidgets('reports: card-level error with retry', (tester) async {
    var fail = true;
    final builtins = _builtins()
      ..intercept = (call) =>
          fail && call.name == 'report.flows' ? jsonResponse({'message': 'boom'}, status: 500) : null;
    await pumpLedgerApp(tester, _route, now: DateTime(2023, 9, 15), builtins: builtins);
    await tester.tap(find.text('Reports'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Server error 500'), findsOneWidget);
    expect(_key('reports.cashflowChart'), findsOneWidget); // other cards still render
    fail = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(_key('reports.kpi.income'), findsOneWidget);
  });

  testWidgets('reports: unpriced foreign currency only shows KPI notice and category rows instead of empty', (
    tester,
  ) async {
    Map<String, Object?> inv(List<(String, String)> items) => {
      'positions': [
        for (final (n, c) in items)
          {
            'units': {'number': n, 'currency': c},
            'cost': null,
          },
      ],
    };
    final commodities = {
      'CNY': Commodity(name: 'CNY', precision: 2, prefix: '¥', totalAmount: Decimal.zero),
      'JPY': Commodity(name: 'JPY', precision: 0, prefix: '¥', totalAmount: Decimal.zero),
      'USD': Commodity(name: 'USD', precision: 2, prefix: '\$', totalAmount: Decimal.zero),
    };
    final builtins = FakeBuiltins({
      'report.flows': (_) => {
        ...batchResult('statistic_summary.json', 2),
        'rows': [
          ['Expenses', inv([('2480', 'JPY')]), inv([('2480', 'JPY')])],
          ['Income', inv([('-450', 'USD')]), inv([('-450', 'USD')])],
        ],
      },
      'report.account_totals': (p) {
        if (p['type'] == 'Income') {
          return {
            ...batchResult('statistic_rank.json', 0),
            'rows': [
              ['Income:Freelance', inv([('-450', 'USD')]), inv([('-450', 'USD')])],
            ],
          };
        }
        return {
          ...batchResult('statistic_rank.json', 0),
          'rows': [
            ['Expenses:Dining:Cafe', inv([('880', 'JPY')]), inv([('880', 'JPY')])],
            ['Expenses:Dining:Bento', inv([('600', 'JPY')]), inv([('600', 'JPY')])],
            ['Expenses:Transit', inv([('1000', 'JPY')]), inv([('1000', 'JPY')])],
          ],
        };
      },
    });

    await pumpLedgerApp(
      tester,
      _route,
      now: DateTime(2023, 9, 15, 10),
      builtins: builtins,
      overrides: [commoditiesProvider.overrideWith((ref) async => commodities)],
    );
    await tester.tap(find.text('Reports'));
    await tester.pumpAndSettle();

    // KPI stays in operating currency and displays the unconverted notice with codes.
    expect(find.descendant(of: _key('reports.kpi.expense'), matching: find.text('¥0.00')), findsOneWidget);
    expect(
      find.descendant(
        of: _key('reports.kpi.unconverted'),
        matching: find.text('Not in total (no price): Income 450.00 USD · Expense 2,480 JPY'),
      ),
      findsOneWidget,
    );

    // Breakdown does NOT falsely report "No expenses"; shows notice and drillable rows.
    await _show(tester, _key('reports.rank.unconverted'), delta: 200);
    expect(_key('reports.rankEmpty'), findsNothing);
    expect(_key('reports.donut'), findsNothing);
    expect(
      find.descendant(
        of: _key('reports.rank.unconverted'),
        matching: find.text('Not in total (no price): 2,480 JPY'),
      ),
      findsOneWidget,
    );
    await _show(tester, _key('reports.rank.Expenses:Dining'), delta: 200);
    expect(
      find.descendant(of: _key('reports.rank.Expenses:Dining'), matching: find.text('1,480 JPY')),
      findsOneWidget,
    );
    await _show(tester, _key('reports.rank.Expenses:Transit'), delta: 200);
    expect(
      find.descendant(of: _key('reports.rank.Expenses:Transit'), matching: find.text('1,000 JPY')),
      findsOneWidget,
    );

    // Drill down into unconverted parent category.
    await tester.tap(_key('reports.rank.Expenses:Dining'));
    await tester.pumpAndSettle();
    expect(_key('reports.rank.Expenses:Dining:Cafe'), findsOneWidget);
    expect(
      find.descendant(of: _key('reports.rank.Expenses:Dining:Cafe'), matching: find.text('880 JPY')),
      findsOneWidget,
    );

    // Switch to Income segment: shows Freelance instead of "No income".
    await _show(tester, _key('reports.rankType'), delta: -200);
    await tester.tap(find.descendant(of: _key('reports.rankType'), matching: find.text('Income')));
    await tester.pumpAndSettle();
    await _show(tester, _key('reports.rank.Income:Freelance'), delta: 200);
    expect(_key('reports.rankEmpty'), findsNothing);
    expect(
      find.descendant(of: _key('reports.rank.Income:Freelance'), matching: find.text('450.00 USD')),
      findsOneWidget,
    );
  });

  testWidgets('reports: mixed currencies show donut, unconverted notice, and mixed/unconverted rows', (
    tester,
  ) async {
    Map<String, Object?> inv(List<(String, String)> items) => {
      'positions': [
        for (final (n, c) in items)
          {
            'units': {'number': n, 'currency': c},
            'cost': null,
          },
      ],
    };
    final commodities = {
      'CNY': Commodity(name: 'CNY', precision: 2, prefix: '¥', totalAmount: Decimal.zero),
      'JPY': Commodity(name: 'JPY', precision: 0, prefix: '¥', totalAmount: Decimal.zero),
    };
    final builtins = FakeBuiltins({
      'report.flows': (_) => {
        ...batchResult('statistic_summary.json', 2),
        'rows': [
          [
            'Expenses',
            inv([('170', 'CNY'), ('1880', 'JPY')]),
            inv([('170', 'CNY'), ('1880', 'JPY')]),
          ],
        ],
      },
      'report.account_totals': (_) => {
        ...batchResult('statistic_rank.json', 0),
        'rows': [
          [
            'Expenses:Dining',
            inv([('170', 'CNY'), ('880', 'JPY')]),
            inv([('170', 'CNY'), ('880', 'JPY')]),
          ],
          [
            'Expenses:Transit',
            inv([('1000', 'JPY')]),
            inv([('1000', 'JPY')]),
          ],
        ],
      },
    });

    await pumpLedgerApp(
      tester,
      _route,
      now: DateTime(2023, 9, 15, 10),
      builtins: builtins,
      overrides: [commoditiesProvider.overrideWith((ref) async => commodities)],
    );
    await tester.tap(find.text('Reports'));
    await tester.pumpAndSettle();

    expect(find.descendant(of: _key('reports.kpi.expense'), matching: find.text('¥170.00')), findsOneWidget);
    expect(
      find.descendant(
        of: _key('reports.kpi.unconverted'),
        matching: find.text('Not in total (no price): Expense 1,880 JPY'),
      ),
      findsOneWidget,
    );

    await _show(tester, _key('reports.donut'), delta: 200);
    expect(_text(tester, 'reports.donutTotal'), '¥170.00');
    await _show(tester, _key('reports.rank.unconverted'), delta: 200);
    expect(
      find.descendant(
        of: _key('reports.rank.unconverted'),
        matching: find.text('Not in total (no price): 1,880 JPY'),
      ),
      findsOneWidget,
    );
    await _show(tester, _key('reports.rank.Expenses:Dining'), delta: 200);
    expect(
      find.descendant(of: _key('reports.rank.Expenses:Dining'), matching: find.text('¥170.00')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: _key('reports.rank.Expenses:Dining'), matching: find.text('880 JPY')),
      findsOneWidget,
    );
    await _show(tester, _key('reports.rank.Expenses:Transit'), delta: 200);
    expect(
      find.descendant(of: _key('reports.rank.Expenses:Transit'), matching: find.text('1,000 JPY')),
      findsOneWidget,
    );
  });
}
