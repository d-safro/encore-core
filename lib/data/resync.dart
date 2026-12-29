import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../playback/handler.dart';
import 'account.dart';
import 'library.dart';
import 'local_files.dart';
import 'models.dart';
import 'subsonic.dart';

/// "Resync with the server" (Settings › Server): everything on this device is made to match the server, to the
/// letter.
///
/// - The saved library (what's browsed and searched offline) becomes exactly what the server has, in the server's
///   own order: the songs, albums and artists, your liked songs, your playlists and each playlist's songs in the
///   playlist's order. All of it or nothing: when the server doesn't answer something, the copy stays as it was
///   ([SyncNotifier.syncExactly]).
/// - The downloads take the server's current details (a song renamed, moved to another album or given another
///   cover since it was downloaded).
/// - The collections kept downloaded (a playlist, an album, your liked songs, the whole library) get what's new in
///   them; a playlist that's gone from the server is no longer kept.
/// - Every list on screen is asked for again ([resyncsProvider]).
///
/// Nothing is deleted from the device by that. What it finds that the server no longer has (songs downloaded
/// here that are gone from the server, and songs downloaded for a kept collection they've since left) is listed
/// in the [ResyncReport], and taken off only by [ResyncNotifier.removeExtras], which the screen calls once you've
/// said yes to the count. So a server whose music drive isn't there for a moment can't empty the device.

/// How many times everything was resynced: the lists on screen watch it, and ask again when it goes up.
class ResyncsNotifier extends Notifier<int> {
  @override
  int build() => 0;
  void bump() => state++;
}

final resyncsProvider = NotifierProvider<ResyncsNotifier, int>(ResyncsNotifier.new);

/// What a resync found and did.
class ResyncReport {
  const ResyncReport({
    this.songs = 0,
    this.albums = 0,
    this.playlists = 0,
    this.updated = 0,
    this.downloading = 0,
    this.gone = const [],
    this.left = const [],
    this.unsure = 0,
  });

  /// What the server has, and the saved library now too.
  final int songs, albums, playlists;

  /// Downloads whose title, artist, album, place on it or cover changed on the server.
  final int updated;

  /// Songs new in a kept collection, now downloading.
  final int downloading;

  /// Downloaded here, and no longer on the server.
  final List<Song> gone;

  /// Downloaded here for a kept collection they're no longer in, and kept by nothing else.
  final List<Song> left;

  /// Downloads the server gave no answer about (they stay as they are).
  final int unsure;

  /// What could be taken off the device so it has only what the server has.
  int get extras => gone.length + left.length;

  /// One line saying what happened.
  String get summary {
    String n(int n, String one) => n == 1 ? '1 $one' : '$n ${one}s';
    return [
      'Matches the server: ${n(songs, 'song')}, ${n(albums, 'album')}, ${n(playlists, 'playlist')}',
      if (updated > 0) '${n(updated, 'download')} updated',
      if (downloading > 0) '${n(downloading, 'new song')} downloading',
    ].join(' · ');
  }
}

class ResyncState {
  const ResyncState({this.running = false, this.step = '', this.report, this.error});
  final bool running;

  /// What it's doing once the library itself is saved (until then [SyncState.message] says).
  final String step;
  final ResyncReport? report;
  final String? error;
}

class ResyncNotifier extends Notifier<ResyncState> {
  int _gen = 0; // goes up when you switch servers: a resync of the server you left says nothing here

  /// Takes songs out of the play queue (the player's own; a test has no player).
  static Future<void> Function(Set<String> ids) leaveQueue = (ids) async {
    final songs = audioHandler.songs;
    for (var i = songs.length - 1; i >= 0; i--) {
      if (ids.contains(songs[i].id)) await audioHandler.removeQueueItemAt(i);
    }
  };

  @override
  ResyncState build() {
    ref.watch(clientProvider); // another server or account: nothing is known
    _gen++;
    return const ResyncState();
  }

  /// Every list on screen is asked for again: whatever reads through [repoProvider], and the pages that keep a
  /// list of their own (they watch [resyncsProvider]).
  void _again() {
    ref.invalidate(repoProvider);
    ref.read(resyncsProvider.notifier).bump();
  }

  /// Makes this device match the server (see the top of this file). Returns what it found, or null when it
  /// couldn't ([ResyncState.error] says why): then nothing was changed.
  Future<ResyncReport?> run() async {
    if (state.running) return null;
    final gen = _gen;
    bool stale() => !ref.mounted || gen != _gen;
    void set(ResyncState s) {
      if (!stale()) state = s;
    }

    final c = ref.read(clientProvider);
    if (c == null || !ref.read(repoProvider).online) {
      set(const ResyncState(error: "The server can't be reached right now, so nothing was changed"));
      return null;
    }
    set(const ResyncState(running: true));
    var saved = false;
    try {
      final lib = await ref.read(syncProvider.notifier).syncExactly();
      if (lib == null || stale()) return null;
      saved = true;
      final db = ref.read(dbProvider);
      final dl = ref.read(downloadsProvider.notifier);

      set(const ResyncState(running: true, step: 'Checking downloads…'));
      // the server's current copy of every song that's on this device. The library and the playlists were just
      // fetched; a download that's in neither (an account with its own library) is asked for by itself
      final now = {for (final s in lib.extraSongs) s.id: s, for (final s in lib.songs) s.id: s};
      final gone = <Song>[];
      var unsure = 0;
      final seen = <String>{};
      final ask = [
        for (final s in await dl.mine())
          if (!isPodcastId(s.id) && !isLocalFileId(s.id) && !now.containsKey(s.id) && seen.add(s.id)) s,
      ];
      var away = false; // the server stopped answering: the rest aren't asked about, and stay as they are
      for (var i = 0; i < ask.length && !away; i += 8) {
        final batch = ask.skip(i).take(8).toList();
        await Future.wait([
          for (final s in batch)
            c.song(s.id).then<void>((fresh) => now[s.id] = fresh, onError: (Object e) {
              // "not found" is the server saying it's gone; anything else (no answer) is no answer
              if (e is SubsonicException && e.code == 70) {
                gone.add(s);
              } else {
                unsure++;
                if (e is! SubsonicException || e is ServerAway) away = true;
              }
            }),
        ]);
        if (stale()) return null;
        if (away) unsure += ask.length - i - batch.length;
      }
      final updated = await db.refreshDownloads(now);

      set(const ResyncState(running: true, step: 'Checking what you keep downloaded…'));
      final lists = {for (final p in lib.playlists) 'playlist:${p.id}'};
      dl.dropPins(ref.read(downloadsProvider).pins.where((k) => k.startsWith('playlist:') && !lists.contains(k)).toList());
      final downloading = await dl.refreshPins();
      final goneIds = {for (final s in gone) s.id};
      final left = [...?await dl.leftoverDownloads()]..removeWhere((s) => goneIds.contains(s.id));
      if (stale()) return null;

      _again(); // every list on screen
      dl.resume(); // the covers and lyrics kept with the downloads follow
      final report = ResyncReport(
        songs: lib.songs.length,
        albums: lib.albums,
        playlists: lib.playlists.length,
        updated: updated,
        downloading: downloading,
        gone: gone,
        left: left,
        unsure: unsure,
      );
      set(ResyncState(report: report));
      return report;
    } catch (e) {
      set(
        ResyncState(
          error: saved
              ? "The library matches the server now, but the downloads couldn't be checked: $e"
              : "Couldn't resync, so nothing was changed: $e",
        ),
      );
      if (saved && !stale()) _again();
      return null;
    } finally {
      if (!stale() && state.running) state = const ResyncState();
    }
  }

  /// Takes off this device what the last resync found that the server no longer has ([ResyncReport.gone] and
  /// [ResyncReport.left]): the files, and the gone songs' places in the queue. Returns how many songs went.
  Future<int> removeExtras() async {
    final r = state.report;
    if (r == null || r.extras == 0) return 0;
    final gone = {for (final s in r.gone) s.id};
    final ids = {...gone, for (final s in r.left) s.id};
    await ref.read(downloadsProvider.notifier).remove(ids);
    if (gone.isNotEmpty) await leaveQueue(gone);
    await ref.read(dbProvider).setLeftovers(const {});
    if (ref.mounted) {
      state = ResyncState(
        report: ResyncReport(
          songs: r.songs,
          albums: r.albums,
          playlists: r.playlists,
          updated: r.updated,
          downloading: r.downloading,
          unsure: r.unsure,
        ),
      );
    }
    return ids.length;
  }
}

final resyncProvider = NotifierProvider<ResyncNotifier, ResyncState>(ResyncNotifier.new);
