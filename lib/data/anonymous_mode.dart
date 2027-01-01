import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/painting.dart' show PaintingBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/anonymous.dart';
import '../core/platform.dart';
import '../core/settings.dart';
import '../playback/handler.dart';
import 'audiobooks.dart';
import 'book_downloads.dart';
import 'cover_cache.dart';
import 'device_playlists.dart';
import 'devices.dart';
import 'follows.dart';
import 'jam.dart';
import 'library.dart';
import 'library_pins.dart';
import 'online_art.dart';
import 'playlist_covers.dart';
import 'shows.dart';

// Anonymous mode: nothing you do in Encore is kept or shown to anyone while it's on, and what was downloaded in it is
// deleted when it ends.
//
// - Nothing is saved on the device: searches, the queue, places, settings, learned taste (core/anonymous.dart).
// - Nothing is sent that the server or a service would keep or show: plays, now playing, the queue, hearts, playlists,
//   your devices, a Jam (SubsonicClient.onlyAsks). The server still gets asked for the pages and songs themselves.
// - The system sees "Anonymous mode", not the song, and with it every program that reads it from there, such as the
//   ones for your Discord status (playback/quiet_handler.dart).
// - Downloads go in a folder of their own, deleted whole when it ends. The app closed in the middle of it: at the next
//   start ([deleteAnonymousLeftovers]).
//
// Ending it puts everything back as it was before: the queue, the settings, the downloads.

/// In the saved settings while the mode's folder may hold something.
const _leftovers = 'anonymousLeftovers';

Future<Directory> Function() anonymousDirectory = () async =>
    Directory(p.join((await getApplicationSupportDirectory()).path, 'anonymous'));

/// At start-up: what anonymous mode downloaded and didn't get to delete.
Future<void> deleteAnonymousLeftovers() async {
  if (prefs.getBool(_leftovers) != true) return;
  try {
    await emptyAnonymousCovers(always: true);
  } catch (_) {}
  if (await _deleteFolder()) await prefs.remove(_leftovers);
}

/// Deletes the mode's folder. Windows keeps a file that was just playing for a moment longer: tried a few times.
Future<bool> _deleteFolder() async {
  if (isWeb) return true;
  for (var i = 0; i < 6; i++) {
    try {
      final dir = await anonymousDirectory();
      if (await dir.exists()) await dir.delete(recursive: true);
      return true;
    } catch (e) {
      debugPrint("Encore: anonymous mode's folder isn't deleted yet: $e");
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }
  return false;
}

class AnonymousNotifier extends Notifier<bool> {
  @override
  bool build() => anonymous;

  /// It's being turned on or off: another tap meanwhile does nothing.
  bool get busy => _busy;
  bool _busy = false;

  /// Turns it on.
  Future<void> start() async {
    if (_busy || state) return;
    _busy = true;
    try {
      // as it is now is how it comes back
      await audioHandler.beforeAnonymous();
      // (a Jam shows its guests what plays)
      if (ref.read(jamProvider).active) {
        await ref.read(jamProvider.notifier).end().timeout(const Duration(seconds: 3), onTimeout: () {});
      }
      if (!isWeb) {
        final dir = await anonymousDirectory();
        await dir.create(recursive: true);
        anonymousFolder = dir.path;
        await prefs.setBool(_leftovers, true);
      }
      beginAnonymous();
      // what you play isn't looked up at other services either
      ref.read(settingsProvider.notifier).update({'onlineLyrics': false, 'onlineCovers': false});
      state = true; // (the devices' loop stops with it)
      unawaited(audioHandler.stopShowing());
      // (through the container: the devices themselves go by whether this is on)
      unawaited(ref.container.read(devicesProvider.notifier).bye());
    } finally {
      _busy = false;
    }
  }

  /// Turns it off: what was downloaded is deleted, and everything is as it was before. How many songs and books were
  /// deleted, and whether all of it is gone (if not, the rest goes at the next start).
  Future<({int downloads, bool all})> end() async {
    if (_busy || !state) return (downloads: 0, all: true);
    _busy = true;
    try {
      final gone = await _clean();
      endAnonymous();
      if (gone.all) await prefs.remove(_leftovers);
      audioHandler.forgetAnonymous();
      // what was changed in it was only in memory: read again from the disk
      ref.invalidate(settingsProvider);
      ref.invalidate(libraryPinsProvider);
      ref.invalidate(followsProvider);
      ref.invalidate(releasesProvider);
      ref.invalidate(showsPrefsProvider);
      ref.invalidate(devicePlaylistsProvider);
      ref.invalidate(playlistCoversProvider);
      ref.invalidate(jamProvider);
      ref.invalidate(bookDownloadsProvider);
      ref.invalidate(downloadsProvider);
      // (the queue plays from the downloads)
      ref.read(downloadsProvider);
      await ref.read(downloadsProvider.notifier).loaded.timeout(const Duration(seconds: 10), onTimeout: () {});
      state = false;
      unawaited(audioHandler.enterServer());
      return gone;
    } finally {
      _busy = false;
    }
  }

  /// The app is closing: what was downloaded goes now, and nothing else of it was kept.
  Future<void> quit() async {
    if (!state) return;
    if ((await _clean()).all) await keptPrefs.remove(_leftovers);
  }

  /// Stops what plays and deletes everything the mode put on this device.
  Future<({int downloads, bool all})> _clean() async {
    await audioHandler.leaveServer();
    try {
      await stopListening();
    } catch (_) {}
    final books = await ref.read(bookDownloadsProvider.notifier).forgetAnonymous();
    final songs = await ref.read(downloadsProvider.notifier).forgetAnonymous();
    final all = await _deleteFolder();
    try {
      await emptyAnonymousCovers();
    } catch (_) {}
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
    OnlineArt.forget();
    return (downloads: songs + books, all: all);
  }
}

/// Whether anonymous mode is on.
final anonymousProvider = NotifierProvider<AnonymousNotifier, bool>(AnonymousNotifier.new);
