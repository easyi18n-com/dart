@TestOn('vm')
library;

import 'package:test/test.dart';

import '../tool/sync_contract.dart' as sync;

/// Every core → copy pair `tool/sync_contract.dart --check` gates, repeated
/// on purpose (#3006). The tool's map is the only record of what is gated: an
/// entry deleted from it turns that copy's drift check off, and `--check`
/// keeps exiting 0 while the copy drifts from easyi18n_core. Pinned here,
/// adding or dropping a synced copy edits two files in one diff, and review
/// sees the second one.
const _pinned = <String, String>{
  'test/i18n/contract_vectors.json': 'test/contract_vectors.json',
  'lib/src/formatters/xcode_json.dart': 'lib/src/xcode_json.dart',
  'test/formatters/fixtures/xcstrings/xcode_canonical.xcstrings':
      'test/fixtures/xcode_canonical.xcstrings',
  'lib/src/i18n/nfc.dart': 'lib/src/nfc.dart',
  'lib/src/i18n/unorm_data.dart': 'lib/src/unorm_data.dart',
};

Set<String> _pairs(Map<String, String> files) =>
    {for (final e in files.entries) '${e.key} → ${e.value}'};

void main() {
  final gated = _pairs(sync.syncedFiles);
  final pinned = _pairs(_pinned);

  test('every pinned copy is still gated by sync_contract.dart', () {
    expect(
      pinned.difference(gated),
      isEmpty,
      reason: 'tool/sync_contract.dart no longer gates these copies, so '
          '`--check` stays green while they drift from easyi18n_core',
    );
  });

  test('every copy sync_contract.dart gates is pinned here', () {
    expect(
      gated.difference(pinned),
      isEmpty,
      reason: 'tool/sync_contract.dart gates copies this test does not pin: '
          'add them to _pinned in the same diff',
    );
  });
}
