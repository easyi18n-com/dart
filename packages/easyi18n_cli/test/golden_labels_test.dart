// A golden drift labels its two sides the way `package:matcher` does (#2754).
//
// `expect(actual, matcher)` prints its first argument under `Actual:` and its
// second under `Expected:`. `expectGolden` and `expectJsonGolden` passed the
// golden first, so a drift showed the golden as `Actual:` and the command's
// output as `Expected:`, and #2751's diagnosis looked for the change on the
// golden's side. Here each helper meets a golden that differs from its run,
// and the failure must show the golden under `Expected:` and the run under
// `Actual:`.
//
// The goldens live in a temporary directory: `IOOverrides` points the
// helpers' `File('test/goldens/<name>.txt')` there, so nothing here writes
// into `test/goldens`.
import 'dart:io';

import 'package:test/test.dart';

import 'support/transcript.dart';

/// Points `test/goldens/<name>.txt` into [dir]; every other path is untouched.
final class _GoldensIn extends IOOverrides {
  _GoldensIn(this.dir);

  final String dir;

  @override
  File createFile(String path) => super.createFile(
    path.startsWith('test/goldens/')
        ? '$dir/${path.substring('test/goldens/'.length)}'
        : path,
  );
}

void main() {
  late Directory goldens;

  setUp(() => goldens = Directory.systemTemp.createTempSync('golden_labels'));
  tearDown(() => goldens.deleteSync(recursive: true));

  /// Runs [check] against a golden [name] that holds [golden] and returns the
  /// failure's `Expected:` and `Actual:` blocks. A check that passes, or a
  /// failure without both labels before `Which:`, is a red here.
  ({String expected, String actual}) drift(
    String name,
    String golden,
    void Function() check,
  ) {
    File('${goldens.path}/$name.txt').writeAsStringSync(golden);
    try {
      IOOverrides.runWithIOOverrides(check, _GoldensIn(goldens.path));
    } on TestFailure catch (e) {
      final message = e.message ?? '';
      final expected = message.indexOf('Expected:');
      final actual = message.indexOf('Actual:');
      final which = message.indexOf('Which:');
      expect(
        0 <= expected && expected < actual && actual < which,
        isTrue,
        reason: 'no Expected:/Actual:/Which: blocks in:\n$message',
      );
      return (
        expected: message.substring(expected, actual),
        actual: message.substring(actual, which),
      );
    }
    fail('the drifted golden $name passed');
  }

  test('expectGolden shows the golden as Expected and the run as Actual', () {
    final side = drift(
      'labels',
      'exit|0\nout|one\nout|GOLDEN-SIDE\nout|three\n',
      () => expectGolden('labels', 0, [
        (channel: 'out', line: 'one'),
        (channel: 'out', line: 'RUN-SIDE'),
        (channel: 'out', line: 'three'),
      ]),
    );
    expect(side.expected, contains('GOLDEN-SIDE'));
    expect(side.expected, isNot(contains('RUN-SIDE')));
    expect(side.actual, contains('RUN-SIDE'));
    expect(side.actual, isNot(contains('GOLDEN-SIDE')));
  });

  test(
    'expectJsonGolden shows the golden as Expected and the run as Actual',
    () {
      const line = '{"error":{"code":"json_unsupported"}}';
      final side = drift(
        'labels_json',
        'exit|99\nout|$line\n',
        () => expectJsonGolden('labels_json', 64, [
          (channel: 'out', line: line),
        ], check: (_) {}),
      );
      expect(side.expected, contains('exit|99'));
      expect(side.expected, isNot(contains('exit|64')));
      expect(side.actual, contains('exit|64'));
      expect(side.actual, isNot(contains('exit|99')));
    },
  );
}
