# Changelog

## 1.1.0

- A language whose bundle passes 32 MiB now reaches the app. The SDK asks
  for the manifest with `schema=2`, which lists that bundle with its parts
  of 8 MiB, downloads it part by part up to 128 MiB, and checks each part's
  `sha256` and then the bundle's hash before it replaces the stored one.
  A bundle of 32 MiB or less still comes whole, from the same URL as
  before. An origin that ignores `schema=2` answers the manifest it always
  did, and the SDK reads it as before. Version 1.0.2 does not see such a
  language: the manifest it asks for leaves it out, and the app keeps the
  translation it had. (#3361)
- A language that fails to download keeps its previous translation, and
  the other languages still update. A refresh used to stop at the first
  failure and save none of them. A 429 from the origin ends the refresh;
  the languages after it update on the next one. `DeliveryException.status`
  carries the HTTP status that failed a fetch. (#3361)
- `tr()` of a plural whose `=N` selector holds a very long number computes
  its token in linear time: 256,000 digits took about 4 s. The token does
  not change. (#3167)

## 1.0.2

- `tr()` keeps the spaces at the start and end of its source once the
  message is published, in every language. A sentence built from
  `tr('The models ')`, a value and `tr(' can translate with.')` used to read
  "The modelsDemo appcan translate with." after publishing, because the
  bundle stores each message trimmed. The resolver now puts the source's
  outer whitespace back around the translated text, arguments included.
  Tokens and published bundles do not change. (#2836)
- `tr()` finds the translation of a source where a combining mark that
  Unicode 18 assigns comes before other marks, such as U+1ADE followed by
  U+0316 U+0301. The SDK normalized with the `unorm_dart` version the app
  resolved, and 0.3.3 (Unicode 18) reorders those marks, so it computed
  another token than the backend, which normalizes with Unicode 17. The SDK
  now carries its own copy of the Unicode 17 table of `unorm_dart` 0.3.2 and
  no longer depends on `unorm_dart`. (#2989, #2996)

## 1.0.1

The code is that of 1.0.0. pub.dev lists
`https://github.com/easyi18n-com/dart`, which holds the source of the SDK
and the CLI, as its repository and issue tracker.

## 1.0.0

- `context.tr` called above the app's `Localizations`, as in the widget that
  builds `MaterialApp` (where `flutter create` leaves the home page title),
  now resolves in the locale the app runs in. It used to fall back to `en`,
  so that title stayed in English while the rest of the screen showed the
  translation. The scope reads the locale of the topmost `Localizations`
  under it after the frame; until that first read, it uses the device
  locales resolved against `Easyi18nScope.localesOf`, which is what
  `MaterialApp` picks by default. A `tr` below `MaterialApp` and
  `'src'.tr()` resolve as before. (#2472)
- That `context.tr` also follows a language switch made inside the app when
  nothing rebuilds the widget that called it, such as a title computed above
  the widget that holds the locale and builds `MaterialApp`. It used to keep
  the language the app had before the switch. Once a `tr` above
  `Localizations` has built, the scope reads the app's locale after every
  frame and rebuilds the readers above only when it changed. (#2491)
- A language the scope does not declare, such as the device's language
  under the `Easyi18nScope` that `setup` writes, now shows the latest
  publish after the app restarts. It used to keep the previous publish
  until the next one: the startup refresh saved the new manifest etag beside
  that language's old pointer, and every later check got a 304. The
  persisted state now keeps the manifest its etag validates
  (`DeliveryState.manifest`), a 304 is decided against it, and without it
  the SDK sends no `If-None-Match`, so a device 0.2.0 left in that state
  shows the latest publish on its first launch. A custom `BundleStore` that
  persists the state field by field should store `manifest` too; without it
  every launch fetches the whole manifest. On a 304, `RefreshResult.locales`
  now lists the stored manifest's locales and `RefreshResult.project` is its
  id, so a `workspace`/`slug` scope learns its capture endpoint on a launch
  whose manifest did not change. (#2490)
- An exact-number plural case (`=N`) past the range of an `int` no longer
  throws while a message is canonicalised. (#1923)

## 0.2.0

- `Easyi18nScope.localesOf(context)`: the locales the app can offer, as
  `Locale`s, for `MaterialApp.supportedLocales`. It is the scope's declared
  list plus every locale the delivery manifest advertises, and it registers
  the caller on the scope's notifier, so publishing a new language reaches
  `MaterialApp` without a rebuild of the app's code. `localeFromTag` parses a
  delivery tag (`pt-br`, `zh-hant`, `es-419`) with Flutter's subtag casing.
  This is what `easyi18n init` 0.13 wires; an app that hardcodes
  `supportedLocales` keeps working.
- The scope and `Easyi18nController.create` close the `http.Client` they
  built when disposed; an injected client is left open. Before this every
  unmounted scope kept a socket and the 15 s idle timer `dart:io` arms with
  it. (#1545, #1660, #1689)

## 0.1.1

**No behaviour change for an app already on 0.1.0.** The resolver, the ICU
canonicaliser and the bundle hashing are byte-identical, and the public API is
unchanged. This release re-syncs the vendored contract with `easyi18n_core`.

- The vendored CLDR plural table is now generated from Unicode's own cardinal
  plural rules instead of hand-listed, and its lookup honours a region before
  falling back to the language subtag (CLDR states `pt-PT` separately from
  `pt`). The SDK never reads this table itself — it is vendored for consumers
  outside this repo, and a delivered bundle carries rendered ICU rather than
  form maps — so nothing an app renders moves. (#486, #491, #496)
- Golden contract vectors extended: the served and parsed ICU plural recipes,
  the three previously unvectored recipes, adversarial cross-SDK cases, and key
  order where UTF-16 and code point ordering disagree. (#326, #455, #486)

## 0.1.0

- Initial runtime SDK: `Easyi18nScope` + `context.tr(source, args:)` /
  `'source'.tr()` source-as-key resolution.
- Offline floor from baked assets (`assets/easyi18n/{locale}.json`).
- Automatic hot-update from a delivery manifest (conditional `If-None-Match`,
  content-addressed immutable bundles, atomic swap with rebuild).
- Vendored, byte-parity contract (token + bundle hashing) gated by golden
  vectors and `tool/sync_contract.dart`.
