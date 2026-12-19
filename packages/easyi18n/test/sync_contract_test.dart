import 'package:flutter_test/flutter_test.dart';

import '../tool/sync_contract.dart' as sync;

/// Every core → copy pair `tool/sync_contract.dart --check` gates, repeated
/// on purpose (#3006). The tool's map is the only record of what is gated: an
/// entry deleted from it turns that copy's drift check off, and `--check`
/// keeps exiting 0 while the copy drifts from easyi18n_core. Pinned here,
/// adding or dropping a synced copy edits two files in one diff, and review
/// sees the second one.
const _pinned = <String, String>{
  'lib/src/i18n/text_hash.dart': 'lib/src/contract/i18n/text_hash.dart',
  'lib/src/i18n/nfc.dart': 'lib/src/contract/i18n/nfc.dart',
  'lib/src/i18n/unorm_data.dart': 'lib/src/contract/i18n/unorm_data.dart',
  'lib/src/i18n/icu_canonical.dart': 'lib/src/contract/i18n/icu_canonical.dart',
  'lib/src/i18n/cldr_plurals.dart': 'lib/src/contract/i18n/cldr_plurals.dart',
  'lib/src/i18n/cldr_plural_data.dart':
      'lib/src/contract/i18n/cldr_plural_data.dart',
  'test/i18n/contract_vectors.json': 'lib/src/contract/contract_vectors.json',
  'test/i18n/resolver_vectors.json': 'lib/src/contract/resolver_vectors.json',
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
