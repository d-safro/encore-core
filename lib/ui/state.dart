import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:rxdart/rxdart.dart';

import '../core/settings.dart';
import '../data/local_files.dart' show isLocalFileId, localUriFor;
import '../data/ai.dart';
import '../data/events.dart' show playlistChangesProvider;
import '../data/account.dart' show accountProvider;
import '../data/library.dart';
import '../data/models.dart';
import '../data/resync.dart' show resyncsProvider;
import '../data/song_details.dart' show detailsChangedProvider;
import '../data/song_lyrics.dart';
import '../playback/handler.dart';

// ── Playback, for the UI ──
final mediaItemProvider = StreamProvider<MediaItem?>((ref) => audioHandler.mediaItem);
final playbackStateProvider = StreamProvider<PlaybackState>((ref) => audioHandler.playbackState);
final queueProvider = StreamProvider<List<MediaItem>>((ref) => audioHandler.queue);
final playerExtrasProvider = StreamProvider<PlayerExtras>(
  (ref) => audioHandler.extras.stream.startWith(audioHandler.currentExtras),
);

class PositionData {
  final Duration position, buffered, duration;
  const PositionData(this.position, this.buffered, this.duration);
}

final positionProvider = StreamProvider<PositionData>((ref) {
  final p = audioHandler.player;
  return Rx.combineLatest4<Duration, Duration, Duration?, MediaItem?, PositionData>(
    p.positionStream,
    p.bufferedPositionStream,
    p.durationStream,
    audioHandler.mediaItem,
    // (a browser doesn't know the length of a song that the server is still converting: then the song's own)
    (pos, buf, dur, item) => PositionData(pos, buf, dur ?? item?.duration ?? Duration.zero),
  );
});

/// The Song behind the current media item (with heart / rating / album ids).
final currentSongProvider = Provider<Song?>((ref) {
  ref.watch(mediaItemProvider);
  ref.watch(queueProvider);
  return audioHandler.currentSong;
});

extension HeartOf on WidgetRef {
  bool hearted(Song s) => watch(heartsProvider.select((m) => m[s.id])) ?? s.starred;
}

const _short = Duration(minutes: 3), _long = Duration(minutes: 15);

// ── Data for screens (re-fetched when the server / offline state changes) ──
/// Songs' details were fixed, here or elsewhere: asked for again, with what's on screen left up meanwhile.
void _followFixes(Ref ref) => ref.listen(detailsChangedProvider, (_, _) => ref.invalidateSelf());

final albumProvider = FutureProvider.autoDispose.family<Album, String>((ref, id) {
  ref.cacheFor(_short);
  _followFixes(ref);
  ref.watch(resyncsProvider); // "Resync with the server" (resync.dart): every list here is asked for again
  return ref.watch(repoProvider).album(id);
});
final artistProvider = FutureProvider.autoDispose.family<Artist, String>(
  (ref, id) {
    ref.cacheFor(_short);
    _followFixes(ref);
    ref.watch(resyncsProvider);
    return ref.watch(repoProvider).artist(id);
  },
);
final artistInfoProvider = FutureProvider.autoDispose.family<ArtistInfo, String>((ref, id) async {
  ref.cacheFor(_long);
  final repo = ref.watch(repoProvider);
  return repo.online ? repo.client!.artistInfo(id) : const ArtistInfo();
});
final topSongsProvider = FutureProvider.autoDispose.family<List<Song>, String>((ref, name) async {
  ref.cacheFor(_long);
  final repo = ref.watch(repoProvider);
  return repo.online ? repo.client!.topSongs(name) : const <Song>[];
});
final soundAlikeArtistsProvider = FutureProvider.autoDispose.family<List<Artist>, String>((ref, name) async {
  ref.cacheFor(_long);
  final ai = ref.watch(aiProvider);
  if (ai == null) return const <Artist>[];
  try {
    return await ai.similarArtists(name);
  } catch (_) {
    return const <Artist>[];
  }
});
final playlistProvider = FutureProvider.autoDispose.family<Playlist, String>(
  (ref, id) {
    ref.cacheFor(_short);
    ref.watch(playlistChangesProvider.select((c) => c.of(id))); // changed on the server (live updates): again
    _followFixes(ref);
    ref.watch(resyncsProvider);
    return ref.watch(repoProvider).playlist(id);
  },
);
/// The last answer is kept on the phone and shown at once on the next start, then replaced by the
/// server's (Home and the playlist list aren't blank while the server answers).
Stream<List<T>> _remembered<T>(
  Ref ref,
  String key,
  Future<List<T>> Function(Repo repo) fetch,
  Map<String, dynamic> Function(T) enc,
  T Function(Map<String, dynamic>) dec,
) async* {
  ref.cacheFor(_short);
  final repo = ref.watch(repoProvider);
  if (!repo.online) {
    yield await fetch(repo);
    return;
  }
  final k = 'shown:$key';
  var showed = false;
  final saved = prefs.getString(k);
  if (saved != null) {
    try {
      yield [for (final m in jsonDecode(saved) as List) dec((m as Map).cast<String, dynamic>())];
      showed = true;
    } catch (_) {}
  }
  try {
    final fresh = await fetch(repo);
    // (not while the device is changing accounts: the settings may be the other one's by now)
    if (!ref.read(accountProvider.notifier).changing) unawaited(prefs.setString(k, jsonEncode([for (final x in fresh) enc(x)])));
    yield fresh;
  } catch (_) {
    if (!showed) rethrow; // keep showing the saved copy rather than an error
  }
}

/// A smart playlist's rules (null: an ordinary playlist, or not Navidrome).
final playlistRulesProvider = FutureProvider.autoDispose.family<Map<String, dynamic>?, String>((ref, id) async {
  ref.cacheFor(_short);
  final repo = ref.watch(repoProvider);
  if (!repo.online) return null;
  try {
    return await repo.client!.playlistRules(id);
  } catch (_) {
    return null;
  }
});

final playlistsProvider = StreamProvider.autoDispose<List<Playlist>>((ref) {
  ref.watch(playlistChangesProvider.select((c) => c.all)); // one changed on the server (live updates): again
  ref.watch(resyncsProvider);
  return _remembered(ref, 'playlists', (r) => r.playlists(), (p) => p.toJson(), Playlist.fromJson);
});
final artistsProvider = FutureProvider.autoDispose<List<Artist>>((ref) {
  ref.cacheFor(_long);
  _followFixes(ref);
  ref.watch(resyncsProvider);
  return ref.watch(repoProvider).artists();
});
final genresProvider = FutureProvider.autoDispose<List<Genre>>((ref) {
  ref.cacheFor(_long);
  ref.watch(resyncsProvider);
  return ref.watch(repoProvider).genres();
});
final starredProvider = FutureProvider.autoDispose<SearchResult>((ref) {
  ref.cacheFor(_short);
  ref.watch(heartsProvider); // a heart changed anywhere (player, notification, car): fetch the list again
  _followFixes(ref);
  ref.watch(resyncsProvider);
  return ref.watch(repoProvider).starred();
});
final albumListProvider = StreamProvider.autoDispose.family<List<Album>, String>(
  (ref, type) {
    _followFixes(ref);
    ref.watch(resyncsProvider);
    return _remembered(ref, 'albums:$type', (r) => r.albums(type, size: 30), (a) => a.toJson(), Album.fromJson);
  },
);

/// What has been fetched of a genre so far: it can have tens of thousands of songs, so they come a page at a time.
class GenrePart<T> {
  const GenrePart(this.list, {this.whole = true, this.error});
  final List<T> list;
  final bool whole; // there's no more to get
  final Object? error; // why the last page didn't come
}

abstract class _GenrePages<T> extends AsyncNotifier<GenrePart<T>> {
  _GenrePages(this.genre);
  final String genre;
  static const _size = 200, _most = 500; // (500 is the most a server gives at once)
  int _round = 0; // goes up when the list starts over: a page asked for before that isn't added to it
  int _from = 0; // where the next page starts
  bool _loading = false;
  final _ids = <String>{};

  Future<List<T>> _page(Repo repo, int size, int offset);
  String _id(T x);

  @override
  Future<GenrePart<T>> build() async {
    ref.cacheFor(_long);
    _followFixes(ref);
    ref.watch(resyncsProvider);
    final repo = ref.watch(repoProvider);
    final round = ++_round;
    _loading = false;
    // as far as it had been scrolled when it's fetched again (a song's details were changed), so the place is kept
    final had = _from;
    var part = GenrePart<T>(const [], whole: false);
    var from = 0;
    do {
      final size = had > _size ? _most : _size;
      final page = await _page(repo, size, from);
      if (round != _round) return part; // (started over meanwhile: that one counts)
      if (from == 0) _ids.clear();
      from += page.length;
      part = _with(part.list, page, size);
    } while (!part.whole && from < had);
    _from = from;
    return part;
  }

  /// (a server that knows no pages gives the same songs again: that's all of them then)
  GenrePart<T> _with(List<T> list, List<T> page, int size) {
    final fresh = [for (final x in page) if (_ids.add(_id(x))) x];
    return GenrePart([...list, ...fresh], whole: page.length < size || fresh.isEmpty);
  }

  /// The next page. After one that didn't come only when asked [again], not at every turn of the wheel.
  Future<void> more({bool again = false}) async {
    final now = state.value;
    if (_loading || state.isLoading || now == null || now.whole || now.error != null && !again) return;
    final round = _round;
    _loading = true;
    if (now.error != null) state = AsyncData(GenrePart(now.list, whole: false));
    List<T>? page;
    Object? error;
    try {
      page = await _page(ref.read(repoProvider), _size, _from);
    } catch (e) {
      error = e;
    }
    if (!ref.mounted || round != _round) return;
    _loading = false;
    _from += page?.length ?? 0;
    state = AsyncData(page == null ? GenrePart(now.list, whole: false, error: error) : _with(now.list, page, _size));
  }
}

class GenreSongs extends _GenrePages<Song> {
  GenreSongs(super.genre);
  @override
  Future<List<Song>> _page(Repo repo, int size, int offset) => repo.songsByGenre(genre, size: size, offset: offset);
  @override
  String _id(Song x) => x.id;
}

class GenreAlbums extends _GenrePages<Album> {
  GenreAlbums(super.genre);
  @override
  Future<List<Album>> _page(Repo repo, int size, int offset) =>
      repo.albums('byGenre', size: size, offset: offset, genre: genre);
  @override
  String _id(Album x) => x.id;
}

final genreSongsProvider = AsyncNotifierProvider.autoDispose.family<GenreSongs, GenrePart<Song>, String>(GenreSongs.new);
final genreAlbumsProvider = AsyncNotifierProvider.autoDispose.family<GenreAlbums, GenrePart<Album>, String>(
  GenreAlbums.new,
);

/// A song's lyrics: the copy kept on this device for downloads and files on this device (offline, and as the
/// quick answer online), else looked up (song_lyrics.dart). An old saved copy is refreshed in the background.
final lyricsProvider = FutureProvider.autoDispose.family<Lyrics, String>((ref, id) async {
  ref.cacheFor(_long);
  final repo = ref.watch(repoProvider);
  final song = audioHandler.songs.firstWhere(
    (s) => s.id == id,
    orElse: () => Song(id: id, title: ''),
  );
  ref.watch(settingsProvider.select((s) => (s.onlineLyrics, s.lyricsSources.join(',')))); // other places to look
  final set = ref.read(settingsProvider);
  final local = isLocalFileId(id);
  var alive = true;
  ref.onDispose(() => alive = false);
  return songLyrics(
    song,
    LyricsAsk(
      server: lyricsServer(id, repo.client),
      client: repo.client,
      online: repo.online,
      sources: set.onlineLyrics ? set.lyricsSources : const [],
      localUri: local ? localUriFor(id) : null,
      keep: local || ref.read(downloadsProvider).files.containsKey(id),
    ),
    changed: () {
      if (alive) ref.invalidateSelf(); // refreshed in the background: show the new ones
    },
  );
});
final radiosProvider = FutureProvider.autoDispose<List<InternetRadio>>((ref) async {
  ref.cacheFor(_long);
  final repo = ref.watch(repoProvider);
  return repo.online ? repo.client!.radios() : const <InternetRadio>[];
});
