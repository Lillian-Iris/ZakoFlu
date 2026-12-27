# Architecture and layering rules

The app is organised by responsibility under `lib/src`:

| Layer | May depend on | Must not depend on |
|---|---|---|
| `models` | Dart/Flutter primitives, each other | `providers`, `services`, `widgets`, `screens` |
| `services` | `models`, other services, `utils` | `providers`, `widgets`, `screens` |
| `providers` | `models`, `services`, `utils` | `widgets`, `screens` |
| `utils` | `models`, Dart/Flutter APIs | `providers`, `widgets`, `screens` |
| `widgets` | `models`, `providers`, services, `utils`, `ui`, `navigation` | `screens` |
| `screens` | anything below it | — |

Rules that are easy to break are enforced by `tools/check_layering.py` in CI:

- Reusable widgets must not import concrete screens. Navigation belongs in
  `lib/src/navigation/app_navigator.dart`.
- Services and utilities must not import providers. Settings used by services
  live in `lib/src/models/` so both layers can read them.
- UI-only helpers that depend on providers or screens belong in
  `lib/src/ui/` or `lib/src/navigation/`, not in `utils/`.

Persisted preferences should go through `PreferencePersistence` in
`lib/src/services/preference_persistence.dart` (writes and reads), rather than
calling `SharedPreferences.getInstance()` directly. Services that need
preference keys should take them from a model, not from a provider class.

Global singletons that still exist and are intentionally process-wide:
`LogService.instance`, `DownloadService.instance`, `CacheService` static API,
`AudioPlayerService` / `PlaybackHistoryService` and `TranslationService`. Tests
inject their state with the existing `debugAppStateDirectoryProvider` and
platform fakes, or operate on temporary files.

## Branding and compatibility names

User-visible output uses the ZakoFlu name: the Android application ID is
`com.zakoflu.app`, exported logs are headed `=== ZakoFlu Logs ===`, log files
and temporary export/transcode folders use the `zakofu` prefix, and the HTTP
User-Agent is `ZakoFlu`.

The following identifiers stay as they are on purpose and should not be
renamed casually:

- Dart package `kikoeru_flutter`, Android namespace and Kotlin package
  `com.meteor.kikoeruflutter`, and platform channel names under
  `com.kikoeru.*`. These are internal integration identifiers shared with the
  upstream project; changing them is a separate migration.
- Hidden `.kikoflu-*` markers/lock files and the `Pictures/KikoFlu` image export
  folder. Existing user data and excerpted paths may already use these names.
- Upstream attribution (KikoFlu/GPL-3.0) in `AppLinks`, the about screen and
  localization files.
