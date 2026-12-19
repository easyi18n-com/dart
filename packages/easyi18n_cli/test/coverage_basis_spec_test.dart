@TestOn('vm')
library;

import 'dart:io';

import 'package:easyi18n_cli/src/api_client.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

/// [PulledTranslations.judgeableCoverageBases] restates which bases the server
/// can stamp (#1262). The backend's `cli_coverage_bases_test.dart` reads this
/// set, but a CLI-only diff does not run the `backend` CI job, so this side
/// checks the set against the documented `PublishedFiles.coverageBasis` enum.
void main() {
  test('judgeable coverage bases are documented and exclude source', () {
    final spec =
        loadYaml(File('../../docs/api/openapi.yaml').readAsStringSync())
            as YamlMap;
    final schema = spec['components']['schemas']['PublishedFiles'] as YamlMap;
    final documented = Set<String>.from(
      schema['properties']['coverageBasis']['enum'] as YamlList,
    );

    expect(
      documented,
      containsAll(PulledTranslations.judgeableCoverageBases),
      reason: 'judgeableCoverageBases grades a basis the spec does not list',
    );
    // #1179: `source` bakes the base text into every missing cell, so its
    // coverage always reads complete.
    expect(
      PulledTranslations.judgeableCoverageBases,
      isNot(contains('source')),
    );
  });
}
