@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:easyi18n_cli/src/command_runner.dart';
import 'package:easyi18n_cli/src/logger.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// #3035: a refusal of the union of `catalogs:` keeps its whole message in
/// `doctor --json`, and what to do also goes in `details`, where MCP's
/// 200-character cap on list strings leaves it whole. The trees and the
/// messages are those of the issue's repro, taken on the base.
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('doctor_catalogs'));
  tearDown(() => dir.deleteSync(recursive: true));

  String catalog(String base, List<String> keys) => jsonEncode({
    'sourceLanguage': base,
    'version': '1.0',
    'strings': {for (final k in keys) k: <String, Object?>{}},
  });

  /// `doctor --json` offline over the catalogs of [files] and [missing]: its
  /// exit and its `catalog` findings.
  Future<(int?, List<Map<String, Object?>>)> doctor(Map<String, String> files,
      {List<String> missing = const []}) async {
    Directory(p.join(dir.path, 'App.xcodeproj')).createSync();
    final all = {
      'easyi18n.yaml': 'projectId: proj_probe\nbaseUrl: http://127.0.0.1:9\n'
          'mode: a\nformat: xcstrings\ncatalogs:\n'
          '${[for (final name in [...files.keys, ...missing]) '  - $name\n'].join()}',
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
      [
        for (final f in findings.cast<Map<String, Object?>>())
          if (f['check'] == 'catalog') f,
      ],
    );
  }

  /// The one finding of the union, after checking that each file's own
  /// finding stays `ok` and carries no line of it.
  Map<String, Object?> union(List<Map<String, Object?>> catalogs) {
    for (final file in catalogs.where((f) => f['subject'] != 'catalogs')) {
      expect(file['level'], 'ok', reason: '${file['subject']}');
      expect(file['details'], isEmpty, reason: '${file['subject']}');
    }
    return catalogs.singleWhere((f) => f['subject'] == 'catalogs');
  }

  const remedy = 'Rename it in one of them.';
  const rule = 'A project has one base language.';

  test('a key two files under App/Resources hold keeps its refusal whole and '
      'its remedy in details', () async {
    const r = 'App/Resources/';
    final (code, catalogs) = await doctor({
      '${r}Localizable.xcstrings': catalog('en', ['welcome_title', 'hi']),
      '${r}InfoPlist.xcstrings': catalog('en', ['welcome_title']),
    });
    expect(code, 1);
    final found = union(catalogs);
    expect(found['level'], 'fail');
    expect(found['message'],
        'The key `welcome_title` is in both App/Resources/Localizable.xcstrings '
        'and App/Resources/InfoPlist.xcstrings. It is one key on the server, '
        'so a pull could not tell which file it goes back to. Rename it in one '
        'of them. Nothing was sent or written.');
    expect((found['message'] as String).length, 246);
    expect(found['details'], [remedy]);
  });

  test('a sentence key two root files hold keeps its refusal whole and its '
      'remedy in details', () async {
    const key =
        'Your trial ends in three days. Upgrade to keep your projects.';
    final (code, catalogs) = await doctor({
      'Localizable.xcstrings': catalog('en', [key, 'hi']),
      'InfoPlist.xcstrings': catalog('en', [key]),
    });
    expect(code, 1);
    final found = union(catalogs);
    expect(found['level'], 'fail');
    expect(found['message'],
        'The key `$key` is in both Localizable.xcstrings and '
        'InfoPlist.xcstrings. It is one key on the server, so a pull could not '
        'tell which file it goes back to. Rename it in one of them. Nothing '
        'was sent or written.');
    expect((found['message'] as String).length, 266);
    expect(found['details'], [remedy]);
  });

  test('a deep pair with two base languages keeps its refusal whole and its '
      'rule in details', () async {
    const l = 'MyApp/Sources/Features/Onboarding/Localization/Resources/';
    final (code, catalogs) = await doctor({
      '${l}Localizable.xcstrings': catalog('en', ['welcome_title', 'hi']),
      '${l}InfoPlist.xcstrings': catalog('fr', ['other']),
    });
    expect(code, 1);
    final found = union(catalogs);
    expect(found['level'], 'fail');
    expect(found['message'],
        '${l}InfoPlist.xcstrings has base language "fr" but '
        '${l}Localizable.xcstrings has "en". A project has one base language. '
        'Nothing was sent or written.');
    expect((found['message'] as String).length, 254);
    expect(found['details'], [rule]);
  });

  test('a short pair with two base languages repeats its rule in details too',
      () async {
    const r = 'App/Resources/';
    final (code, catalogs) = await doctor({
      '${r}Localizable.xcstrings': catalog('en', ['welcome_title', 'hi']),
      '${r}InfoPlist.xcstrings': catalog('fr', ['other']),
    });
    expect(code, 1);
    final found = union(catalogs);
    expect(found['level'], 'fail');
    expect(found['message'],
        'App/Resources/InfoPlist.xcstrings has base language "fr" but '
        'App/Resources/Localizable.xcstrings has "en". A project has one base '
        'language. Nothing was sent or written.');
    expect((found['message'] as String).length, 168);
    expect(found['details'], [rule]);
  });

  // The file checks above the union keep their own message and no line of
  // it: only a refusal of the union carries one (#3035).
  test('a missing file of the list fails alone, with no line of the union',
      () async {
    final (code, catalogs) = await doctor(
        {'App/Resources/Localizable.xcstrings': catalog('en', ['hi'])},
        missing: ['App/Resources/Gone.xcstrings']);
    expect(code, 1);
    expect([for (final f in catalogs) [f['level'], f['subject'], f['details']]], [
      ['ok', p.join(dir.path, 'App/Resources/Localizable.xcstrings'), isEmpty],
      ['fail', p.join(dir.path, 'App/Resources/Gone.xcstrings'), isEmpty],
    ]);
  });

  test('a file of the list that is not a catalog fails alone, with no line of '
      'the union', () async {
    final (code, catalogs) = await doctor({
      'App/Resources/Localizable.xcstrings': catalog('en', ['hi']),
      'App/Resources/Broken.xcstrings': '{"strings":',
    });
    expect(code, 1);
    expect([for (final f in catalogs) [f['level'], f['subject'], f['details']]], [
      ['ok', p.join(dir.path, 'App/Resources/Localizable.xcstrings'), isEmpty],
      ['fail', p.join(dir.path, 'App/Resources/Broken.xcstrings'), isEmpty],
    ]);
  });
}
