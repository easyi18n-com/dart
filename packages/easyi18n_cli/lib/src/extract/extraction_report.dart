import '../lockfile.dart';
import '../logger.dart';
import 'source_unit.dart';

/// Prints the shared scan summary used by `extract` and `push`: how many
/// strings were found, what's new/orphaned versus the lockfile, and which calls
/// couldn't be read statically.
void reportExtraction(CliLogger log, ExtractionResult ex, LockfileDiff diff) {
  log.info(
    'Scanned ${ex.filesScanned} file(s): '
    '${ex.units.length} extractable tr() string(s).',
  );

  final fresh = diff.newUnits;
  if (fresh.isNotEmpty) {
    log.info('${fresh.length} new since last push:');
    for (final u in fresh) {
      log.detail('+ ${_fmt(u.source, u.ctx)}');
    }
  }

  if (diff.edits.isNotEmpty) {
    log.info(
      '${diff.edits.length} edited since last push '
      '(push keeps the key and updates its text):',
    );
    for (final e in diff.edits) {
      log.detail(
        '~ "${ellipsize(e.previous.source)}" -> ${_fmt(e.unit.source, e.unit.ctx)}',
      );
    }
  }

  final orphans = diff.orphans;
  if (orphans.isNotEmpty) {
    log.info(
      '${orphans.length} orphan(s) - in the lockfile but no longer in '
      'code (translations are kept; pass --prune to drop from the lockfile):',
    );
    for (final u in orphans) {
      log.detail('- ${_fmt(u.source, u.ctx)}');
    }
  }

  if (ex.dynamics.isNotEmpty) {
    log.warn(
      '${ex.dynamics.length} tr() call(s) with a non-literal source - these '
      'rely on runtime auto-capture, not static extraction:',
    );
    for (final d in ex.dynamics) {
      log.detail('${d.file}:${d.line}  ${d.snippet}');
    }
  }
}

String _fmt(String source, String? ctx) {
  final suffix = (ctx != null && ctx.isNotEmpty) ? '  (ctx: $ctx)' : '';
  return '"${ellipsize(source)}"$suffix';
}

/// One-line display form of a source string (shared by the scan reports).
String ellipsize(String s, {int max = 60}) =>
    s.length > max ? '${s.substring(0, max - 3)}...' : s;
