@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:easyi18n_cli/src/command_runner.dart';
import 'package:easyi18n_cli/src/logger.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// #2572: a merged-layout refusal of the web `source` check keeps its whole
/// message in `doctor --json`, and its remedy also goes in `details`, where
/// MCP's 200-character cap on list strings leaves it whole. The trees and
/// the messages are those of the issue's repro, taken on the base.
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('doctor_remedy'));
  tearDown(() => dir.deleteSync(recursive: true));

  /// `doctor --json` offline over [files]: its exit and its `source` finding.
  Future<(int?, Map<String, Object?>)> doctor(String layout, String root,
      String source, Map<String, String> files) async {
    final all = {
      'package.json': '{"dependencies": {"i18next": "^23.0.0"}}',
      'easyi18n.yaml': 'projectId: proj_probe\nbaseUrl: http://127.0.0.1:9\n'
          'mode: a\nformat: json\noutput: $root\nsource: $source\n'
          'sourceRoot: $root\nsourceLayout: $layout\n',
      ...files,
    };
    for (final e in all.entries) {
      File(p.join(dir.path, e.key))
        ..createSync(recursive: true)
        ..writeAsStringSync(e.value);
    }
    final out = StringBuffer();
    final code = await Easyi18nCommandRunner(
      logger: CliLogger(out: out, err: StringBuffer()),
      environment: const {},
    ).run(['--json', '--config', p.join(dir.path, 'easyi18n.yaml'), 'doctor']);
    final findings = (jsonDecode(out.toString()) as Map)['findings'] as List;
    return (
      code,
      findings.cast<Map<String, Object?>>().singleWhere(
          (f) => f['check'] == 'source'),
    );
  }

  const unplacedRemedy =
      'Move the file or exclude its directory with sourceExclude.';
  String unplaced(String layout, String file) =>
      '`sourceLayout: $layout` has no place for $file: namespaces are the '
      'JSON files directly in sourceRoot, and scopes are source: plus the '
      'directories one level below it. Move the file or exclude its '
      'directory with sourceExclude. Nothing was uploaded.';

  test('namespaces: a file one directory down keeps its refusal whole and '
      'its remedy in details', () async {
    final (code, source) = await doctor('namespaces', 'public/locales/en',
        'public/locales/en/common.json', {
      'public/locales/en/common.json': '{"hi":"Hi"}',
      'public/locales/en/admin.json': '{"title":"Admin"}',
      'public/locales/en/legacy/old.json': '{"x":"X"}',
    });
    expect(code, 1);
    expect(source['level'], 'fail');
    expect(source['message'],
        unplaced('namespaces', 'public/locales/en/legacy/old.json'));
    expect((source['message'] as String).length, 277);
    expect(source['details'], [unplacedRemedy]);
  });

  test('scopes: a file two directories down keeps its refusal whole and its '
      'remedy in details', () async {
    final (code, source) = await doctor('scopes', 'src/i18n',
        'src/i18n/en.json', {
      'src/i18n/en.json': '{"hi":"Hi"}',
      'src/i18n/admin/en.json': '{"t":"T"}',
      'src/i18n/admin/deep/en.json': '{"x":"X"}',
    });
    expect(code, 1);
    expect(source['level'], 'fail');
    expect(source['message'],
        unplaced('scopes', 'src/i18n/admin/deep/en.json'));
    expect((source['message'] as String).length, 267);
    expect(source['details'], [unplacedRemedy]);
  });

  test('scopes: a root key under a scope keeps its refusal whole and its '
      'remedy in details', () async {
    final (code, source) = await doctor('scopes', 'src/app/i18n',
        'src/app/i18n/en.json', {
      'src/app/i18n/en.json': '{"hi":"Hi","settings":{"title":"X"}}',
      'src/app/i18n/settings/en.json': '{"t":"T"}',
    });
    expect(code, 1);
    expect(source['level'], 'fail');
    expect(source['message'],
        '`settings.title` is a key of src/app/i18n/en.json, but on the server '
        'it falls under `settings`, which holds the keys of '
        'src/app/i18n/settings/en.json, so a pull would write it there. '
        'Rename the key. Nothing was uploaded.');
    expect((source['message'] as String).length, 220);
    expect(source['details'], ['Rename the key.']);
  });
}
