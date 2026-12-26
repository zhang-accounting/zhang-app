import 'package:decimal/decimal.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zhang_app/data/api/zhang_api_client.dart';
import 'package:zhang_app/data/models/amount.dart';
import 'package:zhang_app/data/models/query_result.dart';
import 'package:zhang_app/data/models/statistic.dart';
import 'package:zhang_app/data/repositories/ledger_data_providers.dart';
import 'package:zhang_app/features/home/home_providers.dart';
import 'package:zhang_app/features/journals/journal_providers.dart';
import 'package:zhang_app/features/journals/year_month.dart';

import '../../helpers/builtin_fake.dart';
import '../journals/fake_server.dart';

void main() {
  test('summary figures flip the income sign; net = income − expense', () {
    final summary = StatisticSummary.fromResults(
      [for (var i = 0; i < 4; i++) QueryResult.fromJson(batchResult('statistic_summary.json', i))],
      from: DateTime(2023, 9),
      to: DateTime(2023, 9, 30),
      currency: 'CNY',
    );
    final f = HomeSummaryFigures.from(summary);
    expect(f.expense, Amount.parse('798.6775', 'CNY'));
    expect(f.income, Amount.parse('436', 'CNY'));
    expect(f.net, Amount.parse('-362.6775', 'CNY'));
    expect(f.hasUnconverted, isFalse);
    expect(f.unconvertedExpense, isEmpty);
    expect(f.unconvertedIncome, isEmpty);
    expect(f.isEmpty, isFalse);
  });

  test('summary figures expose unconverted expense/income with matching display signs', () {
    final zero = CalculatedAmount(calculated: Amount(Decimal.zero, 'CNY'));
    // Unpriced foreign currency only (expenses + income + refund).
    final foreignOnly = StatisticSummary(
      from: DateTime(2026, 6),
      to: DateTime(2026, 6, 30),
      balance: zero,
      liability: zero,
      expense: CalculatedAmount(
        calculated: Amount(Decimal.zero, 'CNY'),
        detail: {'JPY': Decimal.parse('2480'), 'EUR': Decimal.parse('-25')},
        unconverted: {'JPY': Decimal.parse('2480'), 'EUR': Decimal.parse('-25')},
      ),
      income: CalculatedAmount(
        calculated: Amount(Decimal.zero, 'CNY'),
        detail: {'USD': Decimal.parse('-300')},
        unconverted: {'USD': Decimal.parse('-300')},
      ),
      transactionNumber: 3,
    );
    final f = HomeSummaryFigures.from(foreignOnly);
    expect(f.expense, Amount(Decimal.zero, 'CNY'));
    expect(f.income, Amount(Decimal.zero, 'CNY'));
    expect(f.net, Amount(Decimal.zero, 'CNY'));
    expect(f.hasUnconverted, isTrue);
    expect(f.isEmpty, isFalse);
    expect(f.unconvertedExpense, [Amount.parse('-25', 'EUR'), Amount.parse('2480', 'JPY')]);
    expect(f.unconvertedIncome, [Amount.parse('300', 'USD')]);

    // Mixed operating currency + unpriced foreign currency.
    final mixed = StatisticSummary(
      from: DateTime(2026, 6),
      to: DateTime(2026, 6, 30),
      balance: zero,
      liability: zero,
      expense: CalculatedAmount(
        calculated: Amount.parse('500', 'CNY'),
        detail: {'CNY': Decimal.parse('500'), 'JPY': Decimal.parse('1200')},
        unconverted: {'JPY': Decimal.parse('1200')},
      ),
      income: CalculatedAmount(
        calculated: Amount.parse('-800', 'CNY'),
        detail: {'CNY': Decimal.parse('-800')},
      ),
      transactionNumber: 2,
    );
    final fm = HomeSummaryFigures.from(mixed);
    expect(fm.expense, Amount.parse('500', 'CNY'));
    expect(fm.income, Amount.parse('800', 'CNY'));
    expect(fm.net, Amount.parse('300', 'CNY'));
    expect(fm.hasUnconverted, isTrue);
    expect(fm.unconvertedExpense, [Amount.parse('1200', 'JPY')]);
    expect(fm.unconvertedIncome, isEmpty);
  });

  test('month summary sends the month as ledger dates in one batch', () async {
    final server = FakeZhangServer();
    final container = ProviderContainer(
      overrides: [zhangApiClientProvider.overrideWithValue(server.client)],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    final month = YearMonth(2023, 9);
    await container.read(monthSummaryProvider(month).future);
    // Cached per month: a second read does not refetch.
    await container.read(monthSummaryProvider(month).future);
    expect(server.requestsTo('/query/builtins'), hasLength(1));
    expect(server.builtins.callsTo('report.flows').single.params, {
      'from': '2023-09-01',
      'to': '2023-09-30',
      'currency': 'CNY',
    });
    expect(server.builtins.callsTo('report.net_worth').single.params, {'to': '2023-09-30', 'currency': 'CNY'});
    expect(server.builtins.callsTo('report.transaction_count').single.params, {
      'from': '2023-09-01',
      'to': '2023-09-30',
    });
  });

  test('home month: previous always, next never past the current month', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final now = YearMonth.now();
    final notifier = container.read(homeMonthProvider.notifier);
    expect(container.read(homeMonthProvider), now);
    expect(notifier.canGoNext, isFalse);
    notifier.next();
    expect(container.read(homeMonthProvider), now);
    notifier.previous();
    expect(container.read(homeMonthProvider), now.previous);
    expect(notifier.canGoNext, isTrue);
    notifier.next();
    expect(container.read(homeMonthProvider), now);
  });

  test('clock offsets round to 15 minutes', () {
    expect(roundClockOffset(const Duration(hours: 1, seconds: 40)), const Duration(hours: 1));
    expect(roundClockOffset(const Duration(minutes: 7)), Duration.zero);
    expect(roundClockOffset(const Duration(hours: -9, seconds: 3)), const Duration(hours: -9));
    expect(roundClockOffset(const Duration(minutes: 5, hours: 5, seconds: 59)), const Duration(hours: 5));
  });

  test('home month follows the ledger clock (ledger.now), not the device', () async {
    final server = FakeZhangServer();
    server.builtins.answers['ledger.now'] = (_) => {
      ...singleResult('ledger_now.json'),
      'rows': [
        ['2030-01-15', '10:00:00'],
      ],
    };
    final container = ProviderContainer(
      overrides: [zhangApiClientProvider.overrideWithValue(server.client)],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    container.listen(homeMonthProvider, (_, _) {});
    await container.read(ledgerClockOffsetProvider.future);
    expect(container.read(homeMonthProvider), YearMonth(2030, 1));
    expect(container.read(homeMonthProvider.notifier).canGoNext, isFalse);
    final now = container.read(ledgerClockProvider)();
    expect(YearMonth.of(now), YearMonth(2030, 1));
  });
}
