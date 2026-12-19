import 'dart:convert';
import 'dart:io';

import 'package:easyi18n/src/contract/models/manifest.dart';
import 'package:flutter_test/flutter_test.dart';

/// The `schema=2` manifest the backend serves (#3361): the backend's
/// `test/routes/art_v1_manifest_contract_test.dart` holds its route to this
/// file's shape, and this test reads the same file the way the SDK reads a
/// manifest. A part without `url`, or a renamed or retyped field on either
/// side, fails one of the two before an app fails to parse the manifest.
void main() {
  test('reads every language of the schema=2 manifest the backend serves', () {
    final raw = jsonDecode(File('test/fixtures/manifest_schema2.json').readAsStringSync())
        as Map<String, dynamic>;
    final manifest = Manifest.fromJson(raw);

    expect(raw['schema'], 2);
    final locales = (raw['locales'] as Map).cast<String, Map<String, dynamic>>();
    expect(manifest.locales.keys, locales.keys);
    for (final MapEntry(key: locale, value: json) in locales.entries) {
      final read = manifest.locales[locale]!;
      expect((read.version, read.bundleHash, read.url),
          (json['version'], json['bundleHash'], json['url']), reason: locale);
      expect(read.bytes, json['bytes'], reason: locale);
      final parts = (json['parts'] as List).cast<Map<String, dynamic>>();
      expect(read.parts, hasLength(parts.length), reason: locale);
      for (var n = 0; n < parts.length; n++) {
        final part = read.parts![n];
        expect((part.url, part.sha256, part.bytes),
            (parts[n]['url'], parts[n]['sha256'], parts[n]['bytes']), reason: '$locale part $n');
      }
      expect(read.parts!.fold<int>(0, (sum, p) => sum + p.bytes), read.bytes, reason: locale);
    }
  });
}
