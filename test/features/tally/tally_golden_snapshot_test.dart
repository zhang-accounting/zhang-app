import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zhang_app/features/tally/tally.dart';

void main() {
  final rawJson = File('test/fixtures/tally/golden_snapshots_v1.json')
      .readAsStringSync();
  final bundle = jsonDecode(rawJson) as Map<String, Object?>;
  final cases = (bundle['cases'] as List<Object?>).cast<Map<String, Object?>>();

  test('golden fixture bundle contains exactly 20 representative cases', () {
    expect(bundle['version'], 1);
    expect(cases, hasLength(20));
  });

  group('byte-exact golden snapshot alignment', () {
    for (final testCase in cases) {
      final id = testCase['id'] as String;
      final description = testCase['description'] as String;

      test('$id: $description', () {
        final input = (testCase['input'] as Map).cast<String, Object?>();
        final expected = (testCase['expected'] as Map).cast<String, Object?>();

        final activeAccounts = (input['active_accounts'] as List)
            .cast<String>();
        final rawNotes = input['account_notes'] as Map?;
        final accountNotes = rawNotes?.map((k, v) => MapEntry('$k', '$v'));
        final defaultCurrency = input['default_currency'] as String?;
        final activeCurrencies = (input['active_currencies'] as List?)
            ?.cast<String>();
        final rawText = input['raw_text'] as String;
        final channel = TallyChannel.fromWire(input['channel'] as String?);
        final referenceDate = input['reference_date'] as String?;
        final sourceAccount = input['source_account'] as String?;
        final rawPrior = input['l0_prior'] as Map?;
        final l0Prior = rawPrior?.map(
          (k, v) => MapEntry('$k', (v as num).toDouble()),
        );
        final enableThinking = input['enable_thinking'] as bool? ?? false;

        final rawFewShot =
            (input['few_shot_entries'] as List?)
                ?.cast<Map<String, Object?>>() ??
            const <Map<String, Object?>>[];
        final fewShotMatches = [
          for (final item in rawFewShot)
            TallyFewShotMatch(
              entry: TallyFewShotExample(
                entryId: item['entry_id'] as String,
                date: item['date'] as String,
                rawText: item['raw_text'] as String,
                payee: item['payee'] as String,
                narration: item['narration'] as String? ?? '',
                sourceAccount: item['source_account'] as String? ?? '',
                amount: item['amount'] as String? ?? '',
                currency: item['currency'] as String? ?? '',
                targetAccounts:
                    (item['target_accounts'] as List?)?.cast<String>() ??
                    const [],
                irDict: (item['ir_dict'] as Map?)?.cast<String, Object?>(),
              ),
              score: (item['score'] as num?)?.toDouble() ?? 0.9,
            ),
        ];

        final systemPrompt = buildTallySystemPrompt(
          activeAccounts,
          accountNotes: accountNotes,
          defaultCurrency: defaultCurrency,
        );
        final userPrompt = buildTallyUserPrompt(
          rawText,
          channel: channel,
          referenceDate: referenceDate,
          sourceAccount: sourceAccount,
          l0Prior: l0Prior,
          fewShotMatches: fewShotMatches,
        );
        final chatMl = buildTallyChatMlPrompt(
          systemPrompt: systemPrompt,
          userPrompt: userPrompt,
          enableThinking: enableThinking,
        );
        final gbnf = compileTallyGbnf(
          activeAccounts,
          activeCurrencies: activeCurrencies,
          includeSentinels: true,
        );

        // Byte-exact assertions (UTF-8 encoded bytes & strings).
        expect(
          utf8.encode(systemPrompt),
          utf8.encode(expected['system_prompt'] as String),
          reason: 'system_prompt bytes diverged for $id',
        );
        expect(
          utf8.encode(userPrompt),
          utf8.encode(expected['user_prompt'] as String),
          reason: 'user_prompt bytes diverged for $id',
        );
        expect(
          utf8.encode(chatMl.systemPrefix),
          utf8.encode(expected['chatml_system_prefix'] as String),
          reason: 'chatml_system_prefix bytes diverged for $id',
        );
        expect(
          utf8.encode(chatMl.userSuffix),
          utf8.encode(expected['chatml_user_suffix'] as String),
          reason: 'chatml_user_suffix bytes diverged for $id',
        );
        expect(
          utf8.encode(chatMl.fullPrompt),
          utf8.encode(expected['chatml_full'] as String),
          reason: 'chatml_full bytes diverged for $id',
        );
        if (!enableThinking) {
          expect(
            chatMl.userSuffix,
            endsWith('<|im_start|>assistant\n<think>\n\n</think>\n\n'),
          );
        }
        expect(
          utf8.encode(gbnf),
          utf8.encode(expected['gbnf'] as String),
          reason: 'gbnf bytes diverged for $id',
        );

        final check = validateTallyGbnf(gbnf, expectSentinels: true);
        expect(check.valid, isTrue, reason: 'GBNF errors: ${check.errors}');
        expect(check.accountCount, expected['gbnf_account_count']);
        expect(check.ruleCount, expected['gbnf_rule_count']);
      });
    }
  });
}
