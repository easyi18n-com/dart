import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../contract/i18n/text_hash.dart' show kMessageTokenAlgoVersion;
import '../contract/models/bundle.dart';
import '../contract/models/manifest.dart';

/// Raised when a delivery fetch fails in a way the caller should treat as "no
/// update available" (network error, bad status, or a content-integrity
/// violation). Hot-update is best-effort: the offline floor still serves.
class DeliveryException implements Exception {
  DeliveryException(this.message, {this.status});
  final String message;

  /// The HTTP status that failed the fetch, when one did.
  final int? status;
  @override
  String toString() => 'DeliveryException: $message';
}

/// Result of a conditional manifest fetch.
sealed class ManifestFetch {
  const ManifestFetch();
}

/// The manifest is unchanged since [etag] (HTTP 304).
class ManifestNotModified extends ManifestFetch {
  const ManifestNotModified();
}

/// The manifest changed; [manifest] is the new pointer, [etag] its validator.
class ManifestUpdated extends ManifestFetch {
  const ManifestUpdated(this.manifest, this.etag);
  final Manifest manifest;
  final String? etag;
}

/// Thin HTTP client for the delivery origin (CDN or backend-origin - the SDK is
/// agnostic, it only follows the URLs the manifest hands it). Injectable
/// [http.Client] so tests run against a `MockClient`.
class CdnClient {
  CdnClient(this._client);
  final http.Client _client;

  /// Upper bound on a delivery response body. The origin is only as trusted as
  /// the manifest author; an unbounded stream would otherwise OOM the client
  /// before the bundle hash can even be checked. A bundle past it comes in
  /// parts ([fetchBundleParts]).
  static const int maxResponseBytes = 32 * 1024 * 1024;

  /// Upper bounds of a bundle served in parts and of each part (§12.9 of
  /// `publish-versioning.md`).
  static const int _maxPartsBytes = 128 * 1024 * 1024;
  static const int _maxPartBytes = 8 * 1024 * 1024;

  /// GET [url] streaming into a buffer, aborting a body that declares or grows
  /// past [cap] instead of reading it whole.
  Future<http.Response> _getCapped(Uri url,
      {Map<String, String>? headers, int cap = maxResponseBytes}) async {
    final request = http.Request('GET', url);
    if (headers != null) request.headers.addAll(headers);
    final streamed = await _client.send(request);
    final declared = streamed.contentLength;
    if (declared != null && declared > cap) {
      // Rejecting before reading would otherwise leave the response stream
      // unlistened and leak the socket; cancel it explicitly.
      await streamed.stream.listen(null).cancel();
      throw DeliveryException('response too large ($declared bytes)');
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in streamed.stream) {
      builder.add(chunk);
      if (builder.length > cap) {
        throw DeliveryException('response exceeded $cap bytes');
      }
    }
    return http.Response.bytes(
      builder.takeBytes(),
      streamed.statusCode,
      headers: streamed.headers,
      request: request,
      reasonPhrase: streamed.reasonPhrase,
    );
  }

  /// Conditional GET of the manifest. Sends `If-None-Match: <etag>` when known
  /// so an unchanged manifest costs a cheap 304.
  ///
  /// Web caveat: freshness is driven by the **origin's** `cache-control` on the
  /// manifest response (it ships `no-cache`, so the browser revalidates on every
  /// poll and a publish reaches an open app within one interval). We do NOT set
  /// a request `cache-control` header: on web that is not a CORS-safelisted
  /// header, so it would trigger a preflight the delivery origin doesn't allow
  /// and the fetch would fail. `if-none-match` is only readable/effective off
  /// the web (the origin doesn't expose `etag` cross-origin), where it stays a
  /// cheap 304; on web the browser does its own revalidation.
  Future<ManifestFetch> fetchManifest(Uri url, {String? etag}) async {
    final http.Response res;
    try {
      res = await _getCapped(url, headers: {
        'if-none-match': ?etag,
      });
    } on DeliveryException {
      rethrow;
    } catch (e) {
      throw DeliveryException('manifest fetch failed: $e');
    }
    if (res.statusCode == 304) return const ManifestNotModified();
    if (res.statusCode != 200) {
      throw DeliveryException('manifest status ${res.statusCode}');
    }
    final Manifest manifest;
    try {
      manifest = Manifest.fromJson(
          jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>);
    } catch (e) {
      throw DeliveryException('manifest parse failed: $e');
    }
    // The SDK can only resolve source-as-key if the served tokenIndex uses an
    // algorithm version it understands.
    if (!manifest.tokenAlgoVersions.contains(kMessageTokenAlgoVersion)) {
      throw DeliveryException(
          'manifest tokenAlgoVersions ${manifest.tokenAlgoVersions} '
          'lacks $kMessageTokenAlgoVersion');
    }
    // Not the etag we sent: it validates the previous manifest, not this one.
    return ManifestUpdated(manifest, res.headers['etag']);
  }

  /// GET + verify one immutable bundle. Rejects an unknown future schema and a
  /// content address that does not match [expectedHash] (tamper / wrong object).
  Future<Bundle> fetchBundle(
    Uri url, {
    required String locale,
    required String expectedHash,
  }) async =>
      _verified(await _get(url, 'bundle'), locale, expectedHash);

  /// GET + verify the bundle of [entry] from its parts, each resolved against
  /// [base]: the declared sizes before the first request, each part's size
  /// and `sha256`, then the joined bytes as [fetchBundle] verifies a bundle.
  Future<Bundle> fetchBundleParts(
    Uri base,
    ManifestLocale entry, {
    required String locale,
  }) async {
    final (parts, bytes) = (entry.parts, entry.bytes);
    if (parts == null || bytes == null) {
      throw DeliveryException('$locale lists no parts');
    }
    if (bytes > _maxPartsBytes) {
      throw DeliveryException('$locale is $bytes bytes, past $_maxPartsBytes');
    }
    if (parts.any((p) => p.bytes < 0 || p.bytes > _maxPartBytes) ||
        parts.fold(0, (sum, p) => sum + p.bytes) != bytes) {
      throw DeliveryException('$locale parts do not make its $bytes bytes');
    }
    final joined = Uint8List(bytes);
    var at = 0;
    for (final (n, part) in parts.indexed) {
      // The manifest may give the sha256 of a body shorter than its bytes.
      final got = await _get(base.resolveUri(Uri.parse(part.url)),
          '$locale part $n', cap: part.bytes);
      if (got.length != part.bytes) {
        throw DeliveryException('$locale part $n is not ${part.bytes} bytes');
      }
      if (sha256.convert(got).toString() != part.sha256) {
        throw DeliveryException('$locale part $n sha256 mismatch');
      }
      joined.setRange(at, at + part.bytes, got);
      at += part.bytes;
    }
    return _verified(joined, locale, entry.bundleHash);
  }

  /// The body of a 200 to a GET of [url], at most [cap] bytes.
  Future<Uint8List> _get(Uri url, String what,
      {int cap = maxResponseBytes}) async {
    final http.Response res;
    try {
      res = await _getCapped(url, cap: cap);
    } on DeliveryException {
      rethrow;
    } catch (e) {
      throw DeliveryException('$what fetch failed: $e');
    }
    if (res.statusCode != 200) {
      throw DeliveryException('$what status ${res.statusCode}',
          status: res.statusCode);
    }
    return res.bodyBytes;
  }

  Bundle _verified(Uint8List bytes, String locale, String expectedHash) {
    final Bundle bundle;
    try {
      bundle = Bundle.fromJson(
          jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);
    } catch (e) {
      throw DeliveryException('bundle parse failed: $e');
    }
    // The bundle's own locale is folded into its content hash, so a
    // self-consistent bundle can still declare a locale other than the one the
    // manifest pointed us at. Reject the mismatch here: otherwise the store
    // keys the file by the wrong (or unsafe) locale while delivery records the
    // hash under the requested one, forcing a silent refetch on every refresh.
    if (bundle.locale != locale) {
      throw DeliveryException(
          'bundle locale "${bundle.locale}" != requested "$locale"');
    }
    if (bundle.schemaVersion > kBundleSchemaVersion) {
      throw DeliveryException(
          'bundle schemaVersion ${bundle.schemaVersion} > $kBundleSchemaVersion');
    }
    final computed = computeBundleHash(
      schemaVersion: bundle.schemaVersion,
      locale: bundle.locale,
      messages: bundle.messages,
      tokenIndex: bundle.tokenIndex,
    );
    if (computed != expectedHash || bundle.bundleHash != expectedHash) {
      throw DeliveryException('bundle hash mismatch for $locale');
    }
    return bundle;
  }
}
