@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';

import 'package:dart_mcp/client.dart';
import 'package:easyi18n_cli/src/api_client.dart';
import 'package:easyi18n_cli/src/logger.dart';
import 'package:easyi18n_cli/src/mcp/deps.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../support/stored_login.dart';
import 'harness.dart';
import 'server_test.dart' show errorOf, project;

void main() {
  late List<http.Request> requests;
  late Map<String, Object?> published;
  late int publishStatus;
  late Map<String, Object?> operation;

  setUp(() {
    requests = [];
    publishStatus = 201;
    published = {'versionId': '2026.09.22.1', 'keyCount': 7};
    operation = {
      'operation_id': 'op_p1',
      'action': 'publish',
      'state': 'pending_approval',
      'scope': <String, Object?>{},
      'authorized_mc': 0,
      'approval_url': 'https://app.easyi18n.com/approve/op_p1',
      'expires_at': '2026-09-22T16:00:00Z',
    };
  });

  Future<http.Response> backend(http.Request req) async {
    requests.add(req);
    if (req.url.path.endsWith('/publish')) {
      return http.Response(jsonEncode(published), publishStatus);
    }
    return http.Response(
        jsonEncode(operation), req.method == 'POST' ? 201 : 200);
  }

  Future<CallToolResult> call(
    String tool,
    Map<String, Object?> arguments, {
    String config = 'projectId: proj_abc\n',
    Map<String, String> environment = const {'EASYI18N_TOKEN': 'eik_test'},
  }) async {
    final fixture = project(config: config, environment: environment,
        httpClient: MockClient(backend));
    addTearDown(() => fixture.dir.deleteSync(recursive: true));
    final harness = await McpHarness.start(fixture.deps);
    addTearDown(harness.shutdown);
    return harness.call(tool, arguments);
  }

  Map<String, Object?> bodyOf(http.Request request) =>
      (jsonDecode(request.body) as Map).cast<String, Object?>();

  http.Request publishRequest() =>
      requests.singleWhere((r) => r.url.path.endsWith('/publish'));

  // Decision 1 of #2579: the MCP that inherits the login publishes as its
  // human. A key in EASYI18N_TOKEN keeps D17, and a server that makes the
  // login ask after all answers 403, which reads as today's remedy.
  group('with the stored login', () {
    test('publish goes without operation_id, as the login', () async {
      final result = await call('publish', {}, environment: loggedInHome());
      expect(result.isError, isNot(true), reason: '${result.structuredContent}');
      expect(publishRequest().headers['authorization'], 'Bearer eip_login');
      expect(bodyOf(publishRequest()), isNot(contains('operationId')));
      expect(requests.where((r) => r.url.path.contains('/operations')), isEmpty);
    });

    test('a key in EASYI18N_TOKEN still needs the operation', () async {
      final result = await call('publish', {},
          environment: loggedInHome(also: {'EASYI18N_TOKEN': 'eik_test'}));
      expect(errorOf(result)['code'], 'authorization_required');
      expect(requests, isEmpty);
    });

    test('a 403 authorization_required is the remedy without an operation',
        () async {
      publishStatus = 403;
      published = {'error': 'authorization_required',
        'message': 'this credential needs an approved operation'};
      final result = await call('publish', {}, environment: loggedInHome());
      expect(errorOf(result)['code'], 'authorization_required');
      expect(errorOf(result)['message'], contains('authorize {action: publish}'));
      expect(errorOf(result)['statusCode'], 403);
      expect(requests.where((r) => r.url.path.contains('/operations')), isEmpty);
    });
  });

  group('the approval is mandatory', () {
    test('publish without operation_id refuses before any request', () async {
      final result = await call('publish', {});
      expect(result.isError, isTrue,
          reason: '${result.content.map((c) => (c as TextContent).text)}');
      expect(errorOf(result)['code'], 'authorization_required');
      expect(requests, isEmpty);
    });

    test('a blank operation_id is not an operation', () async {
      final result = await call('publish', {'operation_id': '  '});
      expect(errorOf(result)['code'], 'authorization_required');
      expect(requests, isEmpty);
    });

    // D4: the token never reaches a host the config points at unless it is ours.
    test('an untrusted base_url is refused before any request', () async {
      final result = await call('publish', {'operation_id': 'op_p1'},
          config: 'projectId: proj_abc\nbaseUrl: https://evil.example\n');
      expect(errorOf(result)['code'], 'untrusted_base_url');
      expect(requests, isEmpty);
    });
  });

  group('the filters the human approved are the filters that travel', () {
    test('a publish sends the operation and the resolved filters', () async {
      final result = await call('publish', {'operation_id': 'op_p1'});
      expect(result.isError, isNot(true));
      expect(bodyOf(publishRequest()), {
        'incompleteMode': 'source',
        'skipIfIdentical': true,
        'require_complete': true,
        'operationId': 'op_p1',
      });
      expect(result.structuredContent, {
        'version_id': '2026.09.22.1',
        'key_count': 7,
        'unchanged': false,
        'refused': {'icu': [], 'icu_total': 0, 'markup': [], 'markup_total': 0},
        'pending_at_publish': 0,
        'incomplete_mode': 'source',
        'publish_job_id': null,
        'served': null,
        'reason': null,
        'locales_changed': null,
        'segments_reused': null,
        'bytes_new': null,
        'sdk_limited_locales': null,
        'next': 'pull',
      });
    });

    test('Mode A leaves an untranslated cell out instead of shipping the '
        'source', () async {
      await call('publish', {'operation_id': 'op_p1'},
          config: 'projectId: proj_abc\nmode: a\n');
      expect(bodyOf(publishRequest())['incompleteMode'], 'skip');
    });

    test('an explicit incomplete_mode wins over the config', () async {
      await call('publish',
          {'operation_id': 'op_p1', 'incomplete_mode': 'skip'});
      expect(bodyOf(publishRequest())['incompleteMode'], 'skip');
    });

    test('approved_only travels and defaults to false', () async {
      await call('publish', {'operation_id': 'op_p1', 'approved_only': true});
      expect(bodyOf(publishRequest())['approvedOnly'], true);
    });

    test('require_complete:false leaves the gate off, and nothing counted '
        'the pending', () async {
      final result = await call(
          'publish', {'operation_id': 'op_p1', 'require_complete': false});
      // Absent, not `false`: the door reads the two the same way, and the
      // shipped CLI publishes without the field.
      expect(bodyOf(publishRequest()).containsKey('require_complete'), isFalse);
      expect(result.structuredContent!['pending_at_publish'], isNull);
    });

    test('skip_if_identical:false asks for a new version either way',
        () async {
      await call(
          'publish', {'operation_id': 'op_p1', 'skip_if_identical': false});
      expect(bodyOf(publishRequest()).containsKey('skipIfIdentical'), isFalse);
    });

    test('an unchanged publish says so instead of claiming a new version',
        () async {
      publishStatus = 200;
      published = {
        'versionId': '2026.09.21.3',
        'keyCount': 7,
        'unchanged': true,
      };
      final result = await call('publish', {'operation_id': 'op_p1'});
      expect(result.structuredContent!['unchanged'], isTrue);
      expect((result.content.single as TextContent).text,
          contains('nothing changed'));
    });

    test('refused cells reach the agent with their totals, not their length',
        () async {
      published = {
        'versionId': '2026.09.22.1',
        'keyCount': 7,
        'icuRejected': ['Hi {n} [fr]: bad plural'],
        'icuRejectedTotal': 63,
        'markupRejected': <String>[],
        'markupRejectedTotal': 0,
      };
      final result = await call('publish', {'operation_id': 'op_p1'});
      expect(result.structuredContent!['refused'], {
        'icu': ['Hi {n} [fr]: bad plural'],
        'icu_total': 63,
        'markup': <String>[],
        'markup_total': 0,
      });
      expect(
          (result.content.single as TextContent).text,
          contains('63 cell(s) refused by the ICU or markup gates '
              '(see refused). Run pull to write the files.'));
    });

    // A publish that did not run as a job carries no job fields, so the
    // warnings a job's version can need are not said.
    test('a version the POST answered is live and says nothing more',
        () async {
      final result = await call('publish', {'operation_id': 'op_p1'});
      expect((result.content.single as TextContent).text,
          'publish: 2026.09.22.1 is live (7 key(s)). Run pull to write the '
          'files.');
      expect(result.structuredContent, allOf(
          containsPair('served', isNull),
          containsPair('sdk_limited_locales', isNull)));
    });
  });

  group('what the door refuses', () {
    test('fill_incomplete carries the counts the agent has to act on',
        () async {
      publishStatus = 409;
      published = {
        'error': 'fill_incomplete',
        'message': 'the publication snapshot is incomplete',
        'pending': 4,
        'exhausted': [
          {'key': 'Hello', 'lang': 'fr'},
        ],
        'exhausted_total': 12,
        'refused': {
          'icu': <String>[],
          'icu_total': 0,
          'markup': <String>[],
          'markup_total': 0,
        },
      };
      final result = await call('publish', {'operation_id': 'op_p1'});
      expect(result.isError, isTrue);
      final error = errorOf(result);
      expect(error['code'], 'fill_incomplete');
      expect(error['pending'], 4);
      expect(error['exhausted'], [
        {'key': 'Hello', 'lang': 'fr'},
      ]);
      expect(error['exhausted_total'], 12);
      expect(error['refused'], isA<Map<Object?, Object?>>());
      // The whole point of naming this refusal: the server's own sentence
      // says the snapshot is incomplete and stops there, which leaves the
      // agent with nothing to do next.
      expect(error['message'], contains('require_complete: false'));
      // The refusal is the answer; it never costs a second call.
      expect(requests, hasLength(1));
    });

    // The 409 of `approved_only` with everything translated and nothing
    // approved (#1835): fill_status already says complete, so a text that
    // sends the agent to poll until it is complete never ends.
    test('pending cells send the agent to fill_status and its next, never '
        'to a poll, and bound the retry', () async {
      publishStatus = 409;
      published = {
        'error': 'fill_incomplete',
        'message': 'the publication snapshot is incomplete',
        'pending': 8,
        'exhausted': <Object?>[],
        'exhausted_total': 0,
        'refused': {
          'icu': <String>[],
          'icu_total': 0,
          'markup': <String>[],
          'markup_total': 0,
        },
      };
      final result = await call(
          'publish', {'operation_id': 'op_p1', 'approved_only': true});
      final text = (result.content.single as TextContent).text;
      expect(text, contains('Call fill_status and follow its next'));
      expect(text, isNot(matches(RegExp(r'\bpoll', caseSensitive: false))));
      expect(text, contains('this refusal comes back, do not publish again'));
      expect(text, contains('Under approved_only a cell also needs'));
      expect(text, isNot(contains('gates')));
      expect(text, isNot(contains('fill attempts')));
      expect(text, contains('require_complete: false'));
    });

    test('refused and exhausted cells are counted from their totals and '
        'handed to the human', () async {
      publishStatus = 409;
      published = {
        'error': 'fill_incomplete',
        'message': 'the publication snapshot is incomplete',
        'pending': 4,
        'exhausted': [
          {'key': 'Hello', 'lang': 'fr'},
        ],
        'exhausted_total': 12,
        'refused': {
          'icu': ['Hi {n} [fr]: bad plural'],
          'icu_total': 3,
          'markup': ['<b>Hi [de]: unclosed'],
          'markup_total': 2,
        },
      };
      final result = await call('publish', {'operation_id': 'op_p1'});
      final text = (result.content.single as TextContent).text;
      expect(text, contains('5 cell(s) were refused by the ICU or markup '
          'gates'));
      expect(text, contains('12 pair(s) used up their fill attempts'));
      expect(text, contains('Call fill_status'));
      expect(text, isNot(contains('approved_only')));
    });

    test('exhausted pairs with nothing pending do not send the agent to '
        'fill_status', () async {
      publishStatus = 409;
      published = {
        'error': 'fill_incomplete',
        'message': 'the publication snapshot is incomplete',
        'pending': 0,
        'exhausted': [
          {'key': 'Hello', 'lang': 'fr'},
        ],
        'exhausted_total': 3,
        'refused': {
          'icu': <String>[],
          'icu_total': 0,
          'markup': <String>[],
          'markup_total': 0,
        },
      };
      final result = await call('publish', {'operation_id': 'op_p1'});
      final text = (result.content.single as TextContent).text;
      expect(text, contains('3 pair(s) used up their fill attempts'));
      expect(text, isNot(contains('fill_status')));
    });

    test('a fill_incomplete without its counts still refuses and leaves the '
        'choice to the human', () async {
      publishStatus = 409;
      published = {
        'error': 'fill_incomplete',
        'message': 'the publication snapshot is incomplete',
        'pending': '8',
        'refused': 'none',
      };
      final result = await call('publish', {'operation_id': 'op_p1'});
      final error = errorOf(result);
      expect(error['code'], 'fill_incomplete');
      expect(error['message'], contains('is incomplete'));
      expect(error['message'], contains('require_complete: false'));
      expect(error['message'], isNot(contains('fill_status')));
    });

    test('scope_changed names the filters this call sent', () async {
      publishStatus = 409;
      published = {'error': 'scope_changed', 'message': 'not the one approved'};
      final result = await call(
          'publish', {'operation_id': 'op_p1', 'approved_only': true});
      final error = errorOf(result);
      expect(error['code'], 'scope_changed');
      expect(error['message'], contains('approved_only true'));
      // A used approval is `operation_not_approved`, named by its own
      // branch; what else reaches this code is an operation of another
      // action, and the sentence must not send the agent to the wrong one.
      expect(error['message'], isNot(contains('already used')));
      expect(error['message'], contains('a different action'));
      expect(requests, hasLength(1));
    });

    test('an expired approval is expired, with the url the human needs',
        () async {
      publishStatus = 409;
      published = {'error': 'operation_not_approved', 'message': 'expired'};
      operation = {...operation, 'state': 'expired'};
      final result = await call('publish', {'operation_id': 'op_p1'});
      final error = errorOf(result);
      expect(error['code'], 'expired');
      expect(error['state'], 'expired');
      expect(error['approval_url'], operation['approval_url']);
    });

    test('a used approval is not a second publish', () async {
      publishStatus = 409;
      published = {'error': 'operation_not_approved', 'message': 'used'};
      operation = {...operation, 'state': 'exhausted'};
      final result = await call('publish', {'operation_id': 'op_p1'});
      final error = errorOf(result);
      expect(error['code'], 'authorization_required');
      expect(error['state'], 'exhausted');
      expect(error['message'], contains('already used'));
    });

    test('an unreadable operation still refuses, without a state it invented',
        () async {
      publishStatus = 403;
      published = {'error': 'authorization_required', 'message': 'no op'};
      operation = {'error': 'operation_not_found'};
      final result = await call('publish', {'operation_id': 'op_p1'});
      final error = errorOf(result);
      expect(error['code'], 'authorization_required');
      expect(error['state'], isNull);
    });

    test('an unknown operation is not approved, without a state it invented',
        () async {
      publishStatus = 404;
      published = {'error': 'operation_not_found', 'message': 'unknown operation'};
      operation = {'error': 'operation_not_found'};
      final result = await call('publish', {'operation_id': 'op_p1'});
      final error = errorOf(result);
      expect(error['code'], 'authorization_required');
      expect(error['state'], isNull);
      expect(error['message'], contains('not approved'));
      expect(requests, hasLength(2));
    });

    test('a refusal this tool does not name keeps its own code', () async {
      publishStatus = 402;
      published = {'error': 'plan_limit', 'message': 'upgrade'};
      final result = await call('publish', {'operation_id': 'op_p1'});
      final error = errorOf(result);
      expect(error['code'], 'plan_limit');
      expect(error['message'], contains('upgrade'));
      expect(requests, hasLength(1));
    });
  });

  group('authorize {action: publish}', () {
    test('mints the scope the publish will send, with no max_credits',
        () async {
      final result = await call('authorize', {'action': 'publish'});
      expect(result.isError, isNot(true));
      final request = requests.single;
      expect(request.url.path, '/v1/operations');
      expect(bodyOf(request), {
        'action': 'publish',
        'scope': {
          'project_id': 'proj_abc',
          'approved_only': false,
          'require_complete': true,
          'incomplete_mode': 'source',
          'expected_pending': 0,
        },
      });
      expect(result.structuredContent!['next'], 'wait');
    });

    test('the scope carries the same filters publish resolves', () async {
      await call('authorize', {'action': 'publish', 'approved_only': true},
          config: 'projectId: proj_abc\nmode: a\n');
      expect((bodyOf(requests.single)['scope']! as Map)['incomplete_mode'],
          'skip');
      expect(
          (bodyOf(requests.single)['scope']! as Map)['approved_only'], isTrue);
    });

    test('max_credits is refused before any request: a publish spends nothing',
        () async {
      final result =
          await call('authorize', {'action': 'publish', 'max_credits': 5});
      expect(errorOf(result)['code'], 'max_credits_not_applicable');
      expect(requests, isEmpty);
    });

    test('an approved publish operation sends the agent to publish, not push',
        () async {
      operation = {...operation, 'state': 'approved'};
      final result =
          await call('authorize', {'operation_id': 'op_p1', 'action': 'publish'});
      expect(result.structuredContent!['next'], 'publish');
      expect((result.content.single as TextContent).text,
          contains('Call publish'));
      expect(requests.single.method, 'GET');
    });
  });

  // D11 of #3370: a tool call stays under the 60 s of the strictest client,
  // and `publish {publish_job_id}` takes up the wait without publishing again.
  group('a publish the server runs as a job', () {
    const jobPath = '/v1/projects/proj_abc/publish-jobs/job_1';
    const progress = {
      'phase': 'bundles', 'keysRead': 100000, 'keysTotal': 100000,
      'segmentsReused': 0, 'localesDone': 1, 'localesTotal': 2,
    };
    late DateTime now;
    late List<Duration> slept;
    late List<http.Response> reads;
    late McpDeps deps;

    http.Response query(String status,
            {Map<String, Object?>? result, Map<String, Object?>? error}) =>
        http.Response(
          jsonEncode({
            'publishJobId': 'job_1', 'status': status, 'progress': progress,
            'result': ?result, 'error': ?error,
          }),
          200,
          headers: {if (status == 'running') 'retry-after': '5'},
        );

    setUp(() {
      now = DateTime.utc(2026, 12, 14, 22);
      slept = [];
      reads = [];
    });

    Future<CallToolResult> callJob(Map<String, Object?> arguments) async {
      final fixture = project(
        httpClient: MockClient((req) async {
          requests.add(req);
          // The 202 answers after the request's own 25 s.
          now = now.add(const Duration(seconds: 25));
          if (req.method == 'POST') {
            return http.Response(
              jsonEncode({
                'publishJobId': 'job_1', 'status': 'running',
                'progress': progress,
              }),
              202,
              headers: {'location': jobPath, 'retry-after': '5'},
            );
          }
          now = now.subtract(const Duration(seconds: 24));
          return reads.isEmpty ? query('running') : reads.removeAt(0);
        }),
        clock: () => now,
        sleep: (d) async {
          slept.add(d);
          now = now.add(d);
          // Fails a wait that never ends instead of hanging the suite.
          if (slept.length > 200) throw StateError('the wait never ends');
        },
      );
      addTearDown(() => fixture.dir.deleteSync(recursive: true));
      deps = fixture.deps;
      final harness = await McpHarness.start(deps);
      addTearDown(harness.shutdown);
      return harness.call('publish', arguments);
    }

    List<http.Request> posts() =>
        requests.where((r) => r.method == 'POST').toList();

    test('a job still running answers publishing before 45 s, not an error',
        () async {
      final started = now;
      final result = await callJob({'operation_id': 'op_p1'});
      expect(result.isError, isNot(isTrue));
      expect(result.structuredContent, {
        'state': 'publishing',
        'publish_job_id': 'job_1',
        'status': 'running',
        'progress': {
          'phase': 'bundles', 'keys_read': 100000, 'keys_total': 100000,
          'segments_reused': 0, 'locales_done': 1, 'locales_total': 2,
        },
        'next': 'publish',
      });
      expect(now.difference(started), lessThanOrEqualTo(
          const Duration(seconds: 45)));
      expect(posts(), hasLength(1));
      expect(posts().single.headers['idempotency-key'], isNotNull);
      expect((result.content.single as TextContent).text,
          contains('publish_job_id'));
    });

    test('publish {publish_job_id} waits without publishing, and with no '
        'operation', () async {
      reads = [
        query('running'),
        query('published', result: {
          'versionId': '2026.12.14.2', 'keyCount': 100000, 'served': true,
          'localesChanged': ['hi'], 'segmentsReused': 0, 'bytesNew': 9,
          'sdkLimitedLocales': [
            {'locale': 'hi', 'bytes': 35774141, 'minSdk': '1.1.0'},
          ],
        }),
      ];
      final result = await callJob({'publish_job_id': 'job_1'});
      expect(result.isError, isNot(isTrue));
      expect(posts(), isEmpty);
      expect(requests.map((r) => r.url.path), everyElement(jobPath));
      expect(result.structuredContent, allOf(
        containsPair('version_id', '2026.12.14.2'),
        containsPair('publish_job_id', 'job_1'),
        containsPair('served', true),
        containsPair('sdk_limited_locales', [
          {'locale': 'hi', 'bytes': 35774141, 'min_sdk': '1.1.0'},
        ]),
        containsPair('next', 'pull'),
        // This call sent no filters, so it claims none.
        containsPair('pending_at_publish', null),
        containsPair('incomplete_mode', null),
      ));
      expect((result.content.single as TextContent).text,
          contains('sdk_limited_locales'));
    });

    test('a read that does not answer ends the call within its 45 s',
        () async {
      final fixture = project(
        httpClient: MockClient((req) {
          requests.add(req);
          return Completer<http.Response>().future;
        }),
        clock: () => now,
        // The call has spent all but half a second of its 45 s.
        sleep: (d) async =>
            now = now.add(const Duration(milliseconds: 44500)),
      );
      addTearDown(() => fixture.dir.deleteSync(recursive: true));
      final harness = await McpHarness.start(fixture.deps);
      addTearDown(harness.shutdown);
      // Five seconds of wall clock where the call has half of one: a read
      // the deadline does not bound answers nothing here.
      final result = await harness
          .call('publish', {'publish_job_id': 'job_1'})
          .timeout(const Duration(seconds: 5),
              onTimeout: () => CallToolResult(content: []));
      expect(result.isError, isTrue, reason: 'no answer within 5 s');
      expect(errorOf(result)['code'], 'publish_read_timeout');
      expect(errorOf(result)['retryable'], isTrue);
      expect(requests, hasLength(1));
    });

    test('a publish_job_id that is not an id sends nothing', () async {
      final result = await callJob({'publish_job_id': '../versions'});
      expect(errorOf(result)['code'], 'invalid_argument');
      expect(requests, isEmpty);
    });

    test('publish {publish_job_id} of a job still running answers publishing '
        'again', () async {
      final result = await callJob({'publish_job_id': 'job_1'});
      expect(result.structuredContent!['state'], 'publishing');
      expect(posts(), isEmpty);
    });

    test('a version a restore beat says so, with its reason', () async {
      reads = [
        query('published', result: {
          'versionId': '2026.12.14.3', 'keyCount': 7, 'served': false,
          'reason': 'restored_after_start',
        }),
      ];
      final result = await callJob({'publish_job_id': 'job_1'});
      expect(result.structuredContent, allOf(
          containsPair('served', false),
          containsPair('reason', 'restored_after_start')));
      final text = (result.content.single as TextContent).text;
      expect(text, contains('not served'));
      expect(text, isNot(contains('is live')));
    });

    test('a failed job is an error that minted no version', () async {
      reads = [
        query('failed', error: {
          'error': 'internal', 'message': 'internal error',
          'correlationId': 'abc123',
        }),
      ];
      final error = errorOf(await callJob({'publish_job_id': 'job_1'}));
      expect(error['code'], 'publish_failed');
      expect(error['message'], allOf(contains('abc123\nPublish again'),
          contains('no version')));
    });

    test('a refused job reads as the refusal the POST would have answered',
        () async {
      reads = [
        query('refused', error: {
          'error': 'fill_incomplete', 'message': 'incomplete',
          'pending': 3, 'exhausted': <Object>[], 'exhausted_total': 0,
          'refused': {'icu_total': 0, 'markup_total': 0},
        }),
      ];
      final error = errorOf(await callJob({'publish_job_id': 'job_1'}));
      expect(error['code'], 'fill_incomplete');
      expect(error['pending'], 3);
    });

    test('a job of another project is the 404 of the query', () async {
      reads = [
        http.Response(
            '{"error":"not_found","message":"publish job not found"}', 404),
      ];
      final error = errorOf(await callJob({'publish_job_id': 'job_1'}));
      expect(error['statusCode'], 404);
      expect(error['code'], 'not_found');
      expect(error['message'], contains('no publish job of this project'));
    });

    test('a client that left stops the wait', () async {
      final fixture = project(
        httpClient: MockClient((req) async {
          requests.add(req);
          return query('running');
        }),
        clock: () => now,
        sleep: (d) async {
          slept.add(d);
          now = now.add(d);
        },
      );
      addTearDown(() => fixture.dir.deleteSync(recursive: true));
      final harness = await McpHarness.start(fixture.deps);
      addTearDown(harness.shutdown);
      fixture.deps.connected = () => slept.length < 2;
      await harness.call('publish', {'publish_job_id': 'job_1'});
      expect(slept, hasLength(2));
    });

    test('a job that ends within the wait answers its version, not publishing',
        () async {
      reads = [
        query('published', result: {
          'versionId': '2026.12.14.4', 'keyCount': 9, 'served': true,
        }),
      ];
      final result = await callJob({'operation_id': 'op_p1'});
      expect(result.isError, isNot(isTrue));
      expect(posts(), hasLength(1));
      expect(result.structuredContent, isNot(contains('state')));
      expect(result.structuredContent, allOf(
        containsPair('version_id', '2026.12.14.4'),
        containsPair('publish_job_id', 'job_1'),
        // This call sent the filters, so it vouches for them.
        containsPair('pending_at_publish', 0),
        containsPair('incomplete_mode', 'source'),
        containsPair('next', 'pull'),
      ));
    });

    test('a client already gone reads nothing after the 202', () async {
      final fixture = project(
        httpClient: MockClient((req) async {
          requests.add(req);
          return http.Response(
            jsonEncode({'publishJobId': 'job_1', 'status': 'running'}), 202,
            headers: {'retry-after': '5'});
        }),
        clock: () => now,
        sleep: (d) async {
          slept.add(d);
          now = now.add(d);
        },
      );
      addTearDown(() => fixture.dir.deleteSync(recursive: true));
      final harness = await McpHarness.start(fixture.deps);
      addTearDown(harness.shutdown);
      fixture.deps.connected = () => false;
      final result = await harness.call('publish', {'operation_id': 'op_p1'});
      expect(result.structuredContent!['state'], 'publishing');
      expect(requests.where((r) => r.method == 'GET'), isEmpty);
    });

    // The client's own retries wait for real; this one does not.
    test('reads that keep failing end the call by its 45 s, still publishing',
        () async {
      final started = now;
      final dir = project().dir;
      addTearDown(() => dir.deleteSync(recursive: true));
      final mock = MockClient((req) async {
        requests.add(req);
        now = now.add(const Duration(seconds: 1));
        return req.method == 'POST'
            ? http.Response(
                jsonEncode({'publishJobId': 'job_1', 'status': 'running'}),
                202, headers: {'retry-after': '5'})
            : http.Response('{"error":"internal","message":"boom"}', 500);
      });
      final deps = McpDeps(
        logger: CliLogger(out: StringBuffer(), err: StringBuffer()),
        environment: const {'EASYI18N_TOKEN': 'eik_test'},
        currentDirectory: () => dir.path,
        apiClientFactory: ({required baseUrl, required token}) =>
            TranslationsApiClient(baseUrl: baseUrl, token: token,
                httpClient: mock, wait: (_) async {}),
        clock: () => now,
        sleep: (d) async => now = now.add(d),
      );
      final harness = await McpHarness.start(deps);
      addTearDown(harness.shutdown);
      final result = await harness.call('publish', {'operation_id': 'op_p1'});
      expect(result.structuredContent, allOf(
          containsPair('state', 'publishing'),
          containsPair('publish_job_id', 'job_1')));
      expect(requests.where((r) => r.method == 'GET').length, greaterThan(3));
      expect(now.difference(started), lessThanOrEqualTo(
          const Duration(seconds: 45)));
    });
  });

  // #3191: a publish the agent read as failed went through anyway, and a
  // retryable error invites a second one.
  group('a publish whose answer the tool never read', () {
    Future<CallToolResult> postAnswers(
        Future<http.Response> Function() answer) async {
      final fixture = project(httpClient: MockClient((req) async {
        requests.add(req);
        return answer();
      }));
      addTearDown(() => fixture.dir.deleteSync(recursive: true));
      final harness = await McpHarness.start(fixture.deps);
      addTearDown(harness.shutdown);
      return harness.call('publish', {'operation_id': 'op_p1'});
    }

    test('a POST lost on the wire is not retryable and names status',
        () async {
      final error = errorOf(await postAnswers(
          () async => throw http.ClientException('connection reset')));
      expect(error['retryable'], isFalse);
      expect(error['message'], allOf(contains('may have started'),
          contains('Call status before publishing again')));
      expect(requests, hasLength(1));
    });

    test('a gateway 504 is not retryable and says it may have gone through',
        () async {
      final error = errorOf(await postAnswers(
          () async => http.Response('<html>Gateway Timeout</html>', 504)));
      expect(error['statusCode'], 504);
      expect(error['retryable'], isFalse);
      expect(error['message'], allOf(contains('may have gone through'),
          contains('Call status before publishing again')));
    });

    test('a 500 without the door\'s envelope is not retryable either',
        () async {
      final error = errorOf(await postAnswers(
          () async => http.Response('Internal Server Error', 500)));
      expect(error['statusCode'], 500);
      expect(error['retryable'], isFalse);
      expect(error['message'], contains('Call status before publishing again'));
    });

    test('a 503 the door answered stays retryable', () async {
      final error = errorOf(await postAnswers(() async => http.Response(
          '{"error":"unavailable","message":"try again"}', 503)));
      expect(error['code'], 'unavailable');
      expect(error['retryable'], isTrue);
      expect(error['message'], isNot(contains('Call status')));
    });
  });
}
