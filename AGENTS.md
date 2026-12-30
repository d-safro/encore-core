# encore_core: notes for coding agents

The shared Flutter package of the Encore apps: phone + Wear OS (d-safro/encore), Linux + Windows
(d-safro/encore-desktop) and the browser (d-safro/encore-web). Server client (Subsonic/OpenSubsonic + Conductor's
`encore.*` extensions), player, downloads and offline, search, settings, sync, updates, and every shared screen.
Read README.md first. State: Riverpod. Routing: go_router.

## Hard rules
- **Never import an app.** Platform-specific needs go through `EncoreHost` (`lib/core/host.dart`), each hook with a
  harmless default, filled in by the app's `main()` → `runEncore(host, args)` (`lib/run.dart`).
- **Web-safe:** code that touches `dart:io` (File, Directory, Platform, HttpClient) goes behind `isWeb`
  (`lib/core/platform.dart`) or a hook. It compiles for web and fails only at run time there.
- **Any server:** detect Conductor features through `getOpenSubsonicExtensions`; with an older Conductor or
  Navidrome, hide the feature or grey it out with a line saying why.
- **Playback never plays two songs at once** (crossfade, Automix, transitions). Run
  `test/never_two_songs_test.dart` and `test/skip_test.dart` whenever `lib/playback/` changes.
- UI text is plain language; desktop says "Click", phone "Tap" (`isDesktop ? 'Click' : 'Tap'`). Respect Reduce
  motion and screen readers.
- Bump `version:` in `pubspec.yaml` in a PR that adds features. Apps consume tags (`vX.Y.Z`).

## Map
`lib/data/` (subsonic.dart client, library.dart + db.dart local copy, resync.dart, search_text.dart, requests.dart,
account.dart, jam.dart, link_import.dart, devices.dart, sync.dart, events.dart, updates.dart, …) ·
`lib/playback/` (handler.dart is the player; automix, transitions, cast/upnp, fetching = instant play, levelling) ·
`lib/ui/` (widgets.dart, actions.dart = song/album menus, screens/*, tab_bar.dart + tab_icons.dart = phone bottom
bar, startup_animation.dart, sound_wave.dart) · `lib/app.dart` (routes, theme) · `lib/core/` (host, platform,
settings, appearance).

## Checks (what CI runs)
```bash
flutter pub get && flutter analyze && flutter test
git clone --depth 1 https://github.com/d-safro/encore.git ../encore   # once: the phone typeface
flutter test --dart-define=ENCORE_FORM=phone test/phone               # every phone screen, three sizes, both ways
ENCORE_SHOTS=/tmp/phone flutter test --dart-define=ENCORE_FORM=phone test/phone   # keep a PNG of each
```
Test helpers: `test/support/fake_server.dart`, `test/fake_audio.dart`, `test/support/phone_rig.dart`.

## Trying a change in an app
In the app: `pubspec_overrides.yaml` with `dependency_overrides: encore_core: path: ../encore-core` (git-ignored).
Remove it and `flutter pub get` before committing the app.

## Writing
Commit subjects describe what a person sees; version in parentheses when bumped, e.g. "(encore_core 1.24.0)".
PR bodies: What this does / Checked / Not checked. Commit as `d-safro <330074961+d-safro@users.noreply.github.com>`.
