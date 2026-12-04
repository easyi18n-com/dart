import 'package:easyi18n/src/contract/i18n/text_hash.dart';
import 'package:easyi18n/src/contract/models/bundle.dart';
import 'package:easyi18n/src/contract/models/translation_value.dart';
import 'package:easyi18n/src/resolver/bundle_stack.dart';
import 'package:easyi18n/src/resolver/message_resolver.dart';
import 'package:flutter_test/flutter_test.dart';

String tokenOf(String source, {String? ctx}) =>
    messageTokenForValue(TranslationText(source), ctx: ctx);

Bundle bundleWith({
  required String locale,
  required Map<String, String> messages,
  required Map<String, String> tokenIndex,
}) =>
    Bundle.compute(locale: locale, messages: messages, tokenIndex: tokenIndex);

void main() {
  const resolver = MessageResolver();

  test('resolves source → token → slug → message', () {
    final token = tokenOf('Hello');
    final stack = BundleStack(
      hot: bundleWith(
        locale: 'es',
        messages: {'greeting': 'Hola'},
        tokenIndex: {token: 'greeting'},
      ),
    );
    expect(
      resolver.resolve(source: 'Hello', locale: 'es', stack: stack),
      'Hola',
    );
  });

  test('interpolates args via MessageFormat', () {
    final token = tokenOf('Hi {name}');
    final stack = BundleStack(
      hot: bundleWith(
        locale: 'es',
        messages: {'hi': 'Hola {name}'},
        tokenIndex: {token: 'hi'},
      ),
    );
    expect(
      resolver.resolve(
        source: 'Hi {name}',
        locale: 'es',
        args: {'name': 'Leo'},
        stack: stack,
      ),
      'Hola Leo',
    );
  });

  test('ctx discriminates between two sources with the same text', () {
    final verb = tokenOf('Open', ctx: 'verb');
    final adj = tokenOf('Open', ctx: 'adjective');
    final stack = BundleStack(
      hot: bundleWith(
        locale: 'es',
        messages: {'open_verb': 'Abrir', 'open_adj': 'Abierto'},
        tokenIndex: {verb: 'open_verb', adj: 'open_adj'},
      ),
    );
    expect(
      resolver.resolve(source: 'Open', ctx: 'verb', locale: 'es', stack: stack),
      'Abrir',
    );
    expect(
      resolver.resolve(
          source: 'Open', ctx: 'adjective', locale: 'es', stack: stack),
      'Abierto',
    );
  });

  group('fallback chain', () {
    test('no bundle at all → raw source (rendered)', () {
      expect(
        resolver.resolve(
          source: 'Hi {name}',
          locale: 'es',
          args: {'name': 'Leo'},
          stack: const BundleStack(),
        ),
        'Hi Leo',
      );
    });

    test('token indexed but slug untranslated here → falls to next layer', () {
      final token = tokenOf('Bye');
      // hot knows the token but has no message for the slug in this locale;
      // baked (older) does → resolution must fall through, not stop at hot.
      final stack = BundleStack(
        hot: bundleWith(
          locale: 'es',
          messages: const {}, // untranslated in the hot layer
          tokenIndex: {token: 'farewell'},
        ),
        baked: bundleWith(
          locale: 'es',
          messages: {'farewell': 'Adiós'},
          tokenIndex: {token: 'farewell'},
        ),
      );
      expect(
        resolver.resolve(source: 'Bye', locale: 'es', stack: stack),
        'Adiós',
      );
    });

    test('token nowhere indexed → raw source', () {
      final stack = BundleStack(
        hot: bundleWith(
          locale: 'es',
          messages: {'other': 'X'},
          tokenIndex: {tokenOf('Something else'): 'other'},
        ),
      );
      expect(
        resolver.resolve(source: 'Untranslated', locale: 'es', stack: stack),
        'Untranslated',
      );
    });

    test('hot layer wins over baked when both translate the slug', () {
      final token = tokenOf('Save');
      final stack = BundleStack(
        hot: bundleWith(
          locale: 'es',
          messages: {'save': 'Guardar (nuevo)'},
          tokenIndex: {token: 'save'},
        ),
        baked: bundleWith(
          locale: 'es',
          messages: {'save': 'Guardar (viejo)'},
          tokenIndex: {token: 'save'},
        ),
      );
      expect(
        resolver.resolve(source: 'Save', locale: 'es', stack: stack),
        'Guardar (nuevo)',
      );
    });
  });

  // The bundle stores the message trimmed, like the token's preimage, so the
  // outer whitespace only survives in the literal of the call (#2836).
  group('a published message keeps the outer whitespace of the call', () {
    BundleStack published(String source, String message) => BundleStack(
          hot: bundleWith(
            locale: 'es',
            messages: {'k': message},
            tokenIndex: {tokenOf(source): 'k'},
          ),
        );

    test('the literal and its trimmed form share one token', () {
      expect(tokenOf('The models '), tokenOf('The models'));
      expect(tokenOf(' can translate with.'), tokenOf('can translate with.'));
    });

    test('a trailing space comes back after the translation', () {
      expect(
        resolver.resolve(
          source: 'The models ',
          locale: 'es',
          stack: published('The models', 'Los modelos'),
        ),
        'Los modelos ',
      );
    });

    test('a leading space comes back before the translation', () {
      expect(
        resolver.resolve(
          source: ' can translate with.',
          locale: 'es',
          stack: published('can translate with.', 'puede traducir con.'),
        ),
        ' puede traducir con.',
      );
    });

    test('the edges wrap the rendered text, arguments included', () {
      expect(
        resolver.resolve(
          source: ' · {n} to translate',
          locale: 'es',
          args: {'n': 3},
          stack: published('· {n} to translate', '· {n} por traducir'),
        ),
        ' · 3 por traducir',
      );
    });

    test('any trimmed whitespace comes back as written, unnormalized', () {
      expect(
        resolver.resolve(
          source: ' \tTotal\r\n',
          locale: 'es',
          stack: published('Total', 'Total general'),
        ),
        ' \tTotal general\r\n',
      );
    });

    test('the raw fallback keeps the edges once, not twice', () {
      expect(
        resolver.resolve(
          source: ' never published ',
          locale: 'es',
          stack: published('Something else', 'Otra cosa'),
        ),
        ' never published ',
      );
    });
  });
}
