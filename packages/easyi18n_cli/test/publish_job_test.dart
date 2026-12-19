import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:easyi18n_cli/src/api_client.dart';
import 'package:easyi18n_cli/src/cli_output.dart';
import 'package:easyi18n_cli/src/commands/push_command.dart';
import 'package:easyi18n_cli/src/exceptions.dart';
import 'package:easyi18n_cli/src/logger.dart';
import 'package:easyi18n_cli/src/publish_runner.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/transcript.dart';

/// `push --publish` on a publish the server runs as a job (#3370, D11): the
/// 202 is not a version, the job's query is read every Retry-After, and the
/// exit code says whether a version exists.
void main() {
  late Directory dir;
  late Transcript transcript;
  late List<http.Request> requests;
  late List<Duration> waits;
  late List<Object> reads;
  late http.Response Function(http.Request) onPost;

  const jobPath = '/v1/projects/proj_abc/publish-jobs/job_1';
  const progressKeys = {
    'phase': 'keys', 'keysRead': 40000, 'keysTotal': 100000,
    'segmentsReused': 0, 'localesDone': 0, 'localesTotal': 2,
  };
  const published = {
    'versionId': '2026.12.14.2', 'keyCount': 100000, 'served': true,
    'localesChanged': ['en', 'hi'], 'segmentsReused': 3, 'bytesNew': 1200,
    'sdkLimitedLocales': [
      {'locale': 'hi', 'bytes': 35774141, 'minSdk': '1.1.0'},
    ],
  };

  http.Response accepted() => http.Response(
        jsonEncode({
          'publishJobId': 'job_1', 'status': 'running',
          'progress': progressKeys,
        }),
        202,
        headers: {'location': jobPath, 'retry-after': '5'},
      );

  http.Response job(String status,
          {Map<String, Object?> progress = progressKeys,
          Map<String, Object?>? result,
          Map<String, Object?>? error,
          String retryAfter = '5'}) =>
      http.Response(
        jsonEncode({
          'publishJobId': 'job_1', 'status': status, 'progress': progress,
          'result': ?result, 'error': ?error,
          'startedAt': '2026-12-14T22:00:00Z', 'snapshotAt': null,
          'finishedAt': null,
        }),
        200,
        headers: {if (status == 'running') 'retry-after': retryAfter},
      );

  setUp(() {
    dir = Directory.systemTemp.createTempSync('publish_job');
    File(p.join(dir.path, 'easyi18n.yaml'))
        .writeAsStringSync('projectId: proj_abc\n');
    File(p.join(dir.path, 'lib', 'app.dart'))
      ..parent.createSync()
      ..writeAsStringSync('void f() {}\n');
    transcript = Transcript();
    requests = [];
    waits = [];
    reads = [];
    onPost = (_) => accepted();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<int?> run({bool json = false}) {
    final output = CliOutput(
        logger: CliLogger(out: transcript.out, err: transcript.err))
      ..json = json;
    final runner = CommandRunner<int>('easyi18n', '')
      ..argParser.addOption('config')
      ..addCommand(PushCommand(
        output: output,
        environment: const {'EASYI18N_TOKEN': 'eik_x'},
        apiClientFactory: ({required baseUrl, required token}) =>
            TranslationsApiClient(
          baseUrl: baseUrl,
          token: token,
          wait: (_) async {},
          httpClient: MockClient((req) async {
            requests.add(req);
            if (req.url.path.endsWith('/meta')) {
              return http.Response('{}', 403);
            }
            if (req.method == 'POST') return onPost(req);
            expect(req.url.path, jobPath);
            final next = reads.removeAt(0);
            if (next is http.Response) return next;
            throw next;
          }),
        ),
        wait: (d) async {
          waits.add(d);
          // Fails a wait that never ends instead of hanging the suite.
          if (waits.length > 500) throw StateError('the wait never ends');
        },
      ));
    return runner.run(
        ['--config', p.join(dir.path, 'easyi18n.yaml'), 'push', '--publish']);
  }

  List<String> lines(String channel) => [
        for (final r in transcript.records)
          if (r.channel == channel) r.line,
      ];
  List<http.Request> posts() =>
      requests.where((r) => r.method == 'POST').toList();

  test('a 202 is not a version: the job is read until it publishes', () async {
    reads = [
      job('running', retryAfter: '0'),
      // Progress goes back when the job resumes its last checkpoint.
      job('running', progress: {...progressKeys, 'keysRead': 20000},
          retryAfter: '600'),
      job('published', result: published),
    ];
    expect(await run(), 0, reason: transcript.records.toString());
    expect(posts(), hasLength(1));
    // Retry-After within 1 s and 60 s: never a busy loop, never a long sleep.
    expect(waits, [
      const Duration(seconds: 5),
      const Duration(seconds: 1),
      const Duration(seconds: 60),
    ]);
    final out = lines('out');
    expect(out, contains(contains('job_1')));
    expect(out.where((l) => l.contains('40000 of 100000')), hasLength(1));
    expect(out, contains(contains('20000 of 100000')));
    expect(out.last, startsWith('Published 2026.12.14.2 (100000 key(s))'));
    expect(lines('err'), contains(allOf(contains('hi'),
        contains('35774141'), contains('1.1.0'))));
  });

  test('a version a restore beat is still a version: warn and exit 0',
      () async {
    reads = [
      job('published', result: {
        ...published, 'served': false, 'reason': 'restored_after_start',
        // Over 128 MiB no SDK names a minimum.
        'sdkLimitedLocales': [{'locale': 'ja', 'bytes': 200000000}],
      }),
    ];
    expect(await run(), 0, reason: transcript.records.toString());
    expect(lines('err'), contains(allOf(contains('served: false'),
        contains('restored_after_start'))));
    expect(lines('err'), contains(allOf(contains('ja'),
        contains('200000000'), contains('no SDK loads it'))));
    expect(lines('out').last, isNot(contains('Live via delivery')));
  });

  test('a publish that answers 201 at once says nothing of a job', () async {
    onPost = (_) => http.Response(
        jsonEncode({'versionId': '2026.12.14.1', 'keyCount': 3}), 201);
    expect(await run(), 0);
    expect(lines('out'), everyElement(isNot(contains('job'))));
    expect(lines('out').last, contains('Live via delivery'));
    expect(requests.where((r) => r.url.path == jobPath), isEmpty);
  });

  test('a failed job is the 500 of the query, with its correlation id',
      () async {
    reads = [
      job('failed', error: {
        'error': 'internal', 'message': 'internal error',
        'correlationId': 'abc123',
      }),
    ];
    await expectLater(run(), throwsA(isA<ApiException>()
        .having((e) => e.statusCode, 'statusCode', 500)
        .having((e) => e.code, 'code', 'internal')
        .having((e) => e.message, 'message', contains('abc123'))));
  });

  test('a refused job is the 409 it stores, read as the POST would be',
      () async {
    reads = [
      job('refused', error: {
        'error': 'export_collision', 'message': 'two keys collapse',
        'collisions': <Object>[],
      }),
    ];
    await expectLater(run(), throwsA(isA<ApiException>()
        .having((e) => e.statusCode, 'statusCode', 409)
        .having((e) => e.code, 'code', 'export_collision')
        .having((e) => e.message, 'message', contains('Rename one'))));
  });

  test('a query that ended with neither version nor error is not waited on',
      () async {
    reads = [job('failed')];
    await expectLater(run(), throwsA(isA<CliException>().having(
        (e) => e.message, 'message', contains('no version and no error'))));
    expect(requests.where((r) => r.url.path == jobPath), hasLength(1));
  });

  test('a 202 that names no valid job id is not read', () async {
    onPost = (_) => http.Response(
        jsonEncode({'publishJobId': '../versions', 'status': 'running'}), 202);
    await expectLater(run(), throwsA(isA<CliException>()
        .having((e) => e.code, 'code', 'invalid_argument')));
    expect(requests.where((r) =>
        r.method == 'GET' && !r.url.path.endsWith('/meta')), isEmpty);
  });

  test('a query lost on the wire is read again, never posted again',
      () async {
    final lost = http.ClientException('connection reset');
    reads = [lost, lost, lost, job('published', result: published)];
    expect(await run(), 0, reason: transcript.records.toString());
    expect(posts(), hasLength(1));
    expect(requests.where((r) => r.method == 'GET' &&
        r.url.path == jobPath), hasLength(4));
  });

  test('a busy query is read again on the next turn', () async {
    final busy = http.Response('{"error":"unavailable"}', 503);
    reads = [busy, busy, busy, job('published', result: published)];
    expect(await run(), 0, reason: transcript.records.toString());
    expect(posts(), hasLength(1));
  });

  test('a query the server refuses ends the wait with its error', () async {
    reads = [http.Response('{"error":"not_found","message":"no job"}', 404)];
    await expectLater(run(), throwsA(isA<ApiException>()
        .having((e) => e.statusCode, 'statusCode', 404)
        .having((e) => e.message, 'message',
            contains('no publish job of this project'))));
  });

  test('--json: one record with the job fields, no progress lines', () async {
    reads = [job('running'), job('published', result: published)];
    expect(await run(json: true), 0, reason: transcript.records.toString());
    final out = lines('out');
    expect(out, hasLength(1));
    final record = jsonDecode(out.single) as Map<String, Object?>;
    expect(record['published'], {
      'version_id': '2026.12.14.2',
      'key_count': 100000,
      'unchanged': false,
      'refused': {'icu': [], 'icu_total': 0, 'markup': [], 'markup_total': 0},
      'publish_job_id': 'job_1',
      'served': true,
      'reason': null,
      'locales_changed': ['en', 'hi'],
      'segments_reused': 3,
      'bytes_new': 1200,
      'sdk_limited_locales': [
        {'locale': 'hi', 'bytes': 35774141, 'min_sdk': '1.1.0'},
      ],
    });
  });

  test('a publish that answers 201 at once keeps its record, with null job '
      'fields', () async {
    onPost = (_) => http.Response(
        jsonEncode({'versionId': '2026.12.14.1', 'keyCount': 3}), 201);
    expect(await run(json: true), 0);
    final record = jsonDecode(lines('out').single) as Map<String, Object?>;
    final block = record['published']! as Map<String, Object?>;
    expect(block['version_id'], '2026.12.14.1');
    for (final field in ['publish_job_id', 'served', 'reason',
        'locales_changed', 'segments_reused', 'bytes_new',
        'sdk_limited_locales']) {
      expect(block, containsPair(field, isNull));
    }
    expect(requests.where((r) => r.method == 'GET' &&
        r.url.path.contains('publish-jobs')), isEmpty);
  });

  test('every publish carries one Idempotency-Key, the same on a replay',
      () async {
    var answered = 0;
    onPost = (_) => answered++ == 0
        ? http.Response('{"error":"contended"}', 503)
        : http.Response(
            jsonEncode({'versionId': '2026.12.14.1', 'keyCount': 3}), 201);
    expect(await run(), 0);
    final keys = [for (final r in posts()) r.headers['idempotency-key']];
    expect(keys, hasLength(2));
    expect(keys.first, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(keys.last, keys.first);
  });

  test('a POST whose answer is lost is not sent again', () async {
    onPost = (_) => throw http.ClientException('connection reset');
    await expectLater(run(), throwsA(isA<TransientCliException>()
        .having((e) => e.message, 'message',
            contains('may have started'))));
    expect(posts(), hasLength(1));
  });

  group('the wait has an end', () {
    late TranslationsApiClient api;
    late CliLogger logger;
    final start = DateTime.utc(2026, 12, 14, 22);
    late DateTime now;
    late List<DateTime> readAt;
    setUp(() {
      now = start;
      readAt = [];
      logger = CliLogger(out: transcript.out, err: transcript.err);
      api = TranslationsApiClient(
        baseUrl: 'https://api.easyi18n.com',
        token: 'eik_x',
        wait: (_) async {},
        httpClient: MockClient((req) async {
          requests.add(req);
          readAt.add(now);
          if (reads.isNotEmpty) return reads.removeAt(0) as http.Response;
          // A wait that never ends fails on a version instead of hanging.
          return requests.length > 400
              ? job('published', result: published)
              : job('running');
        }),
      );
    });
    PublishJob running() => PublishJob(id: 'job_1', status: 'running');
    Matcher pending(int exitCode, Object message) => isA<CliException>()
        .having((e) => e.code, 'code', 'publish_pending')
        .having((e) => e.exitCode, 'exitCode', exitCode)
        .having((e) => e.message, 'message', message);

    test('past 30 minutes it stops, names the job and how to get the version',
        () async {
      await expectLater(
        const PublishRunner().settle(api, 'proj_abc', logger, running(),
            wait: (d) async {
              waits.add(d);
              now = now.add(d);
            },
            now: () => now,
            interrupts: const Stream.empty()),
        throwsA(pending(1, allOf(contains('job_1'), contains('30 minutes'),
            contains('easyi18n pull')))),
      );
      expect(now.difference(start), allOf(
          lessThanOrEqualTo(PublishRunner.publishWait),
          greaterThan(PublishRunner.publishWait - const Duration(seconds: 6))));
      expect(waits.every((d) => d <= const Duration(seconds: 5)), isTrue);
      expect(requests, isNotEmpty);
      expect(requests.every((r) => r.method == 'GET'), isTrue);
      // No read starts once the 30 minutes are over.
      expect(readAt.last.isBefore(start.add(PublishRunner.publishWait)), isTrue,
          reason: '${readAt.last}');
    });

    test('a Ctrl-C ends a wait that has not, and says the job goes on',
        () async {
      final interrupts = StreamController<void>();
      reads = [job('running'), job('running')];
      await expectLater(
        const PublishRunner().settle(api, 'proj_abc', logger, running(),
            wait: (d) {
              if (reads.isNotEmpty) return Future<void>.value();
              interrupts.add(null);
              return Completer<void>().future;
            },
            interrupts: interrupts.stream)
            // Bounded, so a Ctrl-C that does not end the wait fails here.
            .timeout(const Duration(seconds: 2)),
        throwsA(pending(130, allOf(contains('Stopped waiting for publish job '
            'job_1.'), contains('goes on on the server'),
            contains('easyi18n pull')))),
      );
      expect(requests, hasLength(2));
      expect(interrupts.hasListener, isFalse);
      await interrupts.close();
    });

    // A watch that outlives the wait swallows a Ctrl-C during sync's pull.
    test('a wait that ends stops watching Ctrl-C', () async {
      final interrupts = StreamController<void>();
      reads = [job('published', result: published)];
      final outcome = await const PublishRunner().settle(
          api, 'proj_abc', logger, running(),
          wait: (_) async {}, interrupts: interrupts.stream);
      expect(outcome.versionId, '2026.12.14.2');
      expect(interrupts.hasListener, isFalse);
      await interrupts.close();
    });

    // While the watch is on, SIGINT no longer kills the process: a read that
    // hangs must not swallow the Ctrl-C for the rest of the 30 minutes.
    test('a Ctrl-C ends a read that does not answer', () async {
      final interrupts = StreamController<void>();
      final hanging = TranslationsApiClient(
        baseUrl: 'https://api.easyi18n.com',
        token: 'eik_x',
        wait: (_) async {},
        httpClient: MockClient((req) {
          interrupts.add(null);
          return Completer<http.Response>().future;
        }),
      );
      await expectLater(
        const PublishRunner()
            .settle(hanging, 'proj_abc', logger, running(),
                wait: (_) async {}, interrupts: interrupts.stream)
            .timeout(const Duration(seconds: 2)),
        throwsA(pending(130, contains('job_1'))),
      );
      await interrupts.close();
    });

    test('a read that does not answer ends at the deadline, not after',
        () async {
      final hanging = TranslationsApiClient(
        baseUrl: 'https://api.easyi18n.com',
        token: 'eik_x',
        wait: (_) async {},
        httpClient: MockClient((req) => Completer<http.Response>().future),
      );
      // The wait leaves half a second of the 30 minutes for the read.
      await expectLater(
        const PublishRunner()
            .settle(hanging, 'proj_abc', logger, running(),
                wait: (d) async => now = start.add(
                    PublishRunner.publishWait - const Duration(milliseconds: 500)),
                now: () => now,
                interrupts: const Stream.empty())
            .timeout(const Duration(seconds: 5)),
        throwsA(pending(1, contains('job_1'))),
      );
    });
  });
}
