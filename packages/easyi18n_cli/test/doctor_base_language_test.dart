@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:easyi18n_cli/src/api_client.dart';
import 'package:easyi18n_cli/src/command_runner.dart';
import 'package:easyi18n_cli/src/logger.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// #2570: the web `source` check selects the base files as sync does. With a
/// credential that is the project's base language from `/meta`; without one,
/// or when `/meta` fails, it is the name of `source:`, as before.
void main() {
  late Directory dir;
  late List<String> asked;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('doctor_base_language');
    asked = [];
  });
  tearDown(() => dir.deleteSync(recursive: true));

  const key = {'EASYI18N_TOKEN': 'eik_test'};

  /// A Transloco tree whose transpiler and wiring pass, so `source` decides
  /// the exit. [base] names the base file; `scopes` adds the scope `admin/`.
  void tree(String layout, String base) {
    final files = {
      'package.json': '{"dependencies": {"@jsverse/transloco": "^8.4.0", '
          '"@jsverse/transloco-messageformat": "^8.0.0"}}',
      'src/app/app.config.ts': 'import { provideTranslocoMessageformat } from '
          "'@jsverse/transloco-messageformat';\n"
          'export const providers = [provideTranslocoMessageformat()];\n',
      'easyi18n.yaml': 'projectId: p1\nbaseUrl: http://localhost:9\n'
          'format: json\noutput: public/i18n\nsource: public/i18n/$base.json\n'
          'sourceRoot: public/i18n\nsourceLayout: $layout\n',
      'public/i18n/$base.json': '{"a": "b"}',
      'public/i18n/es.json': '{}',
      if (layout == 'scopes') 'public/i18n/admin/$base.json': '{"x": "y"}',
    };
    for (final e in files.entries) {
      File(p.join(dir.path, e.key))
        ..createSync(recursive: true)
        ..writeAsStringSync(e.value);
    }
  }

  /// `/meta` with base [baseCode], or [status] when it is not 200.
  http.Client api({int status = 200, String? baseCode = 'en'}) =>
      MockClient((request) async {
        asked.add(request.url.path);
        if (!request.url.path.endsWith('/meta')) {
          return http.Response('{"error":"not_found"}', 404);
        }
        if (status != 200) return http.Response('{"error":"forbidden"}', status);
        return http.Response(jsonEncode({
          'baseCode': ?baseCode,
          'languages': [
            {'code': 'en', 'isBase': true},
            {'code': 'es', 'isBase': false},
          ],
          'formats': ['json'],
          'outputFormatsApiVersion': 1,
        }), 200);
      });

  /// One `--json` command: its exit and its record.
  Future<(int?, Map<String, Object?>)> run(List<String> command,
      {http.Client? client, Map<String, String> environment = key}) async {
    final out = StringBuffer();
    final runner = Easyi18nCommandRunner(
      logger: CliLogger(out: out, err: StringBuffer()),
      environment: environment,
      apiClientFactory: ({required baseUrl, required token}) =>
          TranslationsApiClient(baseUrl: baseUrl, token: token,
              httpClient: client ?? api()),
    );
    final code = await runner.run([
      '--json', '--config', p.join(dir.path, 'easyi18n.yaml'), ...command,
    ]);
    final lines = out.toString().trim().split('\n');
    return (code, jsonDecode(lines.last) as Map<String, Object?>);
  }

  Map<String, Object?> finding(Map<String, Object?> report, String check) =>
      (report['findings']! as List).cast<Map<String, Object?>>()
          .firstWhere((f) => f['check'] == check);

  for (final layout in ['locale-files', 'scopes']) {
    group('$layout, source: en-US.json on a project whose base is en', () {
      setUp(() => tree(layout, 'en-US'));

      test('with a read key, doctor fails source with the refusal sync '
          'prints, and names the base language', () async {
        final (code, report) = await run(['doctor']);
        expect(asked, ['/v1/projects/p1/meta'],
            reason: 'one read of /meta serves source and languages');
        final (syncCode, sync) = await run(['sync', '--dry-run']);
        expect(syncCode, 1);
        final refusal = sync['error']! as Map<String, Object?>;
        expect(refusal['code'], 'catalog_scope_unknown');

        final source = finding(report, 'source');
        expect(source['level'], 'fail');
        expect(source['message'], refusal['message']);
        final line = (source['details']! as List).single as String;
        expect(line, allOf(contains('`en`'), contains('`en.json`')));
        expect(line.length, lessThanOrEqualTo(200));
        expect((report['counts']! as Map)['failures'], 1);
        expect(report['verdict'], 'failed');
        expect(code, 1);
      });

      test('without a credential, doctor selects by the name of source: and '
          'asks nothing', () async {
        final (code, report) = await run(['doctor'], environment: const {});
        expect(asked, isEmpty);
        expect(finding(report, 'source')['level'], 'ok');
        expect(finding(report, 'languages')['level'], 'unverified');
        expect((report['counts']! as Map)['failures'], 0);
        expect(code, 0);
      });

      test('a /meta the key cannot read leaves source as the name selects '
          'it', () async {
        final (code, report) = await run(['doctor'], client: api(status: 403));
        expect(asked, ['/v1/projects/p1/meta']);
        expect(finding(report, 'source')['level'], 'ok');
        final languages = finding(report, 'languages');
        expect(languages['level'], 'unverified');
        expect(languages['message'], 'the API answered 403');
        expect(code, 0);
      });

      for (final (name, baseCode) in [('no', null), ('a blank', ' ')]) {
        test('a /meta with $name base language leaves source as the name '
            'selects it', () async {
          final (code, report) =
              await run(['doctor'], client: api(baseCode: baseCode));
          expect(asked, ['/v1/projects/p1/meta']);
          expect(finding(report, 'source')['level'], 'ok');
          expect(code, 0);
        });
      }
    });

    test('$layout, source: en.json passes with a read key as the name '
        'passes it', () async {
      tree(layout, 'en');
      final (code, report) = await run(['doctor']);
      final (_, offline) = await run(['doctor'], environment: const {});
      expect(finding(report, 'source'), finding(offline, 'source'));
      expect(finding(report, 'source')['level'], 'ok');
      expect(finding(report, 'languages')['level'], 'ok');
      expect(code, 0);
    });
  }
}
