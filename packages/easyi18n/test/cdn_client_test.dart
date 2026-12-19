import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:easyi18n/src/contract/models/bundle.dart';
import 'package:easyi18n/src/contract/models/manifest.dart';
import 'package:easyi18n/src/delivery/cdn_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

Bundle esBundle() => Bundle.compute(
      locale: 'es',
      messages: {'greeting': 'Hola'},
      tokenIndex: {'tok': 'greeting'},
    );

void main() {
  final manifestUrl = Uri.parse('https://x/v1/projects/p/manifest');

  group('fetchManifest', () {
    test('200 → ManifestUpdated with parsed manifest + etag', () async {
      final bundle = esBundle();
      final manifest = Manifest(
        project: 'p',
        revision: '2026.01.01',
        locales: {
          'es': ManifestLocale(
              version: '2026.01.01',
              bundleHash: bundle.bundleHash,
              url: 'https://cdn/es.json'),
        },
      );
      final client = CdnClient(MockClient((req) async => http.Response(
            jsonEncode(manifest.toJson()),
            200,
            headers: {'etag': '"v1"'},
          )));
      final res = await client.fetchManifest(manifestUrl);
      expect(res, isA<ManifestUpdated>());
      res as ManifestUpdated;
      expect(res.etag, '"v1"');
      expect(res.manifest.locales['es']!.bundleHash, bundle.bundleHash);
    });

    test('304 → ManifestNotModified, and sends If-None-Match', () async {
      String? sentEtag;
      final client = CdnClient(MockClient((req) async {
        sentEtag = req.headers['if-none-match'];
        return http.Response('', 304);
      }));
      final res = await client.fetchManifest(manifestUrl, etag: '"v1"');
      expect(res, isA<ManifestNotModified>());
      expect(sentEtag, '"v1"');
    });

    test('non-200/304 → DeliveryException', () async {
      final client = CdnClient(MockClient((req) async => http.Response('x', 500)));
      expect(client.fetchManifest(manifestUrl),
          throwsA(isA<DeliveryException>()));
    });

    test('unknown tokenAlgoVersions → DeliveryException', () async {
      final manifest = Manifest(
        project: 'p',
        revision: 'r',
        tokenAlgoVersions: const ['m2'],
      );
      final client = CdnClient(MockClient(
          (req) async => http.Response(jsonEncode(manifest.toJson()), 200)));
      expect(client.fetchManifest(manifestUrl),
          throwsA(isA<DeliveryException>()));
    });
  });

  group('fetchBundle', () {
    final url = Uri.parse('https://cdn/es.json');

    test('200 + matching hash → Bundle', () async {
      final bundle = esBundle();
      final client = CdnClient(MockClient(
          (req) async => http.Response(jsonEncode(bundle.toJson()), 200)));
      final got = await client.fetchBundle(url,
          locale: 'es', expectedHash: bundle.bundleHash);
      expect(got.messages['greeting'], 'Hola');
    });

    test('hash mismatch → DeliveryException', () async {
      final bundle = esBundle();
      final client = CdnClient(MockClient(
          (req) async => http.Response(jsonEncode(bundle.toJson()), 200)));
      expect(
        client.fetchBundle(url, locale: 'es', expectedHash: 'deadbeef'),
        throwsA(isA<DeliveryException>()),
      );
    });

    test('future schemaVersion → DeliveryException', () async {
      final json = esBundle().toJson()..['schemaVersion'] = 999;
      final client = CdnClient(
          MockClient((req) async => http.Response(jsonEncode(json), 200)));
      expect(
        client.fetchBundle(url, locale: 'es', expectedHash: json['bundleHash'] as String),
        throwsA(isA<DeliveryException>()),
      );
    });

    test('non-200 → DeliveryException', () async {
      final client =
          CdnClient(MockClient((req) async => http.Response('', 404)));
      expect(
        client.fetchBundle(url, locale: 'es', expectedHash: 'x'),
        throwsA(isA<DeliveryException>()),
      );
    });

    test('inner locale != requested locale → DeliveryException', () async {
      // A self-consistent bundle that declares a different locale than the
      // manifest pointed us at must be rejected (otherwise it drives a silent
      // refetch loop and can smuggle an unsafe locale into the store).
      final fr = Bundle.compute(
        locale: 'fr',
        messages: {'greeting': 'Bonjour'},
        tokenIndex: {'tok': 'greeting'},
      );
      final client = CdnClient(MockClient(
          (req) async => http.Response(jsonEncode(fr.toJson()), 200)));
      expect(
        client.fetchBundle(url, locale: 'es', expectedHash: fr.bundleHash),
        throwsA(isA<DeliveryException>()),
      );
    });
  });

  group('response cap', () {
    test('a declared oversize body is rejected without buffering', () async {
      // MockClient.streaming lets the response lie about its size; the cap must
      // reject on the declared Content-Length before reading the stream.
      final client = CdnClient(MockClient.streaming((req, body) async {
        return http.StreamedResponse(
          Stream.value(utf8.encode('{}')),
          200,
          contentLength: 64 * 1024 * 1024,
        );
      }));
      expect(client.fetchManifest(manifestUrl),
          throwsA(isA<DeliveryException>()));
    });
  });

  group('a schema=2 manifest entry (#3361)', () {
    test('keeps bytes and parts through toJson, and one without them reads '
        'as before', () {
      final json = {
        'version': 'v',
        'bundleHash': 'h',
        'url': '/b/hi.json',
        'bytes': 9,
        'parts': [
          {'url': '/b/hi/0.part', 'sha256': 's0', 'bytes': 5},
          {'url': '/b/hi/1.part', 'sha256': 's1', 'bytes': 4},
        ],
      };
      final legacy = {'version': 'v', 'bundleHash': 'h', 'url': '/b/en.json'};

      expect(ManifestLocale.fromJson(json).toJson(), json);
      expect(ManifestLocale.fromJson(legacy).toJson(), legacy);
      expect(ManifestLocale.fromJson(legacy).parts, isNull);
    });
  });

  group('fetchBundleParts (#3361)', () {
    const mib = 1024 * 1024;
    final bundle = esBundle();
    final raw = utf8.encode(jsonEncode(bundle.toJson()));
    const cut = 40;
    final served = [
      Uint8List.sublistView(raw, 0, cut),
      Uint8List.sublistView(raw, cut),
    ];

    ManifestLocale entry({
      String? hash,
      int? bytes,
      List<int>? sizes,
      List<String>? shas,
    }) {
      final partBytes = sizes ?? [for (final p in served) p.length];
      return ManifestLocale(
        version: 'v',
        bundleHash: hash ?? bundle.bundleHash,
        url: '/b/es.json',
        bytes: bytes ?? raw.length,
        parts: [
          for (var n = 0; n < partBytes.length; n++)
            ManifestPart(
              url: '/b/es/$n.part',
              sha256: shas?[n] ??
                  (n < served.length
                      ? sha256.convert(served[n]).toString()
                      : '0' * 64),
              bytes: partBytes[n],
            ),
        ],
      );
    }

    (CdnClient, List<String>) origin(
        [Uint8List Function(int n, Uint8List body)? alter, int status = 200]) {
      final log = <String>[];
      final client = CdnClient(MockClient((req) async {
        log.add(req.url.path);
        final n = int.parse(req.url.pathSegments.last.split('.').first);
        if (status != 200) return http.Response('', status);
        final body = n < served.length ? served[n] : Uint8List(8 * mib);
        return http.Response.bytes(alter == null ? body : alter(n, body), 200);
      }));
      return (client, log);
    }

    test('joins the parts, resolved against the manifest URL, and verifies '
        'the bundle', () async {
      final (client, log) = origin();

      final got =
          await client.fetchBundleParts(manifestUrl, entry(), locale: 'es');

      expect(got.messages['greeting'], 'Hola');
      expect(got.bundleHash, bundle.bundleHash);
      expect(log, ['/b/es/0.part', '/b/es/1.part']);
    });

    test('a part shorter than its bytes is refused', () async {
      final (client, _) = origin((n, b) =>
          n == 1 ? Uint8List.sublistView(b, 0, b.length - 1) : b);

      await expectLater(
          client.fetchBundleParts(manifestUrl, entry(), locale: 'es'),
          throwsA(isA<DeliveryException>()
              .having((e) => e.message, 'message', contains('part 1'))));
    });

    test('a part shorter than its bytes is refused even when the manifest '
        'gives its sha256', () async {
      final (client, _) = origin();

      await expectLater(
          client.fetchBundleParts(manifestUrl,
              entry(sizes: [cut + 1, raw.length - cut - 1]), locale: 'es'),
          throwsA(isA<DeliveryException>()
              .having((e) => e.message, 'message', contains('part 0'))));
    });

    test('a part declared below zero bytes is refused before any request',
        () async {
      final (client, log) = origin();

      await expectLater(
          client.fetchBundleParts(
              manifestUrl, entry(sizes: [raw.length + 1, -1]), locale: 'es'),
          throwsA(isA<DeliveryException>()));
      expect(log, isEmpty);
    });

    test('a part of zero bytes is asked for', () async {
      final (client, log) = origin();

      await expectLater(
          client.fetchBundleParts(
              manifestUrl, entry(sizes: [0, raw.length]), locale: 'es'),
          throwsA(isA<DeliveryException>()));
      expect(log, ['/b/es/0.part']);
    });

    test('a part is read no further than its bytes', () async {
      var pulled = 0;
      Stream<List<int>> endless() async* {
        while (true) {
          pulled += 1024;
          yield Uint8List(1024);
        }
      }

      final client = CdnClient(MockClient.streaming(
          (req, _) async => http.StreamedResponse(endless(), 200)));

      await expectLater(
          client.fetchBundleParts(manifestUrl, entry(), locale: 'es'),
          throwsA(isA<DeliveryException>()));
      expect(pulled, lessThanOrEqualTo(2048));
    });

    test('a part that does not give its sha256 is refused', () async {
      final (client, _) = origin();

      await expectLater(
          client.fetchBundleParts(manifestUrl,
              entry(shas: [sha256.convert(served[0]).toString(), '0' * 64]),
              locale: 'es'),
          throwsA(isA<DeliveryException>()
              .having((e) => e.message, 'message', contains('sha256'))));
    });

    test('parts that give their sha256 must still give the bundleHash',
        () async {
      final (client, _) = origin();

      await expectLater(
          client.fetchBundleParts(manifestUrl, entry(hash: 'deadbeef'),
              locale: 'es'),
          throwsA(isA<DeliveryException>()
              .having((e) => e.message, 'message', contains('hash mismatch'))));
    });

    test('a 429 on a part carries its status', () async {
      final (client, _) = origin(null, 429);

      await expectLater(
          client.fetchBundleParts(manifestUrl, entry(), locale: 'es'),
          throwsA(isA<DeliveryException>()
              .having((e) => e.status, 'status', 429)));
    });

    test('a part declared past 8 MiB is refused before any request',
        () async {
      final (client, log) = origin();

      await expectLater(
          client.fetchBundleParts(
              manifestUrl, entry(bytes: 8 * mib + 1, sizes: [8 * mib + 1]),
              locale: 'es'),
          throwsA(isA<DeliveryException>()));
      expect(log, isEmpty);
    });

    test('a part of exactly 8 MiB is asked for', () async {
      final (client, log) = origin();

      await expectLater(
          client.fetchBundleParts(manifestUrl,
              entry(bytes: 8 * mib, sizes: [8 * mib], shas: ['0' * 64]),
              locale: 'es'),
          throwsA(isA<DeliveryException>()));
      expect(log, ['/b/es/0.part']);
    });

    test('parts that do not add up to its bytes are refused before any '
        'request', () async {
      final (client, log) = origin();

      await expectLater(
          client.fetchBundleParts(manifestUrl, entry(bytes: raw.length + 1),
              locale: 'es'),
          throwsA(isA<DeliveryException>()));
      expect(log, isEmpty);
    });

    test('an entry without parts is refused before any request', () async {
      final (client, log) = origin();
      final whole = ManifestLocale(
          version: 'v', bundleHash: bundle.bundleHash, url: '/b/es.json');

      await expectLater(
          client.fetchBundleParts(manifestUrl, whole, locale: 'es'),
          throwsA(isA<DeliveryException>()));
      expect(log, isEmpty);
    });
  });
}
