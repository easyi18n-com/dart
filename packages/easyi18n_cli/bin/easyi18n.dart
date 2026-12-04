import 'dart:io';

import 'package:easyi18n_cli/easyi18n_cli.dart';

// The runner prints a failure and returns its code (#2974).
Future<void> main(List<String> args) async {
  exit(await Easyi18nCommandRunner().run(args) ?? 0);
}
