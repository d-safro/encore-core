import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/platform.dart';
import '../core/settings.dart' show prefs;
import 'account.dart';
import 'library.dart';
import 'local_files.dart';
import 'models.dart';
import 'subsonic.dart';

/// Resync with the server (Settings › Server): this device ends up saying exactly what the server says.
///
/// 1. The copy of the library is made again: every song, album, artist and playlist, and each playlist's songs
///    in the server's order ([SyncNotifier.sync]).
/// 2. Downloads follow it: their titles, albums, track numbers and covers become the server's; a song that left
///    every collection you keep downloaded (taken out of a playlist, unhearted) goes from the device, and what
///    was added to one comes.
/// 3. Downloads of songs the server no longer has at all are listed, not deleted: a server that has lost a
///    drive for an hour says the same thing as one whose songs were deleted, so the person decides.
/// 4. Everything on screen is asked for again.

/// What a resync did. [error] set: nothing was changed.
class ResyncResult {
  const ResyncResult({
    this.error,
    this.songs = 0,
    this.albums = 0,
    this.playlists = 0,
    this.renamed = 0,
    this.removed = 0,
    this.started = 0,
    this.gone = const [],
  });
  final String? error;
  final int songs, albums, playlists;

  /// Downloads whose details (title, artist, album, track, cover) were different on the server.
  final int renamed;

  /// Downloads removed because they left every collection kept downloaded.
  final int removed;

  /// Downloads started for songs that joined one.
  final int started;

  /// Downloaded songs the server said it no longer has. Still on the device.
  final List<Song> gone;

  /// One line a part, for the person.
  List<String> get lines => [
    '${_n(songs, 'song')}, ${_n(albums, 'album')} and ${_n(playlists, 'playlist')} match the server.',
    if (renamed > 0) '${_n(renamed, 'download')} got ${renamed == 1 ? 'its' : 'their'} details from the server.',
    if (started > 0) '${_n(started, 'song')} added to what you keep downloaded ${started == 1 ? 'is' : 'are'} downloading.',
    if (removed > 0)
      '${_n(removed, 'download')} left what you keep downloaded and ${removed == 1 ? 'was' : 'were'} removed from the $deviceWord.',
  ];

  static String _n(int n, String what) => '$n ${n == 1 ? what : '${what}s'}';
}

/// Ids the server's library never lists: podcast episodes, audiobook files and music files on the device.
bool _notALibrarySong(String id) => isPodcastId(id) || isLocalFileId(id);

/// The downloads that go after a resync: on the device, in a kept collection [before] the sync and in none
/// [after] it, not picked one by one ([manual]), and still on the server ([onServer]; the ones that aren't are
/// asked about instead). A collection the new copy can't speak for (null [after]: the playlist or album itself is
/// gone) keeps what it had.
Set<String> leftKeptCollections({
  required Set<String> downloaded,
  required Map<String, Set<String>?> before,
  required Map<String, Set<String>?> after,
  required Set<String> manual,
  required Set<String> onServer,
}) {
  final was = {for (final ids in before.values) ...?ids};
  final now = {
    for (final k in {...before.keys, ...after.keys}) ...?(after[k] ?? before[k]),
  };
  return {
    for (final id in downloaded)
      if (was.contains(id) && !now.contains(id) && !manual.contains(id) && onServer.contains(id)) id,
  };
}

class ResyncState {
  const ResyncState({this.running = false, this.step = ''});
  final bool running;
  final String step;
}

class ResyncNotifier extends Notifier<ResyncState> {
  @override
  ResyncState build() => const ResyncState();

  void _step(String s) {
    if (ref.mounted) state = ResyncState(running: true, step: s);
  }

  /// At most this many downloads are asked about one by one (each is a request); the rest are left as they are.
  static const _askAtMost = 500;

  Future<ResyncResult> run() async {
    if (state.running) return const ResyncResult(error: 'A resync is already running');
    final c = ref.read(clientProvider);
    if (c == null || !ref.read(repoProvider).online) {
      return const ResyncResult(error: "Can't reach the server right now");
    }
    if (ref.read(syncProvider).running) return const ResyncResult(error: 'The library is being saved; try again in a moment');
    _step('Reading the library…');
    try {
      final db = ref.read(dbProvider);
      final downloads = ref.read(downloadsProvider.notifier);
      await downloads.loaded;
      final pins = ref.read(downloadsProvider).pins;
      final before = await db.keptSongIds(pins);

      // 1. the copy of the library, made again
      if (!await ref.read(syncProvider.notifier).sync()) {
        final why = ref.read(syncProvider).message;
        return ResyncResult(error: why.isEmpty ? "The library couldn't be read" : why);
      }
      // (signed out or switched servers meanwhile: that server's own sync takes over)
      if (!ref.mounted || ref.read(clientProvider) != c) return const ResyncResult(error: 'You switched servers meanwhile');

      // 2. downloads say what the server says
      _step('Downloads…');
      final renamed = await db.downloadsFollowLibrary();
      final onServer = await db.knownSongIds();

      // 3. downloads the copy doesn't know: the server is asked about each. "No such song" is the only answer
      //    that counts as gone; no answer at all leaves the download alone.
      final gone = <Song>[];
      final unknown = (await db.downloadsNotInLibrary()).where((s) => !_notALibrarySong(s.id)).toList();
      for (final s in unknown.take(_askAtMost)) {
        try {
          final now = await c.song(s.id);
          onServer.add(s.id);
          await db.updateDownload(now);
        } on SubsonicException catch (e) {
          if (e.code == 70) gone.add(s);
        } catch (_) {
          break; // the server went away: what's left stays as it is
        }
      }

      // what you keep downloaded: what joined it comes, what left it goes
      final started = await downloads.refreshPins();
      final left = leftKeptCollections(
        downloaded: ref.read(downloadsProvider).files.keys.toSet(),
        before: before,
        after: await db.keptSongIds(pins),
        manual: (prefs.getStringList('manualDownloads') ?? const <String>[]).toSet(),
        onServer: onServer,
      );
      if (left.isNotEmpty) await downloads.remove(left);

      // 4. every list on screen, asked for again
      ref.invalidate(repoProvider);
      final sizes = await Future.wait([db.songCount(), db.albums().then((a) => a.length), db.playlists().then((p) => p.length)]);
      return ResyncResult(
        songs: sizes[0],
        albums: sizes[1],
        playlists: sizes[2],
        renamed: renamed,
        removed: left.length,
        started: started,
        gone: gone,
      );
    } catch (e) {
      return ResyncResult(error: 'Resync stopped: $e');
    } finally {
      if (ref.mounted) state = const ResyncState();
    }
  }

  /// Removes the downloads the server no longer has (the person said so).
  Future<void> removeGone(List<Song> gone) => ref.read(downloadsProvider.notifier).remove(gone.map((s) => s.id));
}

final resyncProvider = NotifierProvider<ResyncNotifier, ResyncState>(ResyncNotifier.new);
