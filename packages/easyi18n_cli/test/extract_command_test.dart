import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:easyi18n_cli/src/cli_output.dart';
import 'package:easyi18n_cli/src/commands/extract_command.dart';
import 'package:easyi18n_cli/src/lockfile.dart';
import 'package:easyi18n_cli/src/logger.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late StringBuffer out;
  late StringBuffer err;
  late CliLogger logger;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('easyi18n_cli_extract');
    out = StringBuffer();
    err = StringBuffer();
    logger = CliLogger(out: out, err: err);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  String writeConfig() {
    final path = p.join(dir.path, 'easyi18n.yaml');
    File(path).writeAsStringSync('projectId: proj_abc\n');
    return path;
  }

  void writeSource(String relPath, String content) {
    final f = File(p.join(dir.path, relPath));
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  CommandRunner<int> runner() {
    final r = CommandRunner<int>('easyi18n', '')
      ..argParser.addOption('config', defaultsTo: 'easyi18n.yaml');
    return r..addCommand(ExtractCommand(output: CliOutput(logger: logger)));
  }

  test('reports extracted strings and never writes the lockfile', () async {
    writeSource('lib/main.dart', '''
void f(c, name) {
  c.tr('Hello');
  c.tr(name);
}
''');
    final code = await runner().run(['--config', writeConfig(), 'extract']);

    expect(code, 0);
    expect(out.toString(), contains('1 extractable'));
    expect(err.toString(), contains('non-literal source'));
    expect(File(p.join(dir.path, Lockfile.fileName)).existsSync(), isFalse);
  });

  test('a numeric lock project keeps its units in a handle extract', () async {
    final config = p.join(dir.path, 'easyi18n.yaml');
    File(config).writeAsStringSync('workspace: acme\nproject: demo\n');
    File(p.join(dir.path, Lockfile.fileName)).writeAsStringSync(jsonEncode({
      'version': 1,
      'project': 123,
      'units': [
        {'source': 'Kept'},
        {'source': 'Gone'},
      ],
    }));
    writeSource('lib/a.dart', '''
void f(c) {
  c.tr('Kept');
  c.tr('Fresh');
}
''');

    final code = await runner().run(['--config', config, 'extract']);

    expect(code, 0);
    // Both lockfile units were read: one is kept, the other is the old text
    // of the one string the code changed.
    expect(out.toString(), contains('~ "Gone" -> "Fresh"'));
  });

  // #2010: push sends this pair as previousSource and keeps the key, so the
  // report says so instead of announcing one new string and one orphan.
  test('a 1:1 copy-edit is one edited string that keeps its key', () async {
    File(p.join(dir.path, Lockfile.fileName)).writeAsStringSync(jsonEncode({
      'version': 1,
      'project': 'proj_abc',
      'units': [
        {'source': 'Increment'},
        {'source': 'You have pushed the button this many times:'},
      ],
    }));
    writeSource('lib/main.dart', '''
void f(c) {
  c.tr('Increment');
  c.tr('Button presses so far:');
}
''');

    final code = await runner().run(['--config', writeConfig(), 'extract']);

    expect(code, 0);
    expect(
      out.toString(),
      contains('1 edited since last push (push keeps the key and updates '
          'its text):\n'
          '  ~ "You have pushed the button this many times:" -> '
          '"Button presses so far:"\n'),
    );
    expect(out.toString(), isNot(contains('new since last push')));
    expect(out.toString(), isNot(contains('orphan')));
  });

  test('a removed literal stays an orphan and an added one stays new',
      () async {
    File(p.join(dir.path, Lockfile.fileName)).writeAsStringSync(jsonEncode({
      'version': 1,
      'project': 'proj_abc',
      'units': [
        {'source': 'Kept'},
        {'source': 'Gone'},
      ],
    }));
    final config = writeConfig();

    writeSource('lib/main.dart', "void f(c) => c.tr('Kept');\n");
    expect(await runner().run(['--config', config, 'extract']), 0);
    expect(out.toString(), contains('1 orphan(s)'));
    expect(out.toString(), contains('  - "Gone"'));
    expect(out.toString(), isNot(contains('edited')));
    expect(out.toString(), isNot(contains('new since last push')));

    out.clear();
    writeSource('lib/main.dart', '''
void f(c) {
  c.tr('Kept');
  c.tr('Gone');
  c.tr('Fresh');
}
''');
    expect(await runner().run(['--config', config, 'extract']), 0);
    expect(out.toString(), contains('1 new since last push'));
    expect(out.toString(), contains('  + "Fresh"'));
    expect(out.toString(), isNot(contains('edited')));
    expect(out.toString(), isNot(contains('orphan')));
  });

  test(
    '--fail-on-orphans exits non-zero when the lockfile has orphans',
    () async {
      File(p.join(dir.path, Lockfile.fileName)).writeAsStringSync(
        jsonEncode({
          'version': 1,
          'project': 'proj_abc',
          'units': [
            {'source': 'Gone'},
            {'source': 'Hi'},
          ],
        }),
      );
      writeSource('lib/main.dart', "void f(c) => c.tr('Hi');\n");

      final code = await runner().run([
        '--config',
        writeConfig(),
        'extract',
        '--fail-on-orphans',
      ]);
      expect(code, 1);
      expect(out.toString(), contains('orphan'));
      expect(err.toString(), contains('1 lockfile string(s) no longer in code.'));
    },
  );

  // #2010 leaves this exit code alone: until a push sends the edit (#3125),
  // its old text is a lockfile string the code no longer has.
  test('--fail-on-orphans still fails on the old text of an edit', () async {
    File(p.join(dir.path, Lockfile.fileName)).writeAsStringSync(jsonEncode({
      'version': 1,
      'project': 'proj_abc',
      'units': [
        {'source': 'Gone', 'ctx': 'menu'},
      ],
    }));
    writeSource('lib/main.dart', "void f(c) => c.tr('Hi', ctx: 'menu');\n");

    final code = await runner().run([
      '--config',
      writeConfig(),
      'extract',
      '--fail-on-orphans',
    ]);
    expect(code, 1);
    expect(out.toString(), contains('~ "Gone" -> "Hi"  (ctx: menu)\n'));
    expect(err.toString(), contains('1 lockfile string(s) no longer in code.'));
    expect('$out$err', isNot(contains('orphan')));
  });
}
