import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:easyi18n/easyi18n.dart';
import 'package:easyi18n/src/contract/i18n/text_hash.dart';
import 'package:easyi18n/src/contract/models/bundle.dart';
import 'package:easyi18n/src/contract/models/manifest.dart';
import 'package:easyi18n/src/contract/models/translation_value.dart';
import 'package:easyi18n/src/delivery/delivery_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// A delivery origin that honours `If-None-Match` and logs every request, so a
/// test can tell a 304 from a 200 and see which bundles were fetched.
class _Origin {
  _Origin(this.bundles, this.etag, {this.sendsEtag = true});

  Map<String, Bundle> bundles;
  String etag;
  final bool sendsEtag;
  final List<String> log = [];

  Manifest get manifest => Manifest(
        project: 'p',
        revision: etag,
        locales: {
          for (final e in bundles.entries)
            e.key: ManifestLocale(
              version: etag,
              bundleHash: e.value.bundleHash,
              url: 'https://cdn/${e.key}.json',
            ),
        },
      );

  http.Client client() => MockClient((req) async {
        if (req.url.path.endsWith('manifest')) {
          final sent = req.headers['If-None-Match'];
          if (sent == etag) {
            log.add('manifest 304');
            return http.Response('', 304);
          }
          log.add(sent == null ? 'manifest 200' : 'manifest 200 after $sent');
          return http.Response(jsonEncode(manifest.toJson()), 200,
              headers: {if (sendsEtag) 'etag': etag});
        }
        final locale = req.url.pathSegments.last.split('.').first;
        log.add('bundle $locale');
        return http.Response(jsonEncode(bundles[locale]!.toJson()), 200);
      });

  DeliveryService delivery(BundleStore store) => DeliveryService(
        client: CdnClient(client()),
        store: store,
        manifestUrl: Uri.parse('https://x/v1/projects/p/manifest'),
      );
}

/// Counts the store calls a refresh makes, to pin what a 304 costs.
class _CountingStore extends InMemoryBundleStore {
  int bundleReads = 0;
  int stateWrites = 0;

  @override
  Future<Bundle?> loadBundle(String locale, String bundleHash) {
    bundleReads++;
    return super.loadBundle(locale, bundleHash);
  }

  @override
  Future<void> saveState(String channel, DeliveryState state) {
    stateWrites++;
    return super.saveState(channel, state);
  }
}

Bundle _bundle(String locale, String greeting) {
  final token = messageTokenForValue(const TranslationText('Hello'));
  return Bundle.compute(
    locale: locale,
    messages: {'greeting': greeting},
    tokenIndex: {token: 'greeting'},
  );
}

/// One app launch over [store], as two runs of an app share its container:
/// `init` as the scope runs it after the first frame, then a `tr` in [shown].
/// In the shape `setup` writes (only `en` declared) that `tr` happens once the
/// manifest has taught the scope the locale, so after init's refresh.
Future<String> _launch(_Origin origin, BundleStore store,
    {List<String> declared = const ['en'],
    String shown = 'es',
    http.Client? client}) async {
  final controller = Easyi18nController(
    supportedLocales: declared,
    bakedLoader: (_) async => null,
    delivery: DeliveryService(
      client: CdnClient(client ?? origin.client()),
      store: store,
      manifestUrl: Uri.parse('https://x/v1/projects/p/manifest'),
    ),
  );
  await controller.init();
  controller.resolve(source: 'Hello', locale: shown);
  await pumpEventQueue();
  final out = controller.resolve(source: 'Hello', locale: shown);
  controller.dispose();
  return out;
}

final _en = _bundle('en', 'Hello');

const _mib = 1024 * 1024;

/// A delivery origin that answers `?schema=2` as the backend does (§12.9 of
/// `publish-versioning.md`): every locale with its `bytes` and its 8 MiB
/// parts, each part at its own URL. [status] answers a path with that status
/// instead; a path in [flipped] serves its body with one byte changed;
/// [declared] overrides a locale's `bytes` and its parts with 8 MiB ones;
/// a locale in [unparsable] lists a `url` and part urls that do not parse.
class _PartsOrigin {
  _PartsOrigin(this.bundles, this.revision)
      : raw = {
          for (final e in bundles.entries)
            e.key: utf8.encode(jsonEncode(e.value.toJson())),
        };

  final Map<String, Bundle> bundles;
  final Map<String, Uint8List> raw;
  final String revision;
  final List<String> log = [];
  final Map<String, int> status = {};
  final Set<String> flipped = {};
  final Map<String, int> declared = {};
  final Map<String, String> omit = {};
  final Set<String> unparsable = {};

  String _url(String locale, String path) =>
      unparsable.contains(locale) ? 'http://[$path' : path;

  List<Map<String, Object?>> _parts(String locale) {
    final size = declared[locale] ?? raw[locale]!.length;
    return [
      for (var start = 0, n = 0; start < size; start += 8 * _mib, n++)
        {
          'url': _url(locale, '/b/$locale/$n.part'),
          'sha256': declared.containsKey(locale)
              ? '0' * 64
              : sha256
                  .convert(Uint8List.sublistView(raw[locale]!, start,
                      (start + 8 * _mib).clamp(0, size)))
                  .toString(),
          'bytes': (start + 8 * _mib).clamp(0, size) - start,
        },
    ];
  }

  Map<String, Object?> get manifest => {
        'project': 'p',
        'channel': 'production',
        'revision': revision,
        'schema': 2,
        'tokenAlgoVersions': [kMessageTokenAlgoVersion],
        'locales': {
          for (final l in bundles.keys)
            l: {
              'version': revision,
              'bundleHash': bundles[l]!.bundleHash,
              'url': _url(l, '/b/$l.json'),
              'bytes': declared[l] ?? raw[l]!.length,
              'parts': _parts(l),
            }..remove(omit[l]),
        },
      };

  http.Client client() => MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/manifest')) {
          if (req.headers['If-None-Match'] == '"$revision"') {
            log.add('manifest 304');
            return http.Response('', 304);
          }
          log.add('manifest ${req.url.query}');
          return http.Response(jsonEncode(manifest), 200,
              headers: {'etag': '"$revision"'});
        }
        final segments = req.url.pathSegments;
        final locale = segments[1].split('.').first;
        final part = segments.length == 3
            ? int.parse(segments[2].split('.').first)
            : null;
        log.add(part == null ? 'bundle $locale' : 'part $locale $part');
        final override = status[path];
        if (override != null) return http.Response('', override);
        var body = raw[locale]!;
        if (part != null) {
          final start = part * 8 * _mib;
          body = Uint8List.sublistView(
              body, start, (start + 8 * _mib).clamp(0, body.length));
        }
        if (flipped.contains(path)) {
          body = Uint8List.fromList(body)..[body.length ~/ 2] ^= 1;
        }
        return http.Response.bytes(body, 200);
      });

  DeliveryService delivery(BundleStore store) => DeliveryService(
        client: CdnClient(client()),
        store: store,
        manifestUrl: buildManifestUrl(Uri.parse('https://x'), 'p', 'production'),
      );
}

/// A bundle of [locale] whose JSON is exactly [size] bytes.
Bundle _bundleOf(String locale, int size) {
  Bundle of(int chars) => Bundle.compute(
        locale: locale,
        messages: {'greeting': 'x' * chars},
        tokenIndex: {messageTokenForValue(const TranslationText('Hello')): 'greeting'},
      );
  int bytes(Bundle b) => utf8.encode(jsonEncode(b.toJson())).length;
  final probe = of(1);
  return of(1 + size - bytes(probe));
}

/// Launch 1 with v2 published, then v3 changes `es` while the app is closed.
Future<_Origin> _publishV3AfterOneLaunch(BundleStore store,
    {List<String> declared = const ['en']}) async {
  final origin = _Origin({'en': _en, 'es': _bundle('es', 'Hola (v2)')}, '"v2"');
  expect(await _launch(origin, store, declared: declared), 'Hola (v2)');
  origin
    ..bundles = {'en': _en, 'es': _bundle('es', 'Hola (v3)')}
    ..etag = '"v3"'
    ..log.clear();
  return origin;
}

void main() {
  group('after a publish the app was closed for', () {
    test('an undeclared locale shows the new publish on the next launch',
        () async {
      final store = InMemoryBundleStore();
      final origin = await _publishV3AfterOneLaunch(store);

      expect(await _launch(origin, store), 'Hola (v3)');
      expect(origin.log, contains('bundle es'));
    });

    test('a declared locale shows the new publish too', () async {
      final store = InMemoryBundleStore();
      final origin =
          await _publishV3AfterOneLaunch(store, declared: const ['en', 'es']);

      expect(await _launch(origin, store, declared: const ['en', 'es']),
          'Hola (v3)');
    });

    test('the launch after that costs one 304 per refresh and no bundle',
        () async {
      final store = InMemoryBundleStore();
      final origin = await _publishV3AfterOneLaunch(store);
      await _launch(origin, store);
      origin.log.clear();

      expect(await _launch(origin, store), 'Hola (v3)');
      expect(origin.log, ['manifest 304', 'manifest 304']);
    });

    test('without the network a declared locale serves its persisted bundle',
        () async {
      final store = InMemoryBundleStore();
      final origin =
          await _publishV3AfterOneLaunch(store, declared: const ['en', 'es']);
      final offline = MockClient((_) async => throw http.ClientException('x'));

      expect(
          await _launch(origin, store,
              declared: const ['en', 'es'], client: offline),
          'Hola (v2)');
    });
  });

  test('a store 0.2.0 left with the new etag beside the old pointer heals on '
      'the first launch', () async {
    final store = InMemoryBundleStore();
    final esOld = _bundle('es', 'Hola (v2)');
    await store.saveBundle(_en);
    await store.saveBundle(esOld);
    await store.saveState(
        'production',
        DeliveryState(manifestEtag: '"v3"', hashByLocale: {
          'en': _en.bundleHash,
          'es': esOld.bundleHash,
        }));
    final origin = _Origin({'en': _en, 'es': _bundle('es', 'Hola (v3)')}, '"v3"');

    expect(await _launch(origin, store), 'Hola (v3)');
    expect(origin.log.first, 'manifest 200');
  });

  group('DeliveryService.refresh', () {
    test('a 304 with every pointer current reads no bundle and writes no '
        'state', () async {
      final store = _CountingStore();
      final origin =
          _Origin({'en': _en, 'es': _bundle('es', 'Hola')}, '"v1"');
      final delivery = origin.delivery(store);
      await delivery.refresh(['en', 'es']);
      store
        ..bundleReads = 0
        ..stateWrites = 0;

      final result = await delivery.refresh(['en', 'es']);

      expect(origin.log.last, 'manifest 304');
      expect(result.changed, isEmpty);
      expect(result.locales, {'en', 'es'});
      expect(result.project, 'p');
      expect(store.bundleReads, 0);
      expect(store.stateWrites, 0);
    });

    test('a 304 lists the locales of the stored manifest', () async {
      final store = InMemoryBundleStore();
      final origin = _Origin(
          {'en': _en, 'es': _bundle('es', 'Hola'), 'fr': _bundle('fr', 'Salut')},
          '"v1"');
      final delivery = origin.delivery(store);
      await delivery.refresh(['en']);

      final result = await delivery.refresh(['en']);

      expect(origin.log.last, 'manifest 304');
      expect(result.locales, {'en', 'es', 'fr'});
    });

    test('a 200 fetches a bundle whose file is gone though its pointer is '
        'current', () async {
      final es = _bundle('es', 'Hola');
      final store = InMemoryBundleStore();
      await store.saveState('production',
          DeliveryState(hashByLocale: {'es': es.bundleHash}));
      final origin = _Origin({'es': es}, '"v1"');

      final result = await origin.delivery(store).refresh(['es']);

      expect(origin.log, ['manifest 200', 'bundle es']);
      expect(result.changed.keys, ['es']);
    });

    test('a stored manifest that does not parse sends no If-None-Match',
        () async {
      final store = InMemoryBundleStore();
      await store.saveState(
          'production',
          const DeliveryState(
              manifestEtag: '"v1"', manifest: {'locales': 'not a map'}));
      final origin = _Origin({'en': _en}, '"v1"');

      final result = await origin.delivery(store).refresh(['en']);

      expect(origin.log, ['manifest 200', 'bundle en']);
      expect(result.changed.keys, ['en']);
    });

    test('an etag is never stored beside a manifest it did not come with',
        () async {
      final store = InMemoryBundleStore();
      await store.saveState(
          'production', const DeliveryState(manifestEtag: '"v0"'));
      final origin = _Origin({'en': _en}, '"v1"', sendsEtag: false);

      await origin.delivery(store).refresh(['en']);

      final state = await store.loadState('production');
      expect(state.manifest, isNotNull);
      expect(state.manifestEtag, isNull);
    });

    test('a 200 without an etag to a conditional request stores no etag',
        () async {
      final store = InMemoryBundleStore();
      final origin = _Origin({'en': _en}, '"v1"');
      final delivery = origin.delivery(store);
      await delivery.refresh(['en']);
      final v2 = _Origin({'en': _bundle('en', 'Hi')}, '"v2"', sendsEtag: false);

      await v2.delivery(store).refresh(['en']);

      expect(v2.log.first, 'manifest 200 after "v1"');
      final state = await store.loadState('production');
      expect(state.manifest!['revision'], '"v2"');
      expect(state.manifestEtag, isNull);
    });

    test('a 304 to a request without a validator is a DeliveryException',
        () async {
      final delivery = DeliveryService(
        client: CdnClient(MockClient((_) async => http.Response('', 304))),
        store: InMemoryBundleStore(),
        manifestUrl: Uri.parse('https://x/v1/projects/p/manifest'),
      );

      await expectLater(
          delivery.refresh(['en']), throwsA(isA<DeliveryException>()));
    });
  });

  group('a schema=2 manifest (#3361)', () {
    late Bundle hi;

    setUpAll(() => hi = _bundleOf('hi', 33 * _mib));

    test('a language past 32 MiB comes by its parts and a smaller one whole',
        () async {
      final store = InMemoryBundleStore();
      final origin = _PartsOrigin({'en': _en, 'hi': hi}, 'v1');

      final result = await origin.delivery(store).refresh(['en', 'hi']);

      expect(origin.log, [
        'manifest channel=production&schema=2',
        'bundle en',
        for (var n = 0; n < 5; n++) 'part hi $n',
      ]);
      expect(result.changed.keys, ['en', 'hi']);
      expect(result.changed['hi']!.messages['greeting'], hi.messages['greeting']);
      expect((await store.loadState('production')).hashByLocale,
          {'en': _en.bundleHash, 'hi': hi.bundleHash});
    });

    test('a language of exactly 32 MiB still comes whole', () async {
      final at = _bundleOf('hi', 32 * _mib);
      final origin = _PartsOrigin({'hi': at}, 'v1');

      final result = await origin.delivery(InMemoryBundleStore()).refresh(['hi']);

      expect(origin.log, ['manifest channel=production&schema=2', 'bundle hi']);
      expect(result.changed.keys, ['hi']);
    });

    test('a language whose part fails keeps its previous bundle, the others '
        'are saved, and a 304 fetches its parts again', () async {
      final store = InMemoryBundleStore();
      final hiOld = _bundle('hi', 'Namaste (v1)');
      await _PartsOrigin({'en': _bundle('en', 'Hi (v1)'), 'hi': hiOld}, 'v1')
          .delivery(store)
          .refresh(['en', 'hi']);
      final origin = _PartsOrigin({'en': _en, 'hi': hi}, 'v2')
        ..flipped.add('/b/hi/2.part');

      final result = await origin.delivery(store).refresh(['en', 'hi']);

      expect(origin.log.last, 'part hi 2');
      expect(result.changed.keys, ['en']);
      expect(result.locales, {'en', 'hi'});
      var state = await store.loadState('production');
      expect(state.hashByLocale, {'en': _en.bundleHash, 'hi': hiOld.bundleHash});
      expect(await store.loadBundle('hi', hiOld.bundleHash), isNotNull);

      origin
        ..flipped.clear()
        ..log.clear();
      final again = await origin.delivery(store).refresh(['en', 'hi']);

      expect(origin.log, [
        'manifest 304',
        for (var n = 0; n < 5; n++) 'part hi $n',
      ]);
      expect(again.changed.keys, ['hi']);
      state = await store.loadState('production');
      expect(state.hashByLocale['hi'], hi.bundleHash);
    });

    test('a bundle that fails whole keeps its previous one and the others '
        'are saved', () async {
      final store = InMemoryBundleStore();
      final esOld = _bundle('es', 'Hola (v1)');
      await _PartsOrigin({'en': _bundle('en', 'Hi (v1)'), 'es': esOld}, 'v1')
          .delivery(store)
          .refresh(['es', 'en']);
      final origin = _PartsOrigin({'en': _en, 'es': _bundle('es', 'Hola')}, 'v2')
        ..status['/b/es.json'] = 404;

      final result = await origin.delivery(store).refresh(['es', 'en']);

      expect(origin.log, ['manifest channel=production&schema=2', 'bundle es', 'bundle en']);
      expect(result.changed.keys, ['en']);
      expect((await store.loadState('production')).hashByLocale,
          {'en': _en.bundleHash, 'es': esOld.bundleHash});
    });

    test('a 429 ends the refresh: the locales after it wait for the next one',
        () async {
      final store = InMemoryBundleStore();
      final old = {for (final l in ['en', 'es', 'fr']) l: _bundle(l, '$l v1')};
      await _PartsOrigin(old, 'v1').delivery(store).refresh(old.keys);
      final next = {for (final l in old.keys) l: _bundle(l, '$l v2')};
      final origin = _PartsOrigin(next, 'v2')..status['/b/es.json'] = 429;

      final result = await origin.delivery(store).refresh(['en', 'es', 'fr']);

      expect(origin.log, ['manifest channel=production&schema=2', 'bundle en', 'bundle es']);
      expect(result.changed.keys, ['en']);
      expect((await store.loadState('production')).hashByLocale, {
        'en': next['en']!.bundleHash,
        'es': old['es']!.bundleHash,
        'fr': old['fr']!.bundleHash,
      });

      origin
        ..status.clear()
        ..log.clear();
      await origin.delivery(store).refresh(['en', 'es', 'fr']);

      expect(origin.log, ['manifest 304', 'bundle es', 'bundle fr']);
    });

    test('an entry without parts or without bytes comes whole from its url',
        () async {
      final origin = _PartsOrigin(
          {'en': _en, 'es': _bundle('es', 'Hola')}, 'v1')
        ..declared['en'] = 33 * _mib
        ..omit['en'] = 'parts'
        ..omit['es'] = 'bytes';

      final result =
          await origin.delivery(InMemoryBundleStore()).refresh(['en', 'es']);

      expect(origin.log,
          ['manifest channel=production&schema=2', 'bundle en', 'bundle es']);
      expect(result.changed.keys, ['en', 'es']);
    });

    test('a url that does not parse fails its language alone, whole or by '
        'parts', () async {
      final store = InMemoryBundleStore();
      final esOld = _bundle('es', 'Hola (v1)');
      await _PartsOrigin({'es': esOld}, 'v1').delivery(store).refresh(['es']);
      final origin =
          _PartsOrigin({'hi': hi, 'es': _bundle('es', 'Hola'), 'en': _en}, 'v2')
            ..unparsable.addAll({'hi', 'es'});

      final result = await origin.delivery(store).refresh(['hi', 'es', 'en']);

      expect(origin.log, ['manifest channel=production&schema=2', 'bundle en']);
      expect(result.changed.keys, ['en']);
      expect((await store.loadState('production')).hashByLocale,
          {'es': esOld.bundleHash, 'en': _en.bundleHash});
    });

    test('a language declared past 128 MiB is refused before any part',
        () async {
      final store = InMemoryBundleStore();
      final origin = _PartsOrigin({'hi': hi, 'en': _en}, 'v1')
        ..declared['hi'] = 128 * _mib + 1;

      final result = await origin.delivery(store).refresh(['hi', 'en']);

      expect(origin.log, ['manifest channel=production&schema=2', 'bundle en']);
      expect(result.changed.keys, ['en']);
    });

    test('a language declared at exactly 128 MiB asks for its first part',
        () async {
      final origin = _PartsOrigin({'hi': hi}, 'v1')..declared['hi'] = 128 * _mib;

      await origin.delivery(InMemoryBundleStore()).refresh(['hi']);

      expect(origin.log, ['manifest channel=production&schema=2', 'part hi 0']);
    });
  });
}
