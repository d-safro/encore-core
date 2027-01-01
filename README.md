<h1 align="center">encore_core</h1>

<p align="center">The shared heart of <a href="https://github.com/d-safro/encore">Encore</a>: everything the phone, desktop and web apps have in common.</p>

<p align="center">
  <a href="../../tags"><img alt="Latest tag" src="https://img.shields.io/github/v/tag/d-safro/encore-core?label=version"></a>
  <img alt="Flutter package" src="https://img.shields.io/badge/Flutter-package-02569b">
</p>

## What's in it

- **The server client:** Subsonic / OpenSubsonic, plus Conductor's extras.
- **The player:** queue, gapless, sound levelling (ReplayGain), crossfade and Automix, scrobbling, casting.
- **Downloads and offline mode,** lyrics included.
- **Resync with the server:** the copy of the library on the device, in the server's own order (songs, albums,
  artists, playlists and each playlist's songs, your liked songs), and the downloads, made to match the server
  to the letter; what the server no longer has leaves the device only once you've said yes
  (`lib/data/resync.dart`).
- **Search that forgives:** a misspelt word, a missing accent, a word too many; `artist:` `album:` `genre:`
  `year:` to narrow it down; songs by a line of their lyrics. The same rules as Conductor's own search, for the
  copy of the library on the device (offline, or a server that only finds exact words). The podcasts you follow
  and their episodes are found the same way (`lib/data/podcast_search.dart`).
- **Settings,** and sync between your devices.
- **Updates:** finding a new release on GitHub, downloading it with its checksum checked, and the update sheet
  (each app puts the new version in place with its own hook).
- **The screens and widgets both apps show.**
- **The startup animation:** the logo's e writes itself and the record blooms out around it, once, when the
  app is opened from nothing (`lib/ui/startup_animation.dart`).

It's a Flutter package, not an app. The apps take it from git at a tag:

| App | Repository |
|---|---|
| Phone and Wear OS | [d-safro/encore](https://github.com/d-safro/encore) |
| Linux and Windows | [d-safro/encore-desktop](https://github.com/d-safro/encore-desktop) |
| The browser (in the making) | d-safro/encore-web |

## The apps' hooks

encore_core never imports either app. Each app's `main()` calls `runEncore(host, args)` (`lib/run.dart`) with
its own `EncoreHost` (`lib/core/host.dart`), and the shared code asks that for what only one app has:

| Hook | Phone | Desktop |
|---|---|---|
| `appVersion`, `updateRepo` | its version, d-safro/encore | its version, d-safro/encore-desktop |
| `beforeStart`, `afterPrefs` | - | mpv, SQLite through FFI, MPRIS; the window |
| `startsHidden` | - | started with `--hidden`, in the tray: no startup animation |
| `afterPlayer` | the home-screen widget | the tray, saying goodbye to your devices on quit |
| `overrides` | its USB cable link for `usbLinkProvider` | - |
| `desktopShell`, `desktopSettings`, `songDragSource` | - | the window layout (sidebar, player bar, Now Playing), Settings › Desktop, drag and drop |
| `usbCard`, `downloading` | the USB cable card, Android's download notification | - |
| `sound` (`DesktopSound`) | - | mpv's equalizer, volume and output devices |
| `updates` (`UpdateInstaller`) | Android's installer | the archive swap; a .deb, .rpm or Arch package through the system's password window; the Flatpak through the computer's flatpak; the Windows setup program |
| `quitApp` | - | saves the queue and ends the app |

Every hook has a harmless default, so the shared code and its tests run without either app.

## In a browser

The same code runs as a web app (`flutter build web`, JavaScript or WebAssembly). A browser has no files,
folders or sockets, so `isWeb` (`lib/core/platform.dart`) leaves out what needs them:

| In a browser | Instead |
|---|---|
| The local database | SQLite as WebAssembly, kept in the browser: the web app sets sqflite's `databaseFactory` in its `beforeStart` |
| Requests to the server | the browser's own HTTP client (`newHttpClient`, `lib/data/net.dart`); a request with no answer counts as "can't reach the server" |
| Android's equalizer and loudness | the host's sound (`EncoreHost.sound`), as on the desktop |
| Downloads, saved covers and lyrics, music on the device | not there: the stores stay unopened |
| Notifications, background checks | none; new episodes and releases are looked for hourly while the page is open |
| The update check | none: a page is the newest version whenever it's opened |

New code that touches `dart:io` (files, `Platform`, `HttpClient`) still compiles for the web and fails only
when it runs there: put it behind `isWeb`, or behind a hook.

## Working on it

```bash
flutter pub get
flutter analyze
flutter test
```

The tests run on a computer, so they lay the app out as the desktop's. The phone's screens have their own run:
every page and menu drawn as the phone's, on a large, a common and a small phone, upright and sideways, failing
when anything overflows or throws. It reads the app's typeface from the phone app next to this folder
(`../encore`); `ENCORE_SHOTS` keeps a picture of each screen to look at.

```bash
flutter test --dart-define=ENCORE_FORM=phone test/phone
ENCORE_SHOTS=/tmp/phone flutter test --dart-define=ENCORE_FORM=phone test/phone
```

To try a change in an app, clone the app next to this folder and add a `pubspec_overrides.yaml` there:

```yaml
dependency_overrides:
  encore_core:
    path: ../encore-core
```

To release a change: bump `version:` in `pubspec.yaml`, commit, push, and tag it (`git tag v1.1.0 && git push
origin v1.1.0`). Then set `ref:` to the new tag in each app's `pubspec.yaml` and run `flutter pub get` there
(without the override) so its `pubspec.lock` records it.

The fonts (Inter) and icons are the apps' own (their `assets/`): the shared screens use them by name.
