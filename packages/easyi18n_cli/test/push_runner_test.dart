import 'package:easyi18n_cli/src/api_client.dart';
import 'package:easyi18n_cli/src/exceptions.dart';
import 'package:easyi18n_cli/src/push_runner.dart';
import 'package:test/test.dart';

void main() {
  const runner = PushRunner();
  final units = List.generate(1001, (i) => TranslateUnit(
    source: 'source $i', ctx: 'context $i', previousSource: 'old $i',
    previousCtx: 'previous $i',
  ));

  test('continuation skips accepted units and keeps manifest indices', () async {
    final client = _Client((_) => _result());
    addTearDown(client.close);
    final before = <int>[];
    final after = <int>[];
    await runner.run(client, 'project', units, ['fr'], dryRun: false,
      startBatch: 1,
      beforeSend: (index) { before.add(index); return {}; },
      afterSend: (index, _) => after.add(index));
    expect(client.batches.map((b) => b.length), [500, 1]);
    expect(client.batches.expand((b) => b), orderedEquals(units.skip(500)),
      reason: 'accepted units must not leave again');
    expect(before, [1, 2], reason: 'identity uses the absolute manifest index');
    expect(after, [1, 2], reason: 'response uses the absolute manifest index');
  });

  test('batches preserve payloads and aggregate mixed server results', () async {
    final client = _Client((index) => TranslateResult(
      trackingToken: index == 1 ? null : 'job_$index',
      estimatedCredits: (index + 1) * 10, balance: 1000 - index,
      availableCredits: 40 - index, accepted: true,
      wouldExceedKeyCap: index == 1, skippedGated: index + 1,
      skippedDisabled: 2 * index,
      units: [TranslateUnitResult(outcome: 'matched', key: 'key_$index',
        pending: index == 1 ? [] : ['fr', 'de'], exhausted: ['de'],
        budgetExhausted: index == 2 ? ['de'] : [])],
    ));
    addTearDown(client.close);
    final result = await runner.run(client, 'project', units, ['fr', 'de'],
      dryRun: true, maxCreditsMc: 1);
    expect(client.batches.map((b) => b.length), [500, 500, 1]);
    expect(client.batches.expand((b) => b), orderedEquals(units));
    expect(client.languages, everyElement(['fr', 'de']));
    expect(client.projects, everyElement('project'));
    expect(client.dryRuns, [true, true, true]);
    expect(result.estimatedCredits, 60);
    expect(result.balance, 998);
    expect(result.spendable, 38);
    expect(result.affordable, isFalse);
    expect(result.unitsNeedingTranslation, 2);
    expect(result.trackingTokens, ['job_0', 'job_2']);
    expect(result.wouldExceedKeyCap, isTrue);
    expect(result.skippedGated, 6);
    expect(result.skippedDisabled, 6);
    expect(result.exhaustedPairs.map((p) => p.toString()),
      ['key_0 [de]', 'key_1 [de]', 'key_2 [de]']);
    // Pairs, not units: key_0 and key_2 each hold two pending langs (#1823).
    expect(result.pendingPairs, 4);
    expect(result.budgetExhaustedPairs.map((p) => p.toString()),
      ['key_2 [de]']);
  });

  for (final budget in [19, 20]) {
    test('real push budget $budget checks cumulative cost after each batch', () async {
      final client = _Client((_) => _result());
      addTearDown(client.close);
      final future = runner.run(client, 'project', units, [],
        dryRun: false, maxCreditsMc: budget);
      await expectLater(future, throwsA(isA<CliException>().having(
        (e) => e.message, 'message', contains('completed batches, exceeding'))));
      expect(client.batches.map((b) => b.length),
        budget == 19 ? [500, 500] : [500, 500, 1]);
      expect(client.dryRuns, everyElement(false));
      expect(client.languages, everyElement(isNull));
    });
  }

  test('last batch can restore legacy balance fallback; equality is affordable', () async {
    final client = _Client((i) => _result(available: i == 0 ? 1 : null));
    addTearDown(client.close);
    final result = await runner.run(client, 'project', units.take(501).toList(),
      [], dryRun: false, maxCreditsMc: 20);
    expect(result.availableCredits, isNull);
    expect(result.spendable, 20);
    expect(result.estimatedCredits, 20);
    expect(result.affordable, isTrue);
    expect(client.batches.map((b) => b.length), [500, 1]);
  });

  test('a failed batch stops the remaining requests and preserves the error', () async {
    final error = StateError('failed second batch');
    final client = _Client((i) => i == 1 ? throw error : _result());
    addTearDown(client.close);
    await expectLater(runner.run(client, 'project', units, [], dryRun: false),
      throwsA(same(error)));
    expect(client.batches.map((b) => b.length), [500, 500]);
  });

  // #3093: a dry run registers nothing, so the server judges each batch
  // against the same live keys. The push passes the cap when the distinct
  // keys all its batches create do.
  group('the key cap across batches', () {
    List<String> tokens(int from, int to) => [for (var i = from; i < to; i++) 't$i'];
    TranslateResult dryRun(List<String> created,
        {int? limit = 2000, int? live = 1700, bool over = false,
        List<String> matched = const []}) =>
      TranslateResult(
        trackingToken: null, estimatedCredits: 0, balance: 0,
        availableCredits: 0, accepted: !over, wouldExceedKeyCap: over,
        keyLimit: limit, liveKeys: live,
        units: [
          for (final t in created) TranslateUnitResult(outcome: 'created', token: t),
          for (final t in matched) TranslateUnitResult(outcome: 'matched', token: t),
        ],
      );
    Future<PushResult> preview(TranslateResult Function(int) batch) async {
      final client = _Client(batch);
      addTearDown(client.close);
      return runner.run(client, 'project', units, [], dryRun: true);
    }

    test('batches that each fit but not together pass the cap', () async {
      // 1 700 live + 300 + 1 = 2 001.
      final result = await preview((i) => dryRun(switch (i) {
        0 => tokens(0, 300), 1 => [], _ => tokens(300, 301),
      }));
      expect(result.wouldExceedKeyCap, isTrue);
    });

    test('a token in two batches is one key', () async {
      // 300 keys sent twice: 1 700 + 300 = 2 000, exactly the limit.
      final result = await preview((i) => dryRun(i == 2 ? [] : tokens(0, 300)));
      expect(result.wouldExceedKeyCap, isFalse);
    });

    test('a push that creates no key never passes the cap by the sum', () async {
      final result =
          await preview((_) => dryRun([], live: 2100, matched: tokens(0, 300)));
      expect(result.wouldExceedKeyCap, isFalse);
    });

    test('a batch that could not count keeps the live keys of the others', () async {
      // 1 700 live + 300 + 1 = 2 001; the last two batches could not count.
      final result = await preview((i) => switch (i) {
        0 => dryRun(tokens(0, 300)),
        1 => dryRun([], live: null),
        _ => dryRun(tokens(300, 301), live: null),
      });
      expect(result.wouldExceedKeyCap, isTrue);
    });

    for (final (label, limit, live) in [
      ('a server without the fields', null, null),
      ('a plan without a limit', null, 5000),
      ('keys that could not be counted', 2000, null),
    ]) {
      test('$label keeps the flag of each batch', () async {
        final sum = await preview((i) =>
            dryRun(tokens(i * 1000, i * 1000 + 900), limit: limit, live: live));
        expect(sum.wouldExceedKeyCap, isFalse);
        final flagged = await preview((i) => dryRun([],
            limit: limit, live: live, over: i == 1));
        expect(flagged.wouldExceedKeyCap, isTrue);
      });
    }
  });
}

TranslateResult _result({int? available}) => TranslateResult(
  trackingToken: null, estimatedCredits: 10, balance: 20,
  availableCredits: available, accepted: true, wouldExceedKeyCap: false,
  units: [],
);

class _Client extends TranslationsApiClient {
  _Client(this.response) : super(baseUrl: 'http://localhost', token: 'test');
  final TranslateResult Function(int) response;
  final batches = <List<TranslateUnit>>[];
  final languages = <List<String>?>[];
  final projects = <String>[];
  final dryRuns = <bool>[];

  @override
  Future<TranslateResult> translate({required String projectId,
    required List<TranslateUnit> units, List<String>? langs,
    bool dryRun = false, Map<String, Object?> identity = const {}}) async {
    batches.add(units);
    languages.add(langs);
    projects.add(projectId);
    dryRuns.add(dryRun);
    return response(batches.length - 1);
  }
}
