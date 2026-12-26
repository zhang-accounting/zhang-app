import 'dart:async';
import 'dart:convert';

import 'package:decimal/decimal.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zhang_app/data/api/idempotency.dart';
import 'package:zhang_app/data/api/zhang_api_client.dart';
import 'package:zhang_app/data/models/account.dart';
import 'package:zhang_app/data/models/amount.dart';
import 'package:zhang_app/data/models/transaction_request.dart';
import 'package:zhang_app/data/profiles/server_profile.dart';
import 'package:zhang_app/data/repositories/journal_repository.dart';
import 'package:zhang_app/features/tally/tally.dart';
import 'package:zhang_app/features/transaction_new/advanced_draft.dart';
import 'package:zhang_app/features/transaction_new/create_intent.dart';
import 'package:zhang_app/features/transaction_new/entry_form.dart';
import 'package:zhang_app/features/transaction_new/entry_mode.dart';
import 'package:zhang_app/features/transaction_new/transaction_builder.dart';
import 'package:zhang_app/features/transaction_new/transaction_history.dart';

import '../../helpers/fake_adapter.dart';

Account _acct(
  String name, {
  String? alias,
  AccountStatus status = AccountStatus.open,
  String currency = 'CNY',
}) => Account(
  name: name,
  status: status,
  alias: alias,
  amount: CalculatedAmount(
    calculated: Amount(Decimal.zero, currency),
    detail: {currency: Decimal.zero},
  ),
);

final _ledgerAccounts = <Account>[
  _acct('Assets:WeChat', alias: '微信零钱'),
  _acct('Assets:Bank:CMB', alias: '招商银行'),
  _acct('Assets:Receivables:Friends', alias: '好友代付'),
  _acct('Liabilities:CreditCard:CMB', alias: '招行信用卡'),
  _acct('Expenses:Food', alias: '餐饮'),
  _acct('Expenses:Food:Coffee', alias: '咖啡'),
  _acct('Expenses:Food:Dining', alias: '正餐'),
  _acct('Expenses:Medical:Dental', alias: '牙科'),
  _acct('Expenses:ClosedCat', status: AccountStatus.close),
  _acct('Assets:ClosedBank', status: AccountStatus.close),
  _acct('Income:Salary', alias: '工资'),
  _acct('Equity:OpeningBalances'),
];

class _FakeIdempotentServer {
  final seenKeys = <String?>[];
  final written = <(String?, Map<String, Object?>)>[];

  late final repository = JournalRepository(
    ZhangApiClient(
      const ServerProfile(
        id: 'p',
        name: 'Test',
        baseUrl: 'http://127.0.0.1:18012',
      ),
      dio: Dio(BaseOptions(baseUrl: 'http://127.0.0.1:18012/api'))
        ..httpClientAdapter = FakeAdapter(_handle),
    ),
  );

  ResponseBody _handle(RequestOptions options) {
    final key = options.headers[Idempotency.keyHeader] as String?;
    seenKeys.add(key);
    final existing = key == null
        ? -1
        : written.indexWhere((entry) => entry.$1 == key);
    if (existing >= 0) {
      return ResponseBody.fromString(
        jsonEncode({
          'data': {'id': 'tx-$existing', 'version': 'v-$existing'},
        }),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
          'Idempotency-Replayed': ['true'],
        },
      );
    }
    written.add((key, (options.data as Map).cast<String, Object?>()));
    return jsonResponse({
      'data': {'id': 'tx-${written.length - 1}', 'version': 'v-0'},
    });
  }
}

void main() {
  final today = DateTime(2026, 12, 26, 10, 30);

  group('mapTallyIrToDraft simple 2-leg routing', () {
    test('maps simple 2-leg same-currency expense to EntryForm with category, subcategory, funding, tags, and changedFields', () {
      final intent = CreateIntent();
      const ir = TallyTransactionIr(
        date: '2026-12-26',
        time: null,
        flag: '*',
        payee: '瑞幸咖啡',
        narration: '生椰拿铁',
        postings: [
          TallyPostingIr(
            account: 'Expenses:Food:Coffee',
            amount: '16.50',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Assets:WeChat',
            amount: '-16.50',
            currency: 'CNY',
          ),
        ],
        tags: ['#coffee', 'work:day'],
        confidence: 'high',
      );

      final result = mapTallyIrToDraft(
        ir,
        accounts: _ledgerAccounts,
        today: today,
        intent: intent,
      );

      expect(result, isA<TallySimpleFormMapping>());
      final simple = result as TallySimpleFormMapping;
      expect(identical(simple.intent, intent), isTrue);
      expect(simple.form.mode, EntryMode.expense);
      expect(simple.form.amount.value, Decimal.parse('16.50'));
      expect(simple.form.commodity, 'CNY');
      expect(simple.form.category, 'Expenses:Food');
      expect(simple.form.subcategory, 'Expenses:Food:Coffee');
      expect(simple.form.categoryAccount, 'Expenses:Food:Coffee');
      expect(simple.form.funding, 'Assets:WeChat');
      expect(simple.form.fundingExplicit, isTrue);
      // Same day with null time keeps date == null ("now" at save time).
      expect(simple.form.date, isNull);
      expect(simple.form.tags, ['coffee', 'work-day']);
      expect(simple.payee, '瑞幸咖啡');
      expect(simple.narration, '生椰拿铁');
      expect(simple.sentinelNotice, isNull);
      expect(
        simple.changedFields,
        containsAll([
          TallyFilledField.amount,
          TallyFilledField.commodity,
          TallyFilledField.category,
          TallyFilledField.subcategory,
          TallyFilledField.funding,
          TallyFilledField.payee,
          TallyFilledField.narration,
          TallyFilledField.tags,
        ]),
      );
    });

    test('maps past date without time to 12:00 noon and explicit time to exact wall-clock DateTime', () {
      const yesterdayNoTime = TallyTransactionIr(
        date: '2026-12-25',
        time: null,
        flag: '*',
        payee: '星巴克',
        postings: [
          TallyPostingIr(
            account: 'Expenses:Food:Coffee',
            amount: '32',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Assets:WeChat',
            amount: '-32',
            currency: 'CNY',
          ),
        ],
        confidence: 'high',
      );
      final r1 = mapTallyIrToDraft(
        yesterdayNoTime,
        accounts: _ledgerAccounts,
        today: today,
        intent: CreateIntent(),
      ) as TallySimpleFormMapping;
      expect(r1.form.date, DateTime(2026, 12, 25, 12, 0));

      const exactTime = TallyTransactionIr(
        date: '2026-12-26',
        time: '08:45:12',
        flag: '*',
        payee: '星巴克',
        postings: [
          TallyPostingIr(
            account: 'Expenses:Food:Coffee',
            amount: '32',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Assets:WeChat',
            amount: '-32',
            currency: 'CNY',
          ),
        ],
        confidence: 'high',
      );
      final r2 = mapTallyIrToDraft(
        exactTime,
        accounts: _ledgerAccounts,
        today: today,
        intent: CreateIntent(),
      ) as TallySimpleFormMapping;
      expect(r2.form.date, DateTime(2026, 12, 26, 8, 45, 12));
    });

    test(
      'maps simple income and transfer transactions to matching EntryMode',
      () {
        const incomeIr = TallyTransactionIr(
          date: '2026-12-26',
          flag: '*',
          payee: 'Acme Corp',
          narration: 'December salary',
          postings: [
            TallyPostingIr(
              account: 'Income:Salary',
              amount: '-15000',
              currency: 'CNY',
            ),
            TallyPostingIr(
              account: 'Assets:Bank:CMB',
              amount: '15000',
              currency: 'CNY',
            ),
          ],
          confidence: 'high',
        );
        final incomeRes = mapTallyIrToDraft(
          incomeIr,
          accounts: _ledgerAccounts,
          today: today,
          intent: CreateIntent(),
        ) as TallySimpleFormMapping;
        expect(incomeRes.form.mode, EntryMode.income);
        expect(incomeRes.form.categoryAccount, 'Income:Salary');
        expect(incomeRes.form.funding, 'Assets:Bank:CMB');

        const transferIr = TallyTransactionIr(
          date: '2026-12-26',
          flag: '*',
          payee: '还款',
          postings: [
            TallyPostingIr(
              account: 'Assets:Bank:CMB',
              amount: '-3000',
              currency: 'CNY',
            ),
            TallyPostingIr(
              account: 'Liabilities:CreditCard:CMB',
              amount: '3000',
              currency: 'CNY',
            ),
          ],
          confidence: 'high',
        );
        final transferRes = mapTallyIrToDraft(
          transferIr,
          accounts: _ledgerAccounts,
          today: today,
          intent: CreateIntent(),
        ) as TallySimpleFormMapping;
        expect(transferRes.form.mode, EntryMode.transfer);
        expect(transferRes.form.from, 'Assets:Bank:CMB');
        expect(transferRes.form.to, 'Liabilities:CreditCard:CMB');
      },
    );
  });

  group('mapTallyIrToDraft lossless AdvancedDraft routing', () {
    test('routes >=3 leg AA split to AdvancedDraft carrying the exact same CreateIntent', () {
      final intent = CreateIntent();
      const splitIr = TallyTransactionIr(
        date: '2026-12-26',
        flag: '*',
        payee: '海底捞',
        narration: '2人AA聚餐',
        postings: [
          TallyPostingIr(
            account: 'Expenses:Food:Dining',
            amount: '120.00',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Assets:Receivables:Friends',
            amount: '120.00',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Liabilities:CreditCard:CMB',
            amount: '-240.00',
            currency: 'CNY',
          ),
        ],
        tags: ['dinner'],
        confidence: 'high',
      );

      final result = mapTallyIrToDraft(
        splitIr,
        accounts: _ledgerAccounts,
        today: today,
        intent: intent,
      );

      expect(result, isA<TallyAdvancedDraftMapping>());
      final adv = result as TallyAdvancedDraftMapping;
      expect(identical(adv.intent, intent), isTrue);
      expect(identical(adv.toAdvancedEntryArgs().intent, intent), isTrue);
      expect(adv.draft.postings, hasLength(3));
      expect(adv.draft.payee, '海底捞');
      expect(validateAdvanced(adv.draft), isEmpty);
      expect(balanceOf(adv.draft.postings).isBalanced, isTrue);
    });

    test(
      'routes cross-currency @ and @@ transactions to AdvancedDraft losslessly',
      () {
        final intent = CreateIntent();
        const fxIr = TallyTransactionIr(
          date: '2026-12-26',
          flag: '*',
          payee: 'Cloud Hosting',
          narration: 'Monthly bill',
          postings: [
            TallyPostingIr(
              account: 'Expenses:Food:Dining',
              amount: '100.00',
              currency: 'USD',
              totalPrice: TallyPriceIr(amount: '725.00', currency: 'CNY'),
            ),
            TallyPostingIr(
              account: 'Liabilities:CreditCard:CMB',
              amount: '-725.00',
              currency: 'CNY',
            ),
          ],
          links: ['^inv-42'],
          meta: {'channel': 'receipt_ocr'},
          confidence: 'high',
        );

        final result = mapTallyIrToDraft(
          fxIr,
          accounts: _ledgerAccounts,
          today: today,
          intent: intent,
        );

        expect(result, isA<TallyAdvancedDraftMapping>());
        final adv = result as TallyAdvancedDraftMapping;
        expect(identical(adv.intent, intent), isTrue);
        expect(adv.draft.postings[0].price, '@@ 725.00 CNY');
        expect(adv.draft.links, ['inv-42']);
        expect(adv.draft.metas, [const Meta('channel', 'receipt_ocr')]);
        expect(validateAdvanced(adv.draft), isEmpty);
        expect(balanceOf(adv.draft.postings).isBalanced, isTrue);
      },
    );
  });

  group('mapTallyIrToDraft sentinels and invalid-account defense', () {
    test('__UNCERTAIN__ leaves category null, fills amount/payee/funding, and blocks save via categoryMissing', () {
      final intent = CreateIntent();
      const uncertainIr = TallyTransactionIr(
        date: '2026-12-26',
        flag: '!',
        payee: '7-11',
        narration: '便利店消费',
        postings: [
          TallyPostingIr(
            account: tallyUncertainAccount,
            amount: '88.50',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Assets:WeChat',
            amount: '-88.50',
            currency: 'CNY',
          ),
        ],
        confidence: 'low',
        note: 'Generic convenience store without itemized receipt',
      );

      final result = mapTallyIrToDraft(
        uncertainIr,
        accounts: _ledgerAccounts,
        today: today,
        intent: intent,
      );

      expect(result, isA<TallySimpleFormMapping>());
      final simple = result as TallySimpleFormMapping;
      expect(simple.form.mode, EntryMode.expense);
      expect(simple.form.amount.value, Decimal.parse('88.50'));
      expect(simple.form.funding, 'Assets:WeChat');
      expect(simple.form.category, isNull);
      expect(simple.form.categoryAccount, isNull);
      expect(simple.sentinelNotice, isNotNull);
      expect(simple.sentinelNotice!.kind, TallySentinelKind.uncertain);

      // Existing form validation naturally prevents saving until user picks a category.
      final entryIssues = validateEntry(
        EntryDraft(
          mode: simple.form.mode,
          amount: simple.form.amount.value,
          commodity: simple.form.commodity,
          datetime: today,
          categoryChosen: simple.form.category != null,
          categoryAccount: simple.form.categoryAccount,
          funding: simple.form.funding,
          payee: simple.payee,
          narration: simple.narration,
          tags: simple.form.tags,
        ),
      );
      expect(entryIssues, contains(EntryIssue.categoryMissing));
    });

    test('__PROPOSE_NEW__ preserves suggestedAccount, leaves category null, and suggests open candidates', () {
      const proposeIr = TallyTransactionIr(
        date: '2026-12-26',
        flag: '!',
        payee: '宠物医院',
        narration: '猫疫苗',
        postings: [
          TallyPostingIr(
            account: tallyProposeNewAccount,
            amount: '350',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Assets:Bank:CMB',
            amount: '-350',
            currency: 'CNY',
          ),
        ],
        confidence: 'low',
        suggestedAccount: 'Expenses:Medical:Pets',
      );

      final result = mapTallyIrToDraft(
        proposeIr,
        accounts: _ledgerAccounts,
        today: today,
        intent: CreateIntent(),
      ) as TallySimpleFormMapping;

      expect(result.form.category, isNull);
      expect(result.form.funding, 'Assets:Bank:CMB');
      expect(result.form.amount.value, Decimal.parse('350'));
      expect(result.sentinelNotice, isNotNull);
      expect(result.sentinelNotice!.kind, TallySentinelKind.proposeNew);
      expect(result.sentinelNotice!.suggestedAccount, 'Expenses:Medical:Pets');
      expect(
        result.sentinelNotice!.candidateAccounts.map((a) => a.name),
        contains('Expenses:Medical:Dental'),
      );
    });

    test('never writes hallucinated or closed accounts into EntryForm or AdvancedDraft', () {
      const closedAndHallucinated = TallyTransactionIr(
        date: '2026-12-26',
        flag: '*',
        payee: 'Mystery',
        postings: [
          TallyPostingIr(
            account: 'Expenses:ClosedCat',
            amount: '50',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Expenses:DoesNotExist',
            amount: '50',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Assets:WeChat',
            amount: '-100',
            currency: 'CNY',
          ),
        ],
        confidence: 'high',
      );

      final result = mapTallyIrToDraft(
        closedAndHallucinated,
        accounts: _ledgerAccounts,
        today: today,
        intent: CreateIntent(),
      ) as TallyAdvancedDraftMapping;

      expect(result.draft.postings[0].account, isNull);
      expect(result.draft.postings[1].account, isNull);
      expect(result.draft.postings[2].account, 'Assets:WeChat');
      expect(result.sentinelNotice, isNotNull);
      expect(
        result.sentinelNotice!.kind,
        TallySentinelKind.invalidAccountStripped,
      );
      expect(result.sentinelNotice!.strippedAccounts, [
        'Expenses:ClosedCat',
        'Expenses:DoesNotExist',
      ]);
      expect(
        validateAdvanced(result.draft),
        contains(AdvancedIssue.accountMissing),
      );
    });

    test('strips reserved idempotency-key metadata so CreateIntent.create sends intent.key on retries', () async {
      // Case 1: Only reserved idempotency-key in meta -> stripped, still sends intent.key twice.
      final intent1 = CreateIntent();
      const irOnlyReserved = TallyTransactionIr(
        date: '2026-12-26',
        flag: '*',
        payee: '瑞幸咖啡',
        narration: '美式',
        postings: [
          TallyPostingIr(
            account: 'Expenses:Food:Coffee',
            amount: '15',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Assets:WeChat',
            amount: '-15',
            currency: 'CNY',
          ),
        ],
        meta: {Idempotency.metaKey: 'test'},
        confidence: 'high',
      );
      final mapped1 = mapTallyIrToDraft(
        irOnlyReserved,
        accounts: _ledgerAccounts,
        today: today,
        intent: intent1,
      );
      final CreateTransactionRequest req1;
      if (mapped1 is TallySimpleFormMapping) {
        req1 = buildTransactionRequest(
          EntryDraft(
            mode: mapped1.form.mode,
            amount: mapped1.form.amount.value,
            commodity: mapped1.form.commodity,
            datetime: mapped1.form.date ?? today,
            categoryChosen: mapped1.form.category != null,
            categoryAccount: mapped1.form.categoryAccount,
            funding: mapped1.form.funding,
            payee: mapped1.payee,
            narration: mapped1.narration,
            tags: mapped1.form.tags,
          ),
        );
      } else {
        req1 = buildAdvancedRequest(
          (mapped1 as TallyAdvancedDraftMapping).draft,
          now: today,
        );
      }
      expect(req1.metas.any((m) => m.key == Idempotency.metaKey), isFalse);
      final server1 = _FakeIdempotentServer();
      final first = await mapped1.intent.create(server1.repository, req1);
      final second = await mapped1.intent.create(server1.repository, req1);
      expect(first.written.replayed, isFalse);
      expect(second.written.replayed, isTrue);
      expect(server1.written, hasLength(1));
      expect(server1.seenKeys, [intent1.key, intent1.key]);

      // Case 2: Reserved key alongside normal meta -> strips reserved key, preserves normal meta.
      final intent2 = CreateIntent();
      const irMixedMeta = TallyTransactionIr(
        date: '2026-12-26',
        flag: '*',
        payee: '瑞幸咖啡',
        narration: '美式',
        postings: [
          TallyPostingIr(
            account: 'Expenses:Food:Coffee',
            amount: '15',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Assets:WeChat',
            amount: '-15',
            currency: 'CNY',
          ),
        ],
        meta: {' idempotency-key ': 'spoof', 'channel': 'receipt_ocr'},
        confidence: 'high',
      );
      final mapped2 = mapTallyIrToDraft(
        irMixedMeta,
        accounts: _ledgerAccounts,
        today: today,
        intent: intent2,
      ) as TallyAdvancedDraftMapping;
      expect(mapped2.draft.metas, [const Meta('channel', 'receipt_ocr')]);
      final req2 = buildAdvancedRequest(mapped2.draft, now: today);
      final server2 = _FakeIdempotentServer();
      await mapped2.intent.create(server2.repository, req2);
      await mapped2.intent.create(server2.repository, req2);
      expect(server2.written, hasLength(1));
      expect(server2.seenKeys, [intent2.key, intent2.key]);
    });

    test('unresolved funding leg (sentinel or closed) routes to AdvancedDraft instead of silent resolveFunding fallback', () {
      final openNames = [
        for (final a in _ledgerAccounts)
          if (a.isOpen) a.name,
      ];
      bool isOpen(String name) => openNames.contains(name);
      final historyIndex = SuggestionIndex.build([
        HistoryEntry(
          datetime: DateTime(2026, 12, 20),
          payee: '瑞幸咖啡',
          postings: [
            HistoryPosting('Expenses:Food:Coffee', Decimal.parse('16'), 'CNY'),
            HistoryPosting('Assets:WeChat', Decimal.parse('-16'), 'CNY'),
          ],
        ),
      ]);

      // Confirm that an EntryForm with funding == null would silently resolve
      // to a default account both with and without history.
      const formWithNullFunding = EntryForm(
        mode: EntryMode.expense,
        category: 'Expenses:Food',
        subcategory: 'Expenses:Food:Coffee',
        funding: null,
      );
      expect(
        resolveFunding(
          formWithNullFunding,
          isOpen: isOpen,
          index: SuggestionIndex.empty,
          openAccounts: openNames,
        ),
        isNotNull,
      );
      expect(
        resolveFunding(
          formWithNullFunding,
          isOpen: isOpen,
          index: historyIndex,
          openAccounts: openNames,
        ),
        'Assets:WeChat',
      );

      // Therefore, any unresolved funding leg (sentinel or closed) MUST route
      // to AdvancedDraft with account == null so accountMissing blocks saving.
      for (final badFunding in [
        tallyUncertainAccount,
        tallyProposeNewAccount,
        'Assets:ClosedBank',
        'Assets:NonExistent',
      ]) {
        final ir = TallyTransactionIr(
          date: '2026-12-26',
          flag: '!',
          payee: 'Cafe',
          postings: [
            const TallyPostingIr(
              account: 'Expenses:Food:Coffee',
              amount: '10',
              currency: 'CNY',
            ),
            TallyPostingIr(account: badFunding, amount: '-10', currency: 'CNY'),
          ],
          confidence: 'low',
          suggestedAccount: badFunding == tallyProposeNewAccount
              ? 'Assets:Cash:Wallet'
              : null,
        );
        final mapped = mapTallyIrToDraft(
          ir,
          accounts: _ledgerAccounts,
          today: today,
          intent: CreateIntent(),
        );
        expect(
          mapped,
          isA<TallyAdvancedDraftMapping>(),
          reason:
              'Unresolved funding $badFunding must not silently fall back via EntryForm',
        );
        final adv = mapped as TallyAdvancedDraftMapping;
        expect(adv.draft.postings[0].account, 'Expenses:Food:Coffee');
        expect(adv.draft.postings[1].account, isNull);
        expect(
          validateAdvanced(adv.draft),
          contains(AdvancedIssue.accountMissing),
        );
        expect(adv.sentinelNotice, isNotNull);
      }
    });

    test('preserves flag="!" for non-sentinel transactions via AdvancedDraft round-trip', () {
      final intent = CreateIntent();
      const flaggedIr = TallyTransactionIr(
        date: '2026-12-26',
        flag: '!',
        payee: 'Market',
        narration: 'Check receipt',
        postings: [
          TallyPostingIr(
            account: 'Expenses:Food:Dining',
            amount: '50',
            currency: 'CNY',
          ),
          TallyPostingIr(
            account: 'Assets:WeChat',
            amount: '-50',
            currency: 'CNY',
          ),
        ],
        confidence: 'medium',
      );

      final result = mapTallyIrToDraft(
        flaggedIr,
        accounts: _ledgerAccounts,
        today: today,
        intent: intent,
      );
      expect(result, isA<TallyAdvancedDraftMapping>());
      final adv = result as TallyAdvancedDraftMapping;
      expect(adv.draft.flag, TransactionFlag.pending);
      expect(adv.sentinelNotice?.kind, TallySentinelKind.flaggedForReview);

      final request = buildAdvancedRequest(adv.draft, now: today);
      expect(request.flag, TransactionFlag.pending);
    });
  });

  group('FakeTallyBackend and end-to-end contract pipeline', () {
    test('warms up KV prefix, streams tokens, validates Gates 1-4, and maps to EntryForm', () async {
      const modelJson =
          '{"date": "2026-12-26", "time": null, "flag": "*", "payee": "瑞幸咖啡", '
          '"narration": "生椰拿铁", "postings": ['
          '{"account": "Expenses:Food:Coffee", "amount": "16.50", "currency": "CNY"}, '
          '{"account": "Assets:WeChat", "amount": "-16.50", "currency": "CNY"}], '
          '"tags": ["coffee"], "links": [], "meta": {}, "confidence": "high", '
          '"suggested_account": null, "note": null}';

      final backend = FakeTallyBackend(
        queuedResponses: const [modelJson],
        tokenChunkSize: 32,
      );
      final streamed = <String>[];
      final intent = CreateIntent();

      final outcome = await runTallyContractPipeline(
        backend: backend,
        rawText: '微信买瑞幸生椰拿铁 16.5',
        accounts: _ledgerAccounts,
        today: today,
        intent: intent,
        defaultCurrency: 'CNY',
        defaultFundingAccount: 'Assets:Bank:CMB',
        history: [
          HistoryEntry(
            datetime: DateTime(2026, 12, 20),
            payee: '瑞幸咖啡',
            narration: '生椰拿铁',
            postings: [
              HistoryPosting(
                'Expenses:Food:Coffee',
                Decimal.parse('16.50'),
                'CNY',
              ),
              HistoryPosting('Assets:WeChat', Decimal.parse('-16.50'), 'CNY'),
            ],
          ),
        ],
        onToken: streamed.add,
      );

      expect(outcome.isCancelled, isFalse);
      expect(
        outcome.validation.valid,
        isTrue,
        reason: outcome.validation.formatFeedback(),
      );
      expect(outcome.prepared.resolvedSourceAccount, 'Assets:WeChat');
      expect(backend.warmUpCount, 1);
      expect(
        backend.lastWarmedPrefixHash,
        outcome.prepared.prompt.systemPrefixHash,
      );
      expect(outcome.response.prefixCacheHit, isTrue);
      expect(streamed.join(), modelJson);
      expect(outcome.mapping, isA<TallySimpleFormMapping>());

      await backend.clearKvCache();
      expect(backend.lastWarmedPrefix, isNull);
      await backend.unload();
      expect(backend.status, TallyBackendStatus.unloaded);
    });

    test('supports cooperative cancellation via FakeTallyBackend', () async {
      final backend = FakeTallyBackend(
        queuedResponses: const ['{"date": "2026-12-26", "payee": "Slow"}'],
        tokenChunkSize: 4,
        perTokenDelay: const Duration(milliseconds: 5),
      );
      final outcome = await runTallyContractPipeline(
        backend: backend,
        rawText: '咖啡 20',
        accounts: _ledgerAccounts,
        today: today,
        intent: CreateIntent(),
        defaultCurrency: 'CNY',
        onToken: (_) {
          backend.cancel();
        },
      );
      expect(outcome.isCancelled, isTrue);
      expect(outcome.hasDraft, isFalse);
    });

    test('async unload during in-flight infer keeps backend unloaded and invalidates stale completion', () async {
      final completer = Completer<String>();
      final backend = FakeTallyBackend(handler: (_) => completer.future);

      final futureOutcome = runTallyContractPipeline(
        backend: backend,
        rawText: '微信买咖啡 20',
        accounts: _ledgerAccounts,
        today: today,
        intent: CreateIntent(),
        defaultCurrency: 'CNY',
      );

      // Let warmUp + infer reach the awaited handler.
      await Future<void>.delayed(Duration.zero);
      expect(backend.status, TallyBackendStatus.busy);

      await backend.unload();
      expect(backend.status, TallyBackendStatus.unloaded);

      completer.complete(
        '{"date": "2026-12-26", "time": null, "flag": "*", "payee": "Cafe", '
        '"narration": "", "postings": ['
        '{"account": "Expenses:Food:Coffee", "amount": "20", "currency": "CNY"}, '
        '{"account": "Assets:WeChat", "amount": "-20", "currency": "CNY"}], '
        '"tags": [], "links": [], "meta": {}, "confidence": "high", '
        '"suggested_account": null, "note": null}',
      );

      final outcome = await futureOutcome;
      expect(outcome.isCancelled, isTrue);
      expect(outcome.hasDraft, isFalse);
      expect(backend.status, TallyBackendStatus.unloaded);
    });

    test('per-request cancellation and busy status stay accurate across both A-first and B-first completion orders', () async {
      final req = TallyInferenceRequest(
        prompt: buildTallyChatMlPrompt(systemPrompt: 'sys', userPrompt: 'usr'),
      );

      // Order 1: A cancelled, B starts, A finishes first while B is still pending ->
      // backend must stay busy until B completes.
      final a1 = Completer<String>();
      final b1 = Completer<String>();
      var call1 = 0;
      final backend1 = FakeTallyBackend(
        handler: (_) => (++call1 == 1) ? a1.future : b1.future,
      );

      final fa1 = backend1.infer(req);
      expect(backend1.status, TallyBackendStatus.busy);
      await backend1.cancel();

      final fb1 = backend1.infer(req);
      a1.complete('{"ok": "A"}');
      final ra1 = await fa1;
      expect(ra1.cancelled, isTrue);
      // B is still pending, so backend must remain busy.
      expect(backend1.status, TallyBackendStatus.busy);

      b1.complete('{"ok": "B"}');
      final rb1 = await fb1;
      expect(rb1.cancelled, isFalse);
      expect(rb1.rawOutput, '{"ok": "B"}');
      expect(backend1.status, TallyBackendStatus.ready);

      // Order 2: A and B overlap, B finishes first while A is still pending ->
      // backend stays busy and a subsequent cancel() still cancels A.
      final a2 = Completer<String>();
      final b2 = Completer<String>();
      var call2 = 0;
      final backend2 = FakeTallyBackend(
        handler: (_) => (++call2 == 1) ? a2.future : b2.future,
      );

      final fa2 = backend2.infer(req);
      final fb2 = backend2.infer(req);
      expect(backend2.status, TallyBackendStatus.busy);

      b2.complete('{"ok": "B2"}');
      final rb2 = await fb2;
      expect(rb2.cancelled, isFalse);
      expect(rb2.rawOutput, '{"ok": "B2"}');
      // A is still pending, so backend remains busy and cancel() still reaches A.
      expect(backend2.status, TallyBackendStatus.busy);

      await backend2.cancel();
      a2.complete('{"ok": "A2"}');
      final ra2 = await fa2;
      expect(ra2.cancelled, isTrue);
      expect(backend2.status, TallyBackendStatus.ready);
    });
  });
}
