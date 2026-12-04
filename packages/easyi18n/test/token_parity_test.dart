import 'dart:convert';
import 'dart:io';

import 'package:easyi18n/src/contract/i18n/text_hash.dart';
import 'package:easyi18n/src/contract/models/translation_value.dart';
import 'package:flutter_test/flutter_test.dart';

/// The single most load-bearing invariant of the runtime: the SDK must compute
/// the SAME `messageToken` for a source string as the backend did when it
/// registered that source, otherwise every `tr()` lookup misses and the app
/// silently shows untranslated text.
///
/// The backend tokenizes the source as **opaque text**
/// (`messageTokenForValue(TranslationText(unit.source))`), never parsing ICU.
/// This test pins both halves:
///   - POSITIVE: source-as-text reproduces the golden token byte-for-byte.
///   - NEGATIVE: parsing an inline-ICU plural source produces a DIFFERENT
///     token, documenting the trap an SDK author must NOT fall into.
void main() {
  final vectors = jsonDecode(
    File('lib/src/contract/contract_vectors.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final tokens = (vectors['tokens'] as List).cast<Map<String, dynamic>>();

  group('positive: source-as-text matches the backend', () {
    for (final v in tokens.where((t) => t['kind'] == 'text')) {
      test(v['name'] as String, () {
        expect(
          messageTokenForValue(
            TranslationText(v['source'] as String),
            ctx: v['ctx'] as String?,
          ),
          v['token'],
        );
      });
    }
  });

  // The backend computed every stored form with unorm_dart 0.3.2 (Unicode
  // 17); 0.3.3 gives these marks a class and reorders them (#2989). The SDK
  // reads its own copy of the 0.3.2 table, whatever unorm_dart an app
  // resolves (#2996). Tokens printed by the backend's own canonicalizeSource.
  group("the backend's Unicode 17 forms (#2989)", () {
    const tokens = {
      0x1ade: '58a9b4940b0bae8a559ffcd00ec83f4503da78b83bb60fe62305823632bb576d',
      0x1adf: 'f458615c9106e92369f67cb578c0b0383291394052897bbb484b7e03a8c88fcf',
      0x1aec: 'd20fec427d1bbc1463056a00c14727636e1ac406682dcdd3a98485cb027ebd9c',
      0x1aed: '59446e07eb47d06ac3da364f3a1f6841c6c3eaf7ab24c9cabf1c305f3f2a88b7',
      0x1af0: 'd81df9199573f1c781c97971b20fea69b9a9dbbba16ad9b966f60dd5c1dedce3',
      0x10ecb: '92e7b1ff9bf0da12e4b34cc9e0fe0e86ae193c26b4c4905e391abb18e0af8d99',
      0x10ece: '66c5347b37d406c0841b54d2eae84c0aa20c60984ad255ba2ea493760b7af385',
      0x10ecf: 'eb571f72cfc71b76966864ae568236a37a3f1294529d931ecb3c9b3f1d793e15',
      0x10ef3: '4459148eb7e6b3cd6f08465c87c794f6ea6f359c4e75c26a3ca690ba051ff002',
      0x10ef5: 'ecfa22d9a9d18b61d52fb7b4dfbe568a8a75c778f09676167fffc1fea1dba48b',
      0x10ef7: 'eea55a802dee32441686bdc576a4483d4240809849f97d3d0ac89121dd7686f5',
      0x10ef8: '694e4edff88fb0f4899c7432df300497200e907a0ccaf79ff739bda101af46a4',
      0x10ef9: 'cdc46c46b7fb67d0059bfaaa315a7b82f8df9406dca8b6a03267a8e46a5f428f',
    };
    for (final e in tokens.entries) {
      test('U+${e.key.toRadixString(16)} U+0316 U+0301 stays in text order', () {
        final source = String.fromCharCodes([e.key, 0x316, 0x301]);
        expect(canonicalizeSource(source).runes, source.runes);
        expect(messageTokenForValue(TranslationText(source)), e.value);
      });
    }

    test('after a letter', () {
      final source = String.fromCharCodes([0x78, 0x1ade, 0x316, 0x301]);
      expect(canonicalizeSource(source).runes, source.runes);
      expect(
        messageTokenForValue(TranslationText(source)),
        '437220f0ceb6b7e52cd42018a06f9578f1cfd6df808395503ba12ee2e14174a4',
      );
    });

    test('U+D7A4 keeps the Hangul decomposition stored forms carry', () {
      final source = String.fromCharCode(0xd7a4);
      expect(canonicalizeSource(source).runes, [0x1113, 0x1161]);
      expect(
        messageTokenForValue(TranslationText(source)),
        '03ca88a74e0a2933d1359142ec52607889675519d5701444236da3ed6d505ddc',
      );
    });
  });

  group('negative: the inline-ICU plural trap', () {
    test('hashing the source AS TEXT differs from parsing it as a plural', () {
      // A dev writes a plural inline with a non-canonical variable name (`num`,
      // not `count`) - the common case. Canonicalizing-as-plural would rename
      // the variable and re-space the body, changing the bytes; hashing the raw
      // text (what the backend does) does NOT.
      const inline = '{num, plural, one{cat} other{cats}}';

      // The SDK (and backend) hash this as opaque text:
      final asText = messageTokenForValue(const TranslationText(inline));
      // The WRONG thing - parsing into a TranslationPlural normalizes the var to
      // `count` (see icu_canonical) → canonical "{count, plural, …}":
      final asPlural = messageTokenForValue(
        const TranslationPlural({'one': 'cat', 'other': 'cats'}),
      );

      expect(asText, isNot(asPlural),
          reason: 'raw text vs canonical plural must diverge');

      // Pin the parsed side to the golden plural_basic token, so the trap is
      // concrete: that is the token the SDK would compute if it (wrongly) parsed.
      final pluralVector =
          tokens.firstWhere((t) => t['name'] == 'plural_basic');
      expect(asPlural, pluralVector['token']); // what parsing yields
      expect(asText, isNot(pluralVector['token'])); // what the SDK must use
    });

    test('a source written in exact canonical form coincides (harmless)', () {
      // If the dev happens to write the byte-exact canonical form, text- and
      // plural-hashing coincide - a harmless coincidence, not a contradiction:
      // the SDK still hashes as text and still matches the backend.
      const canonical = '{count, plural, one{cat} other{cats}}';
      expect(
        messageTokenForValue(const TranslationText(canonical)),
        messageTokenForValue(
          const TranslationPlural({'one': 'cat', 'other': 'cats'}),
        ),
      );
    });
  });
}
