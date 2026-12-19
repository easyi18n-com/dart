/// Vendored, flat copy of the core `Manifest`/`ManifestLocale` (translation-API
/// contract). The runtime only reads a manifest (`fromJson` + fields), so this
/// drops freezed/json_serializable.
library;

import '../i18n/text_hash.dart' show kMessageTokenAlgoVersion;

/// One range of a bundle's bytes at its own immutable URL, in a `schema=2`
/// manifest (`publish-versioning.md` §12.9).
class ManifestPart {
  const ManifestPart({
    required this.url,
    required this.sha256,
    required this.bytes,
  });

  final String url;
  final String sha256;
  final int bytes;

  factory ManifestPart.fromJson(Map<String, dynamic> json) => ManifestPart(
        url: json['url'] as String,
        sha256: json['sha256'] as String,
        bytes: json['bytes'] as int,
      );

  Map<String, dynamic> toJson() => {'url': url, 'sha256': sha256, 'bytes': bytes};
}

/// One locale entry in a [Manifest]: the join between the editorial version
/// (CalVer, [version]) and the delivery artifact ([bundleHash] → immutable URL).
/// A `schema=2` manifest adds the bundle's [bytes] and its [parts]; a manifest
/// without them is downloaded whole from [url].
class ManifestLocale {
  const ManifestLocale({
    required this.version,
    required this.bundleHash,
    required this.url,
    this.bytes,
    this.parts,
  });

  final String version;
  final String bundleHash;
  final String url;
  final int? bytes;
  final List<ManifestPart>? parts;

  factory ManifestLocale.fromJson(Map<String, dynamic> json) => ManifestLocale(
        version: json['version'] as String,
        bundleHash: json['bundleHash'] as String,
        url: json['url'] as String,
        bytes: json['bytes'] as int?,
        parts: switch (json['parts']) {
          final List parts => [
              for (final p in parts)
                ManifestPart.fromJson((p as Map).cast<String, dynamic>()),
            ],
          _ => null,
        },
      );

  Map<String, dynamic> toJson() => {
        'version': version,
        'bundleHash': bundleHash,
        'url': url,
        'bytes': ?bytes,
        if (parts case final parts?) 'parts': [for (final p in parts) p.toJson()],
      };
}

/// The delivery manifest. A pointer per `(project, channel)`: each locale
/// carries `{version, bundleHash, url}`; the runtime compares `bundleHash` and
/// downloads the immutable bundle only when it changed.
///
/// [tokenAlgoVersions] declares which `messageToken` algorithm versions the
/// served bundles' `tokenIndex` keys use, so an SDK on a different algorithm
/// knows whether it can resolve source-as-key against this manifest.
class Manifest {
  const Manifest({
    required this.project,
    this.channel = 'production',
    required this.revision,
    this.tokenAlgoVersions = const [kMessageTokenAlgoVersion],
    this.locales = const {},
  });

  final String project;
  final String channel;
  final String revision;
  final List<String> tokenAlgoVersions;
  final Map<String, ManifestLocale> locales;

  factory Manifest.fromJson(Map<String, dynamic> json) => Manifest(
        project: json['project'] as String,
        channel: json['channel'] as String? ?? 'production',
        revision: json['revision'] as String,
        tokenAlgoVersions:
            (json['tokenAlgoVersions'] as List?)?.cast<String>() ??
                const [kMessageTokenAlgoVersion],
        locales: {
          for (final e in (json['locales'] as Map?)?.entries ??
              const <MapEntry<dynamic, dynamic>>[])
            e.key as String:
                ManifestLocale.fromJson((e.value as Map).cast<String, dynamic>()),
        },
      );

  Map<String, dynamic> toJson() => {
        'project': project,
        'channel': channel,
        'revision': revision,
        'tokenAlgoVersions': tokenAlgoVersions,
        'locales': {for (final e in locales.entries) e.key: e.value.toJson()},
      };
}
