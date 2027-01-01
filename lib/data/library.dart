import 'dart:convert';
import '../core/platform.dart';
import 'dart:async';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show ValueNotifier, debugPrint, visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/anonymous.dart';
import '../core/settings.dart';
import 'account.dart';
import 'db.dart';
import 'keep_awake.dart';
import 'models.dart';
import 'saved_covers.dart';
import 'saved_lyrics.dart';
import 'search_text.dart';
import 'song_lyrics.dart';
import 'song_download.dart';
import 'local_link.dart';
import 'usb_link.dart';
import 'subsonic.dart';

late LibraryDb libraryDb; // opened in main() before runApp

final dbProvider = Provider<LibraryDb>((ref) => libraryDb);

// ── Network ──
final connectivityProvider = StreamProvider<List<ConnectivityResult>>((ref) async* {
  final c = Connectivity();
  yield await c.checkConnectivity();
  yield* c.onConnectivityChanged;
});

final onWifiProvider = Provider<bool>((ref) {
  final c = ref.watch(connectivityProvider);
  if (!c.hasValue && !c.hasError) return false; // still being asked: not known yet
  return countsAsWifi(c.value, computer: isDesktop);
});

/// Whether connection [r] is one to use freely (downloads with "Wi-Fi only" on, Wi-Fi streaming quality).
/// A phone has to say it's on Wi-Fi or Ethernet. A computer only has to not be on mobile data: there the
/// connection is often not named as either (no NetworkManager on Linux, so asking fails and [r] is null; a
/// VPN, a bridge or a tether as the main connection), and downloads then waited for Wi-Fi without end.
@visibleForTesting
bool countsAsWifi(List<ConnectivityResult>? r, {required bool computer}) {
  r ??= const [];
  if (r.contains(ConnectivityResult.wifi) || r.contains(ConnectivityResult.ethernet)) return true;
  if (!computer) return false;
  final none = r.isNotEmpty && r.every((e) => e == ConnectivityResult.none);
  return !none && !r.contains(ConnectivityResult.mobile);
}

/// No network at all.
final noNetworkProvider = Provider<bool>((ref) {
  final r = ref.watch(connectivityProvider).value;
  return r != null && (r.isEmpty || r.every((e) => e == ConnectivityResult.none));
});

/// Can the server be reached right now? Checked with a quick ping when the app starts, when the network
/// changes, after a request fails, and every 20 s while it's away (every 2 min while it's there). So when the
/// phone has internet but the server is away (Tailscale off, the laptop asleep), the app switches to what's on
/// the phone within seconds instead of waiting on every request.
class ServerReachNotifier extends Notifier<bool> {
  Timer? _timer;
  bool _checking = false;
  int _misses = 0; // pings in a row with no answer
  int _gen = 0; // goes up with each build: a ping through the old way to the server (closed) is dropped

  @override
  bool build() {
    ref.watch(clientProvider);
    ref.watch(connectivityProvider);
    _gen++;
    _checking = false;
    ref.onDispose(() => _timer?.cancel());
    Future.microtask(check);
    return true; // optimistic until the first ping answers
  }

  Future<void> check() async {
    final c = ref.read(clientProvider);
    if (c == null || ref.read(noNetworkProvider) || _checking) return;
    _checking = true;
    final gen = _gen;
    var ok = false;
    var refused = ref.read(loginRefusedProvider);
    try {
      await c.call('ping', const {}, null, const Duration(seconds: 6));
      ok = true;
      refused = false;
    } on LoginRefused {
      ok = refused = true;
    } on SubsonicException catch (e) {
      ok = e.code != 0; // the server answered (even "wrong password" means it's there)
    } catch (_) {
      ok = false;
    }
    if (gen != _gen || !ref.mounted) return; // the client changed meanwhile (its requests were cut off): not an answer
    _checking = false;
    ref.read(loginRefusedProvider.notifier).set(refused);
    _misses = ok ? 0 : _misses + 1;
    _timer?.cancel();
    // One ping with no answer is often just a slow first connection (Wi-Fi or a VPN waking up, a TLS handshake
    // when the app starts): look again in 3 s before saying "offline", so the app doesn't open offline for
    // nothing. Two in a row: offline, and look again every 20 s.
    if (ok || _misses >= 2) {
      if (state != ok) state = ok;
      // (a refused login seldom: servers count wrong passwords, and stop answering the right one too)
      _timer = Timer(refused ? const Duration(minutes: 5) : ok ? const Duration(minutes: 2) : const Duration(seconds: 20), check);
    } else {
      _timer = Timer(const Duration(seconds: 3), check);
    }
  }

  /// A request just failed with a network error: check now.
  void suspect() {
    if (state) check();
  }
}

/// The server refuses the login this device keeps: the password was changed on another device, mostly. Until the new
/// one is typed (ui/new_password.dart) the app is as offline, so what's on the device plays, plays are kept for later,
/// and the old password isn't tried over and over.
class LoginRefusedNotifier extends Notifier<bool> {
  @override
  bool build() {
    ref.watch(accountProvider); // a new login: not refused as far as is known
    return false;
  }

  void set(bool v) {
    if (state != v) state = v;
  }
}

final loginRefusedProvider = NotifierProvider<LoginRefusedNotifier, bool>(LoginRefusedNotifier.new);

extension CacheFor on Ref {
  /// Keep the answer for [d] after the last screen using it closes, so going back is instant.
  void cacheFor(Duration d) {
    final link = keepAlive();
    Timer? t;
    onCancel(() => t = Timer(d, link.close));
    onResume(() => t?.cancel());
    onDispose(() => t?.cancel());
  }
}

/// Hearts changed in this session, by song id: lists that were loaded earlier show the new state. What the server
/// says in answer to something asked since then is newer still (the heart was changed on another device): [heard].
class HeartsNotifier extends Notifier<Map<String, bool>> {
  static int _moment = 0;
  final _since = <String, int>{}; // the moment each was set

  @override
  Map<String, bool> build() {
    _since.clear();
    return const {};
  }

  void set(String id, bool on) {
    _since[id] = ++_moment;
    state = {...state, id: on};
  }

  /// To be noted when something is asked of the server, for [heard].
  int asking() => ++_moment;

  /// [songs] came in answer to what was asked at [asked] (see [asking]). [allLiked]: they're every song you like.
  /// (Songs still to come, "dz-", aside: their hearts ask for them, and lists don't say it.)
  void heard(Iterable<Song> songs, int asked, {bool allLiked = false}) {
    if (state.isEmpty) return;
    bool older(String id) => state.containsKey(id) && _since[id]! < asked && !id.startsWith('dz-');
    final now = {
      if (allLiked) for (final id in state.keys) if (older(id)) id: false,
      for (final s in songs) if (older(s.id)) s.id: allLiked || s.starred,
    }..removeWhere((id, on) => state[id] == on);
    if (now.isNotEmpty) state = {...state, ...now};
  }
}

final heartsProvider = NotifierProvider<HeartsNotifier, Map<String, bool>>(HeartsNotifier.new);

/// Ratings given in this session, by song id (0: taken off), for the lists loaded earlier; as [HeartsNotifier].
class RatingsNotifier extends Notifier<Map<String, int>> {
  final _since = <String, int>{};

  @override
  Map<String, int> build() {
    _since.clear();
    return const {};
  }

  void set(String id, int stars) {
    _since[id] = ++HeartsNotifier._moment;
    state = {...state, id: stars};
  }

  void heard(Iterable<Song> songs, int asked) {
    if (state.isEmpty) return;
    final now = {
      for (final s in songs)
        if (state.containsKey(s.id) && _since[s.id]! < asked) s.id: s.userRating ?? 0,
    }..removeWhere((id, stars) => state[id] == stars);
    if (now.isNotEmpty) state = {...state, ...now};
  }
}

final ratingsProvider = NotifierProvider<RatingsNotifier, Map<String, int>>(RatingsNotifier.new);

final serverReachableProvider = NotifierProvider<ServerReachNotifier, bool>(ServerReachNotifier.new);

/// Offline = switched to offline mode in settings, no network at all, or the server can't be reached or refuses the login.
final offlineProvider = Provider<bool>((ref) {
  if (ref.watch(settingsProvider.select((s) => s.offlineMode))) return true;
  if (ref.watch(loginRefusedProvider)) {
    ref.watch(serverReachableProvider); // (its check goes on: it's what notices that the login is right again)
    return true;
  }
  if (ref.watch(usbLinkProvider)) return false; // the server answers through the USB cable
  if (ref.watch(localLinkProvider)) return false; // or on the home network
  if (ref.watch(noNetworkProvider)) return true;
  return !ref.watch(serverReachableProvider);
});

/// Everything the screens read goes through here: the server when online, the local copy otherwise
/// (and as a fallback when the server can't be reached).
class Repo {
  Repo(this.client, this.db, this.offline, this.settings, {this.onNetworkError, this.hearts, this.ratings});
  final SubsonicClient? client;
  final LibraryDb db;
  final bool offline;
  final Settings settings;
  final void Function()? onNetworkError; // tells the reachability check to look again
  final HeartsNotifier? Function()? hearts; // hears what the server says is liked (null: this repo was replaced)
  final RatingsNotifier? Function()? ratings; // and how it's rated

  bool get online => client != null && !offline;

  Future<T> _either<T>(Future<T> Function(SubsonicClient c) remote, Future<T> Function() local) async {
    if (!online) return local();
    try {
      final asked = hearts?.call()?.asking();
      final got = await remote(client!);
      if (asked != null) {
        hearts?.call()?.heard(_songsIn(got), asked);
        ratings?.call()?.heard(_songsIn(got), asked);
      }
      return got;
    } on IOException {
      onNetworkError?.call();
      return local(); // no network, connection refused, TLS problems...
    } on TimeoutException {
      onNetworkError?.call();
      return local();
    } on http.ClientException {
      onNetworkError?.call();
      return local();
    } on ServerAway {
      onNetworkError?.call();
      return local(); // the proxy in front of it says it's away
    }
  }

  static Iterable<Song> _songsIn(Object? answer) => switch (answer) {
    Album a => a.songs,
    Playlist p => p.songs,
    SearchResult r => r.songs,
    List<Song> l => l,
    _ => const [],
  };

  String _orderFor(String type) => switch (type) {
    'newest' => 'created DESC',
    'alphabeticalByArtist' => 'artist_lc, year',
    'byYear' => 'year DESC',
    'frequent' => 'play_count DESC',
    'random' => 'RANDOM()',
    _ => 'pos, name_lc', // by name, as the server put them (it may read "The Beatles" as "Beatles")
  };

  Future<List<Album>> albums(String type, {int size = 50, int offset = 0, String? genre}) => _either(
    (c) => c
        .albumList(genre != null ? 'byGenre' : type, size: size, offset: offset, genre: genre)
        .then((l) => settings.showLookup ? l : l.where((a) => !a.isLookup).toList()),
    () => type == 'starred'
        ? db.starredAlbums()
        : type == 'recent' && genre == null
        ? _downloadedAlbums(size, offset)
        : db.albums(orderBy: _orderFor(type), limit: size, offset: offset, genre: genre),
  );

  /// Offline stand-in for "recently played": albums you have songs downloaded from, newest download first.
  Future<List<Album>> _downloadedAlbums(int size, int offset) async {
    final ids = {for (final (s, _, _) in await db.downloads()) if (s.albumId.isNotEmpty) s.albumId}.toList();
    final out = <Album>[];
    // (one that isn't in the copy of the library doesn't count: a page that isn't full is the last one)
    for (var i = 0; i < ids.length && out.length < offset + size; i += 100) {
      final some = ids.skip(i).take(100).toList();
      final byId = {for (final a in await db.albumsByIds(some)) a.id: a};
      out.addAll([for (final id in some) ?byId[id]]);
    }
    return out.skip(offset).take(size).toList();
  }

  /// [keep]: it's kept downloaded, so the copy of the library takes it as the server has it now (the next sync may
  /// be 12 hours away). The same for [playlist].
  Future<Album> album(String id, {bool keep = false}) => _either((c) async {
    final a = await c.album(id);
    if (keep) await _kept(() => db.keepAlbum(a));
    if (settings.showLookup) return a;
    return Album(
      id: a.id,
      name: a.name,
      artist: a.artist,
      artistId: a.artistId,
      coverArt: a.coverArt,
      genre: a.genre,
      year: a.year,
      songCount: a.songCount,
      duration: a.duration,
      starred: a.starred,
      inLibrary: a.inLibrary,
      created: a.created,
      userRating: a.userRating,
      songs: a.songs.where((s) => !s.isLookup).toList(),
    );
  }, () async => (await db.album(id)) ?? (throw Exception('This album isn\'t saved on the $deviceWord')));

  Future<List<Artist>> artists() => _either((c) => c.artists(), db.artists);

  Future<Artist> artist(String id) => _either((c) async {
    final a = await c.artist(id);
    if (settings.showLookup) return a;
    return Artist(
      id: a.id,
      name: a.name,
      coverArt: a.coverArt,
      starred: a.starred,
      inLibrary: a.inLibrary,
      albums: a.albums.where((x) => !x.isLookup).toList(),
    );
  }, () async => (await db.artist(id)) ?? (throw Exception('This artist isn\'t saved on the $deviceWord')));

  Future<List<Playlist>> playlists() => _either((c) => c.playlists(), db.playlists);

  /// (a copy that can't be written stops nothing: the next sync makes it anew)
  static Future<void> _kept(Future<void> Function() write) async {
    if (anonymous) return;
    try {
      await write();
    } catch (_) {}
  }

  Future<Playlist> playlist(String id, {bool keep = false}) => _either((c) async {
    final pl = await c.playlist(id);
    if (keep) await _kept(() => db.keepPlaylist(pl));
    return pl;
  }, () async {
    final pl = (await db.playlists()).firstWhere(
      (p) => p.id == id,
      orElse: () => throw Exception("This playlist isn't saved on the $deviceWord"),
    );
    // with its cover as the server last gave it: the picture is kept with the downloads, or in the picture cache
    return Playlist(
      id: pl.id,
      name: pl.name,
      comment: pl.comment,
      coverArt: pl.coverArt,
      songs: await db.playlistSongs(id),
    );
  });

  /// Search. Conductor's own search (encore.search) forgives a misspelt word itself. With any other server,
  /// what the copy of the library on this device finds (search_text.dart) is added to what the server found,
  /// so a misspelt word, a missing accent or `artist:` work there too. [lyrics] false: without the songs a
  /// server adds for the words in their lyrics (they're asked for on their own, [searchLyrics]).
  Future<SearchResult> search(String q, {bool lyrics = true}) => _either((c) async {
    if (await c.offers('encore.search')) return c.search(q, lyrics: lyrics);
    final query = SearchQuery.parse(q);
    var local = const SearchResult();
    try {
      local = await db.search(q);
    } catch (_) {} // (the copy can't be read: the server's answer alone)
    // filters mean nothing to such a server: it would look for the word "artist:queen"
    if (query.hasFilters) return local;
    return mergeSearch(await c.search(q), local);
  }, () => db.search(q));

  /// The songs whose lyrics have the words of [text], each with the line where. Asked of a server that can
  /// (Conductor's encore.search); otherwise, and offline, looked for in the lyrics kept with the downloads.
  Future<List<LyricFind<Song>>> searchLyrics(String text, {int count = 20}) => _either(
    (c) async => await c.offers('encore.search') ? c.searchLyrics(text, count: count) : _savedLyricFinds(text, count),
    () => _savedLyricFinds(text, count),
  );

  Future<List<LyricFind<Song>>> _savedLyricFinds(String text, int count) async {
    final store = savedLyrics, server = client?.creds.base;
    if (store == null || server == null) return const [];
    return store.find(server, [for (final (s, _, _) in await db.downloads()) s], text, limit: count);
  }

  Future<SearchResult> starred() => _either(
    (c) async {
      final asked = hearts?.call()?.asking();
      final got = await c.starred();
      if (asked != null) hearts?.call()?.heard(got.songs, asked, allLiked: true);
      return got;
    },
    () async =>
        SearchResult(songs: await db.starredSongs(), albums: await db.starredAlbums()),
  );

  Future<List<Genre>> genres() => _either((c) => c.genres(), () async {
    final albums = await db.albums();
    final m = <String, int>{};
    for (final a in albums) {
      if (a.genre.isNotEmpty) m[a.genre] = (m[a.genre] ?? 0) + 1;
    }
    final songs = await db.genreSongCounts();
    return m.entries.map((e) => Genre(e.key, songs[e.key] ?? 0, e.value)).toList()..sort((a, b) => a.name.compareTo(b.name));
  });

  Future<List<Song>> songsByGenre(String g, {int size = 200, int offset = 0}) => _either(
    (c) => c.songsByGenre(g, count: size, offset: offset),
    () => db.songsByGenre(g, limit: size, offset: offset),
  );

  Future<List<Song>> randomSongs({int size = 50, String? genre}) =>
      _either((c) => c.randomSongs(size: size, genre: genre), () async {
        // Offline: shuffle what's downloaded; only fall back to everything if nothing is.
        final downloaded = [for (final (song, _, _) in await db.downloads()) song];
        return (downloaded.isNotEmpty ? downloaded : await db.allSongs())..shuffle();
      }).then((l) => l.take(size).toList());

  /// Songs by id, in the same order: from the phone's copy first, the server for the rest.
  Future<List<Song>> resolveSongs(List<String> ids) async {
    final local = {for (final s in await db.songsByIds(ids)) s.id: s};
    final missing = ids.where((id) => !local.containsKey(id)).toList();
    if (missing.isNotEmpty && online) {
      for (var i = 0; i < missing.length; i += 8) {
        final batch = await Future.wait(
          missing.skip(i).take(8).map((id) => client!.song(id).then<Song?>((s) => s, onError: (_) => null)),
        );
        for (final s in batch.whereType<Song>()) {
          local[s.id] = s;
        }
      }
    }
    return [
      for (final id in ids)
        if (local[id] != null) local[id]!,
    ];
  }

  Future<List<Song>> allSongs({int size = 200, int offset = 0}) => _either(
    (c) => c
        .search('', songCount: size, offset: offset, artistCount: 0, albumCount: 0, client: 'Encore-sync')
        .then((r) => r.songs.where((s) => !s.isLookup).toList()),
    () => db.allSongs(limit: size, offset: offset),
  );
}

/// [first], then what only [more] has (the same song, album or artist isn't listed twice).
SearchResult mergeSearch(SearchResult first, SearchResult more) {
  List<T> both<T>(List<T> a, List<T> b, String Function(T) id) {
    final seen = {for (final x in a) id(x)};
    return [...a, for (final x in b) if (seen.add(id(x))) x];
  }

  return SearchResult(
    artists: both(first.artists, more.artists, (a) => a.id),
    albums: both(first.albums, more.albums, (a) => a.id),
    songs: both(first.songs, more.songs, (s) => s.id),
  );
}

final repoProvider = Provider<Repo>((ref) {
  // the one setting it goes by: any other (the speed, autoplay…) would have the page on screen asked for again
  ref.watch(settingsProvider.select((s) => s.showLookup));
  return Repo(
    ref.watch(clientProvider),
    ref.watch(dbProvider),
    ref.watch(offlineProvider),
    ref.read(settingsProvider),
    onNetworkError: () => ref.read(serverReachableProvider.notifier).suspect(),
    hearts: () => ref.mounted ? ref.read(heartsProvider.notifier) : null,
    ratings: () => ref.mounted ? ref.read(ratingsProvider.notifier) : null,
  );
});

// ── Library sync (local copy for offline browsing / search) ──
class SyncState {
  final bool running;
  final String message;
  final DateTime? last;
  const SyncState({this.running = false, this.message = '', this.last});
}

/// What a sync found on the server and saved: your library's songs, your playlists in the server's order, and
/// each playlist's songs in its own order.
class SyncedLibrary {
  const SyncedLibrary({
    this.songs = const [],
    this.extraSongs = const [],
    this.albums = 0,
    this.playlists = const [],
    this.playlistSongs = const {},
  });
  final List<Song> songs;

  /// Songs of your playlists that aren't in your library.
  final List<Song> extraSongs;
  final int albums;
  final List<Playlist> playlists;
  final Map<String, List<String>> playlistSongs;
}

/// A resync couldn't be exact (the server didn't answer something, or lists nothing): nothing was changed.
class SyncIncomplete implements Exception {
  SyncIncomplete(this.message);
  final String message;
  @override
  String toString() => message;
}

class SyncNotifier extends Notifier<SyncState> {
  int _gen = 0; // goes up when you switch servers: a sync of the server you left stops
  Future<void>? _busy; // the sync that's running
  Future<void>? _next; // the one after it ([syncAgain])

  @override
  SyncState build() {
    final gen = ++_gen;
    _next = null;
    ref.read(dbProvider).lastSync().then((d) {
      // (switched servers meanwhile, or signed out: this notifier is gone)
      if (ref.mounted && gen == _gen && !state.running) state = SyncState(last: d);
    });
    return const SyncState();
  }

  /// Downloads the whole library index. Uses its own client name so music-lookup never mixes
  /// songs you don't have into the offline copy.
  Future<void> sync() async {
    if (ref.read(clientProvider) == null || state.running) return;
    final gen = _gen;
    final run = _sync(exact: false);
    final busy = _busy = run.then<void>((_) {}, onError: (_) {});
    try {
      final got = await run;
      if (got != null) ref.read(downloadsProvider.notifier).refreshPins();
    } catch (e) {
      if (ref.mounted && gen == _gen) state = SyncState(message: 'Sync failed: $e', last: state.last);
    } finally {
      if (identical(_busy, busy)) _busy = null;
    }
  }

  /// Something changed on the server: the copy follows. A sync that's running may have read that part already, so then
  /// it's once more after it (once, however many changes wait for it).
  Future<void> syncAgain() => _busy == null ? sync() : _next ??= _afterThis();

  Future<void> _afterThis() async {
    final gen = _gen;
    await _over();
    if (!ref.mounted || gen != _gen) return; // (switched servers meanwhile: see [build])
    _next = null; // a change from here on isn't in the sync that starts now
    await sync();
  }

  /// No sync is running.
  Future<void> _over() async {
    while (_busy != null) {
      await _busy;
    }
  }

  /// The same, to the letter, for "Resync with the server" (resync.dart): the copy becomes exactly what the server
  /// has, or stays as it was. Where [sync] carries on past a playlist that won't load, this stops, and it won't take
  /// "no songs" from a server that had some for an answer (a music drive that isn't there right now). Waits for a
  /// sync that's running. Throws what went wrong; null when you switched servers meanwhile.
  Future<SyncedLibrary?> syncExactly() async {
    await _over();
    if (state.running) throw SyncIncomplete('A sync is already running');
    final run = _sync(exact: true);
    final busy = _busy = run.then<void>((_) {}, onError: (_) {});
    try {
      return await run; // (what went wrong is the caller's to say)
    } finally {
      if (identical(_busy, busy)) _busy = null;
    }
  }

  Future<SyncedLibrary?> _sync({required bool exact}) async {
    final c = ref.read(clientProvider);
    if (c == null) throw SyncIncomplete('Not signed in');
    const who = 'Encore-sync';
    final gen = _gen;
    // what this sync says goes to its own server's state only
    void set(SyncState s) {
      if (ref.mounted && gen == _gen) state = s;
    }

    // (a row the server lists twice, when the library changes between two pages, is kept once: where it came first)
    List<T> once<T>(List<T> all, String Function(T) id) {
      final seen = <String>{};
      return [for (final x in all) if (seen.add(id(x))) x];
    }

    final db = ref.read(dbProvider);
    final hearts = ref.read(heartsProvider.notifier);
    set(const SyncState(running: true, message: 'Artists…'));
    try {
      final artists = once((await c.artists()).where((a) => !a.isLookup).toList(), (a) => a.id);
      var albums = <Album>[];
      for (var off = 0; ; off += 500) {
        set(SyncState(running: true, message: 'Albums… ${albums.length}'));
        final page = await c.albumList('alphabeticalByName', size: 500, offset: off, client: who);
        albums.addAll(page.where((a) => !a.isLookup));
        if (page.length < 500) break;
      }
      albums = once(albums, (a) => a.id);
      var songs = <Song>[];
      for (var off = 0; ; off += 500) {
        set(SyncState(running: true, message: 'Songs… ${songs.length}'));
        final r = await c.search('', artistCount: 0, albumCount: 0, songCount: 500, offset: off, client: who);
        songs.addAll(r.songs.where((s) => !s.isLookup));
        if (r.songs.length < 500) break;
      }
      songs = once(songs, (s) => s.id);
      if (exact && songs.isEmpty && await db.songCount() > 0) {
        throw SyncIncomplete('The server lists no songs right now, so nothing was changed');
      }
      // what you liked, newest first as the server lists it (a server that won't say: by each one's own heart)
      List<String>? likedSongs, likedAlbums;
      try {
        final asked = hearts.asking();
        final liked = await c.starred();
        if (ref.mounted && gen == _gen) hearts.heard(liked.songs, asked, allLiked: true);
        likedSongs = [for (final s in liked.songs) s.id];
        likedAlbums = [for (final a in liked.albums) a.id];
      } catch (_) {
        if (exact) rethrow;
      }
      set(const SyncState(running: true, message: 'Playlists…'));
      final playlists = once(await c.playlists(), (p) => p.id);
      final plSongs = <String, List<String>>{};
      // songs of the playlists that aren't in the library (an account with its own library; a mix's or a friend's
      // songs): kept beside it, so the playlists are whole offline
      final extra = <String, Song>{};
      for (final (i, p) in playlists.indexed) {
        if (playlists.length > 5) set(SyncState(running: true, message: 'Playlists… ${i + 1} of ${playlists.length}'));
        List<Song> list;
        try {
          list = (await c.playlist(p.id)).songs;
        } catch (_) {
          // exact: a playlist that won't load stops it (the copy stays as it was). Otherwise it shouldn't stop the
          // whole sync: that playlist stays as the copy has it
          if (exact) rethrow;
          list = await db.playlistSongs(p.id);
        }
        plSongs[p.id] = list.map((s) => s.id).toList();
        for (final s in list) {
          if (!s.inLibrary && !s.isLookup) extra[s.id] = s;
        }
      }
      // switched to another server meanwhile: its library copy isn't this one (its own sync fills it)
      if (!ref.mounted || gen != _gen) return null;
      // songs that are in a collection kept downloaded now and not after this: see [DownloadsNotifier.matchPins]
      final pins = ref.read(downloadsProvider).pins;
      final before = {for (final k in pins) k: await db.pinSongIds(k)};
      await db.replaceLibrary(
        artists: artists,
        albums: albums,
        songs: songs,
        playlists: playlists,
        playlistSongs: plSongs,
        extraSongs: extra.values.toList(),
        likedSongs: likedSongs,
        likedAlbums: likedAlbums,
      );
      final left = <String>{};
      for (final k in pins) {
        left.addAll(before[k]!.difference(await db.pinSongIds(k)));
      }
      await db.addLeftovers(left);
      set(SyncState(message: '${songs.length} ${songs.length == 1 ? 'song' : 'songs'}, ${albums.length} ${albums.length == 1 ? 'album' : 'albums'} saved', last: DateTime.now()));
      return SyncedLibrary(
        songs: songs,
        extraSongs: extra.values.toList(),
        albums: albums.length,
        playlists: playlists,
        playlistSongs: plSongs,
      );
    } catch (_) {
      if (ref.mounted && gen == _gen) state = SyncState(last: state.last); // (the caller says what went wrong)
      rethrow;
    }
  }
}

final syncProvider = NotifierProvider<SyncNotifier, SyncState>(SyncNotifier.new);

// ── Offline downloads ──
/// The covers to keep for [songs]: each song's own, its album's and its artist's, and those of the
/// playlists any of them is in. [albums] / [artists]: id -> cover id; [playlistSongs]: playlist id -> song ids.
Set<String> coverIdsFor(
  List<Song> songs,
  Map<String, String> albums,
  Map<String, String> artists,
  Map<String, String> playlists,
  Map<String, Set<String>> playlistSongs,
) {
  final ids = <String>{};
  final have = <String>{};
  for (final s in songs) {
    have.add(s.id);
    ids.add(s.coverArt);
    ids.add(albums[s.albumId] ?? '');
    ids.add(artists[s.artistId] ?? '');
  }
  playlistSongs.forEach((pl, songIds) {
    if (songIds.any(have.contains)) ids.add(playlists[pl] ?? '');
  });
  return ids..removeWhere((id) => id.isEmpty || id.startsWith('file:'));
}

class DownloadsState {
  final Map<String, String> files; // song id -> local file path
  final Map<String, double> progress; // song id -> 0..1 while downloading
  final Set<String> pins; // collections kept downloaded: album:<id>, playlist:<id>, starred, library
  const DownloadsState({this.files = const {}, this.progress = const {}, this.pins = const {}});
  DownloadsState copy({Map<String, String>? files, Map<String, double>? progress, Set<String>? pins}) =>
      DownloadsState(files: files ?? this.files, progress: progress ?? this.progress, pins: pins ?? this.pins);
}

class DownloadsNotifier extends Notifier<DownloadsState> {
  StreamSubscription? _sub;

  // No duplicate files: the same recording that's in your library twice (album + compilation, a single and its
  // album...) is stored once, and every copy of it points at that file.
  final _copies = <String, List<(Song, String)>>{}; // artist|title -> (song, file) of what's on the phone
  final _inFlight = <String, List<Song>>{}; // artist|title -> downloading now
  final _waiting = <String, List<Song>>{}; // song id downloading -> other copies waiting for its file

  // "(2011 Remaster)" is the same recording; "(Radio Edit)", "(Live)", "(Acoustic Version)", "(… Mix)" aren't
  static final _remaster = RegExp(
    r'\((?![^)]*\b(live|version|edit|mix)\b)[^)]*(remaster|mono|stereo)[^)]*\)|\s-\s(?!.*\b(live|version|edit|mix)\b).*remaster.*$',
  );
  static String _norm(String x) => x
      .toLowerCase()
      .replaceAll(_remaster, '')
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .trim();
  static String _recording(Song s) => '${_norm(s.artist)}|${_norm(s.title)}';
  // an unknown length isn't the same length: two songs only share a file when both lengths agree
  static bool _sameLength(int? a, int? b) => a != null && b != null && (a - b).abs() <= 2;

  // Titles many different songs have, often by one artist: an Intro on every album, "Track 1", an Allegro.
  static final _commonTitle = RegExp(
    r'^((intro(duction)?|outro|interludes?|interludio|skits?|prelude|postlude|overture|segue|intermission|silence|'
    r'reprise|untitled|unknown|instrumental|bonus|hidden|track|title|song|part|pt|no|movement|opening|ending|closing|'
    r'main|end|titles?|theme|credits|the|finale|fugue|fuga|toccata|aria|recitativo?|recitative|chorus|sonata|trio|rondo|'
    r'scherzo|minuet|menuett?o?|sarabande|gigue|courante|allemande|gavotte|bourree|allegro|allegretto|adagio|andante|'
    r'andantino|largo|larghetto|lento|grave|moderato|presto|prestissimo|vivace|con|brio|ma|non|troppo|molto|assai|poco|'
    r'\d{1,2}|[ivx]+)( |$))*$',
  );
  // "(Live)", "- Demo": another evening's recording has the same name
  static final _oneOfMany = RegExp(r'(\(|\[|\s-\s).*\b(live|demo|take|outtake|alternate|rehearsal|sessions?)\b');
  static const _noArtist = {'', 'unknown', 'unknown artist', 'various', 'various artists', 'va'};

  /// Whether [a] and [b] are taken for the same recording (stored once, see above).
  @visibleForTesting
  static bool sameRecording(Song a, Song b) {
    if (_recording(a) != _recording(b) || !_sameLength(a.duration, b.duration)) return false;
    if (a.isrc.isNotEmpty && a.isrc == b.isrc) return true; // the recording's own code
    // two places on one album are two songs
    if (a.albumId.isNotEmpty && a.albumId == b.albumId && (a.disc, a.track) != (b.disc, b.track)) return false;
    // where the names say little, only that code tells
    return !_commonTitle.hasMatch(_norm(a.title)) &&
        !_oneOfMany.hasMatch(a.title.toLowerCase()) &&
        !_noArtist.contains(_norm(a.artist));
  }

  String? _copyOf(Song s) {
    for (final (song, path) in _copies[_recording(s)] ?? const <(Song, String)>[]) {
      // (in anonymous mode a song gets a file of its own, which goes with the mode, and is listed for that one only)
      if (anonymous && !isAnonymousFile(path)) continue;
      if (sameRecording(song, s)) return path;
    }
    return null;
  }

  String? _downloadingCopyOf(Song s) {
    for (final song in _inFlight[_recording(s)] ?? const <Song>[]) {
      if (anonymous && _queue[song.id]?.hidden != true) continue;
      if (sameRecording(song, s)) return song.id;
    }
    return null;
  }

  void _addCopy(Song s, String path) => (_copies[_recording(s)] ??= []).add((s, path));

  /// Another song becomes downloaded by pointing at a file we already have (takes no space).
  Future<void> _alias(Song s, String path) async {
    await ref.read(dbProvider).addDownload(s, path, 0);
    state = state.copy(files: {...state.files, s.id: path}, progress: {...state.progress}..remove(s.id));
    saveLyrics();
  }

  @override
  DownloadsState build() {
    // Built again (the same notifier) when you switch servers: start clean for that server's downloads.
    // The updates stream can be listened to only once, so that subscription stays for the notifier's life.
    // (not in a browser: nothing is downloaded there, and the plugin has no web side)
    if (!isWeb) _sub ??= FileDownloader().updates.listen(_onUpdate);
    _gen++;
    _disposed = false;
    _queue.clear();
    _running.clear();
    _cancel.clear();
    _shown.clear();
    _copies.clear();
    _inFlight.clear();
    _waiting.clear();
    _notTheirs.clear();
    _lyricsChecked.clear();
    ref.onDispose(() {
      _disposed = true; // switched to another server: stop, keeping what has arrived
      _retry?.cancel();
      _coverSoon?.cancel();
      _lyricsSoon?.cancel();
      _net?.close(force: true);
      _net = null; // closed: the next server's downloads get a new one
      keepAwake.tell('songs', 0);
    });
    // carry on when downloading becomes possible again, and stop (keeping what has arrived) when it isn't
    ref.listen(offlineProvider, (a, b) => b ? _pump() : resume());
    ref.listen(onWifiProvider, (a, b) => b ? resume() : _pump());
    ref.listen(settingsProvider.select((s) => s.downloadWifiOnly), (a, b) => _pump());
    ref.listen(clientProvider, (a, b) => resume());
    ref.listen(usbLinkProvider, (a, b) => resume()); // cable in: carry on through it; out: over the network
    loaded = _loadFiles().then((_) {
      _loadQueue();
      // after start-up settles (the first ping of the server)
      Future.delayed(const Duration(seconds: 3), resume);
    });
    return DownloadsState(pins: (prefs.getStringList('downloadPins') ?? const []).toSet());
  }

  /// Done once the saved downloads are known (the player waits for it before restoring the queue).
  Future<void> loaded = Future.value();

  /// Loads the saved downloads, dropping any whose file is gone or isn't audio (e.g. a server error page).
  Future<void> _loadFiles() async {
    // like _run: a server switch meanwhile (a new build) and what this finds belongs to the server left, so
    // it isn't mixed into the new server's downloads
    final gen = _gen;
    bool stale() => _disposed || gen != _gen;
    late final db = ref.read(dbProvider); // first read inside the try below (a test or early start may not have it yet)
    try {
      final rows = await db.downloads();
      if (stale()) return;
      // files replaced by smaller copies while the player was using them (an older Encore could also list
      // the file a song still has)
      final now = {for (final (_, path, _) in rows) path};
      for (final p in keptPrefs.getStringList('deleteLater') ?? const <String>[]) {
        try {
          if (!now.contains(p)) File(p).deleteSync();
        } catch (_) {}
      }
      keptPrefs.remove('deleteLater');
      final m = {for (final (song, path, _) in rows) song.id: path};
      final bad = <String>[];
      final ok = <String, bool>{};
      for (final e in m.entries) {
        if (!(ok[e.value] ??= await _isAudio(e.value))) bad.add(e.key);
      }
      if (stale()) return;
      final shared = <String, List<Song>>{};
      for (final (song, path, _) in rows) {
        if (ok[path] == true) (shared[path] ??= []).add(song);
      }
      shared.forEach((path, songs) {
        // the song the file was downloaded for; another that an older Encore wrongly took for the same one gets a
        // file of its own (see _loadQueue), and plays this one's until then
        final own = songs.where((s) => _downloadedFor(s, path)).firstOrNull;
        for (final s in songs) {
          own == null || identical(s, own) || sameRecording(own, s) ? _addCopy(s, path) : _notTheirs.add(s);
        }
      });
      for (final id in bad) {
        try {
          await File(m.remove(id)!).delete();
        } catch (_) {}
        if (stale()) return;
        await db.removeDownload(id);
      }
      if (stale()) return;
      state = state.copy(files: {...m, ...state.files});
    } catch (_) {}
  }

  /// Whether [path] was downloaded for [s]: it's named after it (the id, and the kbps of a smaller copy).
  static bool _downloadedFor(Song s, String path) {
    final name = p.basenameWithoutExtension(path);
    return name == s.id || name.startsWith('${s.id}-') && int.tryParse(name.substring(s.id.length + 1)) != null;
  }

  final _notTheirs = <Song>[]; // songs whose file is another song's

  /// A real song file: exists, isn't tiny, and doesn't start like a JSON / HTML / XML error reply.
  /// One quick look at the size for most files (this runs for every download at start-up); only
  /// small files, which is what an error reply would be, are opened.
  static Future<bool> _isAudio(String path) async {
    try {
      final f = File(path);
      final st = f.statSync();
      if (st.type == FileSystemEntityType.notFound) return false;
      final len = st.size;
      if (len < 8 * 1024) return false;
      if (len > 512 * 1024) return true;
      final raf = await f.open();
      try {
        final head = await raf.read(16);
        final first = head.firstWhere((b) => b > 32, orElse: () => 0);
        return first != 0x7B && first != 0x3C; // '{' or '<'
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  bool has(String id) => state.files.containsKey(id);

  // ── The download queue ──
  // Encore downloads songs itself (not through Android's download jobs) so that nothing is lost when a
  // download stops: the queue is saved, every song keeps what has arrived in a .part file, and when the app
  // is open again and can reach the server it carries on from the byte it reached (see resumableDownload).
  final _queue = <String, _Queued>{}; // song id -> what to fetch, in the order asked for
  final _running = <String>{};
  final _cancel = <String>{}; // running downloads to stop
  final _shown = <String, int>{}; // song id -> when its progress was last shown (ms)
  HttpClient? _net;
  Timer? _retry;
  bool _disposed = false;
  int _gen = 0; // goes up with each build (a server switch): downloads started before it stop
  static const _parallel = 3;
  static const _parallelCable = 6; // the server converting songs to Opus is what limits it then

  /// Where downloads are kept (each server and account in a folder of its own inside, see [_ownDir]).
  static Future<Directory> musicDir() async => Directory(p.join((await getApplicationSupportDirectory()).path, 'music'));

  /// This server's (and account's) folder: two accounts on one server have the same song ids, so one
  /// folder for all would let one account's "remove" delete the other's file. Named after its library file.
  String get _ownFolder => p.basenameWithoutExtension(ref.read(dbProvider).file);
  Future<Directory> _ownDir() async => Directory(p.join((await musicDir()).path, _ownFolder));

  /// The same for what's downloaded in anonymous mode.
  Directory _anonymousDir() => Directory(p.join(anonymousFolder!, 'music', _ownFolder));

  /// Downloads from before each had its own folder (Encore 1.10 and older) all sit in [musicDir] itself, and
  /// may be another account's download too: a file there stays while another library still lists it.
  Future<bool> _sharedFile(String path) async {
    if (p.dirname(path) != (await musicDir()).path) return false;
    return ref.read(dbProvider).otherLibraryHas(path);
  }

  void _loadQueue() {
    try {
      for (final j in jsonDecode(prefs.getString('downloadQueue') ?? '[]') as List) {
        final q = _Queued.fromJson((j as Map).cast<String, dynamic>());
        if (!has(q.song.id)) _queue[q.song.id] = q;
      }
    } catch (_) {}
    if (_notTheirs.isNotEmpty && !_disposed) {
      final set = ref.read(settingsProvider);
      for (final s in _notTheirs) {
        _queue[s.id] ??= _Queued(s, set.downloadFormat, set.downloadBitrate);
      }
      _notTheirs.clear();
    }
    for (final q in _queue.values) {
      (_inFlight[_recording(q.song)] ??= []).add(q.song);
    }
    if (_queue.isNotEmpty) {
      state = state.copy(progress: {...state.progress, for (final id in _queue.keys) id: state.progress[id] ?? 0});
    }
  }

  void _saveQueue() {
    if (_disposed) return;
    keptPrefs.setString('downloadQueue', jsonEncode([for (final q in _queue.values) if (!q.hidden) q.toJson()]));
  }

  /// [manual]: picked one by one (song menu), so switching off a collection never removes it.
  Future<void> download(List<Song> songs, {bool manual = false}) async {
    if (manual) {
      prefs.setStringList(
        'manualDownloads',
        {...prefs.getStringList('manualDownloads') ?? const <String>[], ...songs.map((s) => s.id)}.toList(),
      );
    }
    await loaded; // what's on the phone and what was still on its way
    await Repo._kept(() => ref.read(dbProvider).keepSongs(songs)); // found offline too, when they came after the last sync
    final s = ref.read(settingsProvider);
    final added = <String>[];
    for (final song in songs.where((x) => !x.isLookup && !has(x.id))) {
      if (_queue.containsKey(song.id)) continue; // already on its way
      final copy = _copyOf(song);
      if (copy != null) {
        await _alias(song, copy); // the same recording is already on the phone
        continue;
      }
      final twin = _downloadingCopyOf(song);
      if (twin != null) {
        (_waiting[twin] ??= []).add(song); // gets that file when it arrives
        continue;
      }
      _queue[song.id] = _Queued(song, s.downloadFormat, s.downloadBitrate, hidden: anonymous);
      (_inFlight[_recording(song)] ??= []).add(song);
      added.add(song.id);
    }
    state = state.copy(progress: {...state.progress, for (final id in added) if (_queue.containsKey(id)) id: state.progress[id] ?? 0});
    _saveQueue();
    _pump();
  }

  /// Carry on with the queue now (the app came back, the server is reachable again...): songs that failed
  /// a moment ago try again straight away.
  void resume() {
    for (final q in _queue.values) {
      q.waitUntil = null;
    }
    _pump();
    saveCovers();
    saveLyrics();
  }

  // ── Covers kept with the downloads (saved_covers.dart) ──
  Future<void>? _coverPass;
  bool _coverAgain = false;
  Timer? _coverSoon;

  /// Soon: saves the covers of downloaded songs that aren't on the phone yet (the song's, its album's,
  /// its artist's and its playlists'), and drops those of songs that were removed. One pass at a time.
  void saveCovers() {
    if (anonymous) return; // the next pass after it
    _coverSoon?.cancel();
    _coverSoon = Timer(const Duration(seconds: 3), () {
      if (_disposed) return;
      if (_coverPass != null) {
        _coverAgain = true;
        return;
      }
      _coverPass = _saveCovers().whenComplete(() {
        _coverPass = null;
        if (_coverAgain) {
          _coverAgain = false;
          saveCovers();
        }
      });
    });
  }

  Future<void> _saveCovers() async {
    final store = savedCovers;
    final c = ref.read(clientProvider);
    if (store == null || c == null) return;
    final server = c.creds.base; // the server's own address, whichever way it's reached now
    try {
      final db = ref.read(dbProvider);
      final songs = [for (final (s, _, _) in await db.downloads()) s];
      final albums = {for (final a in await db.albums()) a.id: a.coverArt};
      final artists = {for (final a in await db.artists()) a.id: a.coverArt};
      final ids = coverIdsFor(songs, albums, artists, await db.playlistCovers(), await db.playlistSongIds());
      // the library copy may know a song's cover under a newer id than its download did
      final now = {for (final s in await db.allSongs()) s.id: s.coverArt};
      ids.addAll([for (final s in songs) now[s.id] ?? ''].where((id) => id.isNotEmpty));
      // a song with no picture of its own shows its album's
      store.setFallbacks(server, {for (final s in songs) s.coverArt: albums[s.albumId] ?? ''});
      // without the library copy there's no telling which album and artist pictures are still needed
      if (albums.isNotEmpty) await store.keepOnly(server, ids);
      if (_disposed || !_allowed) return;
      final n = await store.fill(server, ids, (id, size) => _fetchCover(c, id, size), stop: () => _disposed || !_allowed);
      if (n > 0) debugPrint('Encore: saved $n covers for the downloads');
    } catch (e) {
      debugPrint('Encore: covers for the downloads stopped ($e), carrying on later');
    }
  }

  static Future<List<int>?> _fetchCover(SubsonicClient c, String id, int size) async {
    final r = await http.get(c.coverUrl(id, size: size)).timeout(const Duration(seconds: 20));
    if (r.statusCode == 404) return null; // no picture
    if (r.statusCode != 200) throw http.ClientException('HTTP ${r.statusCode}');
    return r.bodyBytes;
  }

  // ── Lyrics kept with the downloads (saved_lyrics.dart, song_lyrics.dart) ──
  Future<void>? _lyricsPass;
  bool _lyricsAgain = false;
  Timer? _lyricsSoon;
  final _lyricsChecked = <String>{}; // looked at in this run: not read again on the next pass

  /// The pause after each song whose lyrics were looked up: a big library is filled in gently.
  static Duration lyricsPause = const Duration(seconds: 2);

  /// Soon: looks up the lyrics of downloaded songs that have none saved yet (or old ones), one at a time, and
  /// drops those of songs that were removed. One pass at a time.
  void saveLyrics() {
    if (anonymous) return;
    _lyricsSoon?.cancel();
    _lyricsSoon = Timer(const Duration(seconds: 5), () {
      if (_disposed) return;
      if (_lyricsPass != null) {
        _lyricsAgain = true;
        return;
      }
      _lyricsPass = _saveLyrics().whenComplete(() {
        _lyricsPass = null;
        if (_lyricsAgain) {
          _lyricsAgain = false;
          saveLyrics();
        }
      });
    });
  }

  Future<void> _saveLyrics() async {
    final store = savedLyrics;
    final c = ref.read(clientProvider);
    if (store == null || c == null) return;
    final server = c.creds.base;
    try {
      final songs = [for (final (s, _, _) in await ref.read(dbProvider).downloads()) s];
      await store.keepOnly(server, {for (final s in songs) s.id});
      var n = 0;
      for (final s in songs) {
        // the newest downloads first (as they're listed)
        if (_disposed || !_allowed) return;
        if (isPodcastId(s.id) || _lyricsChecked.contains(s.id)) continue;
        final set = ref.read(settingsProvider);
        final asked = await keepLyrics(
          s,
          LyricsAsk(
            server: server,
            client: c,
            online: true,
            sources: set.onlineLyrics ? set.lyricsSources : const [],
            keep: true,
            store: store,
          ),
        );
        if (asked == null) return; // the server or the internet went away: the next resume() carries on
        _lyricsChecked.add(s.id);
        if (asked) {
          n++;
          await Future.delayed(lyricsPause);
        }
      }
      if (n > 0) debugPrint('Encore: looked up the lyrics of $n downloads');
    } catch (e) {
      debugPrint('Encore: lyrics for the downloads stopped ($e), carrying on later');
    }
  }

  /// Songs still to download (for the downloads screen).
  int get queued => _queue.length;

  bool get _allowed {
    if (_disposed || ref.read(clientProvider) == null) return false;
    if (ref.read(loginRefusedProvider)) return false; // (the answer isn't the song, which would then be given up on)
    if (ref.read(usbLinkProvider)) return true; // plugged into the server's computer: through the cable
    if (ref.read(offlineProvider)) return false;
    return !ref.read(settingsProvider).downloadWifiOnly || ref.read(onWifiProvider);
  }

  void _pump() {
    if (_disposed) return;
    if (!_allowed) {
      // e.g. left Wi-Fi with "Wi-Fi only" on: stop, keeping what has arrived
      _cancel.addAll(_running);
      _keepAwake();
      return;
    }
    final now = DateTime.now();
    DateTime? next;
    for (final q in _queue.values.toList()) {
      if (_running.length >= (ref.read(usbLinkProvider) ? _parallelCable : _parallel)) break;
      if (_running.contains(q.song.id)) continue;
      final w = q.waitUntil;
      if (w != null && w.isAfter(now)) {
        if (next == null || w.isBefore(next)) next = w;
        continue;
      }
      _run(q);
    }
    _retry?.cancel();
    if (next != null) _retry = Timer(next.difference(now), _pump);
    _keepAwake();
  }

  /// With the app in the background too (keep_awake.dart). Not while they wait for you: offline mode, a new password.
  void _keepAwake() => keepAwake.tell(
    'songs',
    _queue.length,
    now: _allowed && _running.isNotEmpty,
    soon: !ref.read(settingsProvider).offlineMode && !ref.read(loginRefusedProvider) && ref.read(clientProvider) != null,
  );

  Future<void> _run(_Queued q) async {
    final id = q.song.id;
    final c = ref.read(clientProvider);
    if (c == null) return;
    final gen = _gen;
    bool gone() => _disposed || gen != _gen; // the server was switched since this started
    _running.add(id);
    final raw = q.format == 'raw';
    var url = raw ? c.downloadUrl(id) : c.streamUrl(id, format: q.format, maxBitRate: q.kbps);
    if (ref.read(usbLinkProvider)) url = UsbLinkNotifier.viaCable(url); // plugged in: through the cable
    final ext = raw ? (q.song.suffix.isEmpty ? 'mp3' : q.song.suffix) : q.format;
    final guess = raw ? q.song.size : sizeAt(q.song, q.kbps); // when the server doesn't say how big
    int? from; // what was here of it when it began
    try {
      final dir = q.hidden ? _anonymousDir() : await _ownDir();
      final net = _net ??= HttpClient()
        ..connectionTimeout = const Duration(seconds: 20)
        ..idleTimeout = const Duration(seconds: 30);
      final f = await resumableDownload(
        net,
        url,
        File(p.join(dir.path, '$id.$ext')),
        onProgress: (got, total) {
          if (gone()) return;
          if (got < (from ??= got)) from = got;
          // (not an error's text, which is tried again and again: the phone would stay awake for it)
          if (got - from! >= _errorSize) keepAwake.arrived('songs');
          _progress(id, got, total ?? guess);
        },
        cancelled: () => gone() || _cancel.contains(id),
      );
      q.tries = 0;
      if (!gone()) await _done(q, f.path);
    } on DownloadCancelled {
      // removed: its partial file goes too; otherwise it carries on later from where it stopped
      if (!gone() && !_queue.containsKey(id)) await _deleteParts({id});
    } on DownloadFailed catch (e) {
      if (gone()) return;
      if (e.permanent) {
        await _drop(q); // the song is gone from the server
      } else {
        _later(q, login: e.status == HttpStatus.unauthorized);
      }
    } on SubsonicException catch (e) {
      if (!gone()) _later(q, login: e.code != 0);
    } catch (_) {
      if (!gone()) _later(q); // no signal, the server went away...: kept, and tried again
    } finally {
      if (gen == _gen) {
        _running.remove(id);
        _cancel.remove(id);
        _shown.remove(id);
        _pump();
      }
    }
  }

  /// Try this song again later: 15 s, 30 s, 1 min ... at most every 10 min (sooner when the app comes back).
  /// [login]: the server refuses the login. Then every song waits, and longer: servers count wrong passwords, and
  /// stop answering the right one too.
  void _later(_Queued q, {bool login = false}) {
    q.tries++;
    q.waitUntil = DateTime.now().add(Duration(seconds: (15 << (q.tries - 1).clamp(0, 6)).clamp(15, 600)));
    if (!login) return;
    final until = DateTime.now().add(const Duration(minutes: 5));
    for (final x in _queue.values) {
      x.waitUntil = until;
    }
    ref.read(serverReachableProvider.notifier).check(); // a changed password: it stops the queue, and asks for the new one
  }

  void _progress(String id, int got, int? total) {
    if (_disposed || !_queue.containsKey(id)) return; // removed meanwhile
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - (_shown[id] ?? 0) < 400) return; // a few times a second is plenty
    _shown[id] = now;
    final v = total == null || total <= 0 ? 0.0 : (got / total).clamp(0.0, 0.99);
    state = state.copy(progress: {...state.progress, id: v});
  }

  static const _errorSize = 64 * 1024; // what's smaller may be an error's text instead of a song

  Future<void> _done(_Queued q, String path) async {
    final id = q.song.id;
    if (!await _isAudio(path)) {
      // The server answered with an error instead of the song; don't keep it as a download.
      SubsonicException? e;
      try {
        final f = File(path);
        if (await f.length() < _errorSize) e = errorInAnswer(utf8.decode(await f.readAsBytes(), allowMalformed: true));
        await f.delete();
      } catch (_) {}
      // the server's own trouble (0) or the login (40 to 44), not the song's: it's asked for again later
      if (e != null && (e.code == 0 || e.code >= 40 && e.code < 50)) throw e;
      await _drop(q);
      return;
    }
    keepAwake.arrived('songs');
    final size = await File(path).length();
    if (_queue.remove(id) == null) {
      // taken off the device just as it arrived: it doesn't come back
      if (state.files[id] != path) await File(path).delete();
      return;
    }
    _saveQueue();
    final kept = ref.read(dbProvider).addDownload(q.song, path, size);
    final before = state.files[id]; // it played another song's file until now
    _addCopy(q.song, path);
    _inFlight[_recording(q.song)]?.removeWhere((s) => s.id == id);
    state = state.copy(files: {...state.files, id: path}, progress: {...state.progress}..remove(id));
    await kept;
    if (before != null && before != path && !state.files.containsValue(before) && !await _sharedFile(before)) {
      await keptPrefs.setStringList('deleteLater', [...?keptPrefs.getStringList('deleteLater'), before]);
    }
    for (final twin in _waiting.remove(id) ?? const <Song>[]) {
      await _alias(twin, path);
    }
    saveCovers();
    saveLyrics();
  }

  /// Gives up on a song (gone from the server, or it sent something that isn't audio, nor an error to wait out).
  Future<void> _drop(_Queued q) async {
    final id = q.song.id;
    _queue.remove(id);
    _saveQueue();
    _inFlight[_recording(q.song)]?.removeWhere((s) => s.id == id);
    state = state.copy(progress: {...state.progress}..remove(id));
    await _deleteParts({id});
    final twins = _waiting.remove(id);
    if (twins != null && twins.isNotEmpty) await download(twins); // that copy failed: try the others
  }

  /// The partial files of songs that are called off.
  Future<void> _deleteParts(Set<String> ids) async {
    // (and one left in the shared folder from before, which nothing will carry on with now)
    for (final dir in [await _ownDir(), await musicDir(), if (anonymousFolder != null) _anonymousDir()]) {
      try {
        await for (final f in dir.list()) {
          // <song>.<format>.part, and .part-of (which version it's from)
          if (!f.path.endsWith('.part') && !f.path.endsWith('.part-of')) continue;
          final id = p.basenameWithoutExtension(p.basenameWithoutExtension(f.path));
          if (ids.contains(id) && !_queue.containsKey(id)) await f.delete();
        }
      } catch (_) {}
    }
  }

  /// Songs Encore 1.7 and older left with Android's download jobs (still queued, or failed while the server
  /// was away) move to the queue above, so they're not forgotten. Called once FileDownloader has started.
  /// (Android's jobs for them are called off as the app starts: EncoreApplication.kt.)
  Future<void> adoptOldDownloads() async {
    try {
      final ids = <String>{};
      final tasks = <String>[];
      for (final t in await FileDownloader().allTasks()) {
        if (t.taskId.startsWith('song-')) tasks.add(t.taskId);
      }
      if (tasks.isNotEmpty) await FileDownloader().cancelTasksWithIds(tasks);
      final records = await FileDownloader().database.allRecords();
      for (final r in records) {
        if (!r.taskId.startsWith('song-')) continue;
        if (r.status != TaskStatus.complete) ids.add(r.task.metaData);
        await FileDownloader().database.deleteRecordWithId(r.taskId);
      }
      for (final t in tasks) {
        ids.add(t.substring(5));
      }
      ids.removeWhere((id) => id.isEmpty || has(id) || _queue.containsKey(id));
      debugPrint('Encore: ${tasks.length} old download jobs, ${records.length} records, ${ids.length} songs to move over');
      if (ids.isEmpty) return;
      final songs = await ref.read(dbProvider).songsByIds(ids.toList());
      await download(songs);
      debugPrint('Encore: moved ${songs.length} songs to the download queue (${_queue.length} queued)');
    } catch (e) {
      debugPrint('Encore: moving old downloads failed: $e');
    }
  }

  Future<void> _onUpdate(TaskUpdate u) async {
    try {
      await _handleUpdate(u);
    } catch (_) {} // e.g. a download that finished while the app was closed, and the server is offline now
  }

  /// Android's download jobs: making songs smaller, and songs an older Encore finished while it was closed.
  Future<void> _handleUpdate(TaskUpdate u) async {
    final id = u.task.metaData;
    if (id.isEmpty || u is! TaskStatusUpdate) return;
    if (id.startsWith('shrink:')) {
      if (u.status.isFinalState) await _shrinkDone(id.substring(7), u);
      return;
    }
    if (u.status != TaskStatus.complete || has(id)) return;
    final path = await u.task.filePath();
    if (!await _isAudio(path)) {
      try {
        await File(path).delete();
      } catch (_) {}
      return;
    }
    final song = (await ref.read(dbProvider).songsByIds([id])).firstOrNull ?? await ref.read(clientProvider)?.song(id);
    if (song == null) return;
    await ref.read(dbProvider).addDownload(song, path, await File(path).length());
    _addCopy(song, path);
    final q = _queue.remove(id);
    if (q != null) {
      _cancel.add(id);
      _saveQueue();
    }
    state = state.copy(files: {...state.files, id: path}, progress: {...state.progress}..remove(id));
  }

  // ── Smaller downloads (like Spotify's download quality) ──
  /// Set by the player: is this song queued to play from its file right now? (then its old file is
  /// deleted on the next start instead of under the player)
  static bool Function(String songId)? fileInUse;

  /// Bytes a song takes at [kbps].
  static int sizeAt(Song s, int kbps) => (s.duration ?? 240) * kbps * 125;

  /// Downloaded files bigger than the download quality would make them: (songs sharing the file, path, bytes).
  Future<List<(List<Song>, String, int)>> oversized() async {
    final set = ref.read(settingsProvider);
    if (set.downloadFormat == 'raw') return const [];
    final byPath = <String, List<Song>>{};
    for (final (song, path, _) in await ref.read(dbProvider).downloads()) {
      if (isPodcastId(song.id)) continue; // episodes stay as the show published them
      if (isAnonymousFile(path)) continue; // gone soon
      (byPath[path] ??= []).add(song);
    }
    final out = <(List<Song>, String, int)>[];
    for (final e in byPath.entries) {
      final st = File(e.key).statSync();
      if (st.type == FileSystemEntityType.notFound) continue;
      // (some songs stay bigger than that: one already made at this quality won't get smaller by asking again)
      final name = p.basename(e.key);
      if (e.value.any((s) => name == _shrunkName(s, set))) continue;
      if (st.size > sizeAt(e.value.first, set.downloadBitrate) * 1.3 + 65536) out.add((e.value, e.key, st.size));
    }
    return out;
  }

  /// What a song's smaller copy is called.
  static String _shrunkName(Song s, Settings set) => '${s.id}-${set.downloadBitrate}.${set.downloadFormat}';

  /// (done, total) while shrinking; null otherwise.
  final shrinking = ValueNotifier<(int, int)?>(null);

  /// Re-downloads [files] at the download quality. Each old file stays until its smaller copy has arrived.
  Future<void> shrink(List<(List<Song>, String, int)> files) async {
    final c = ref.read(clientProvider);
    final set = ref.read(settingsProvider);
    if (c == null || set.downloadFormat == 'raw') return;
    // (not onto the file it has now, nor a second time while the first is on its way)
    files = [
      for (final f in files)
        if (p.basename(f.$2) != _shrunkName(f.$1.first, set) && !_shrinkOld.containsKey(f.$1.first.id)) f,
    ];
    if (files.isEmpty) return;
    shrinking.value = (0, files.length);
    for (final (songs, oldPath, _) in files) {
      final s = songs.first;
      final task = DownloadTask(
        taskId: 'shrink-${s.id}',
        url: c.streamUrl(s.id, format: set.downloadFormat, maxBitRate: set.downloadBitrate).toString(),
        filename: _shrunkName(s, set),
        directory: 'music/$_ownFolder',
        baseDirectory: BaseDirectory.applicationSupport,
        updates: Updates.status,
        requiresWiFi: set.downloadWifiOnly,
        retries: 4,
        metaData: 'shrink:${s.id}',
        displayName: 'Making smaller: ${s.artist} - ${s.title}',
      );
      _shrinkOld[s.id] = (songs, oldPath);
      await FileDownloader().enqueue(task);
    }
  }

  final _shrinkOld = <String, (List<Song>, String)>{};

  Future<void> _shrinkDone(String id, TaskStatusUpdate u) async {
    var job = _shrinkOld.remove(id);
    if (job == null && u.status == TaskStatus.complete) {
      // finished while the app was closed (what it replaces was only kept in memory): it replaces the
      // file this song has now, for every song sharing that file
      await loaded;
      final old = state.files[id];
      if (old != null && old != await u.task.filePath()) {
        final songs = [for (final (s, path, _) in await ref.read(dbProvider).downloads()) if (path == old) s];
        songs.sort((a, b) => a.id == id ? -1 : (b.id == id ? 1 : 0));
        if (songs.isNotEmpty) job = (songs, old);
      }
    }
    final p = shrinking.value;
    if (p != null) shrinking.value = p.$1 + 1 >= p.$2 ? null : (p.$1 + 1, p.$2);
    if (u.status != TaskStatus.complete) return; // the old file stays
    final newPath = await u.task.filePath();
    if (job == null || !await _isAudio(newPath)) {
      if (job == null && state.files.containsValue(newPath)) return; // it came twice: the file the song has now
      try {
        await File(newPath).delete();
      } catch (_) {}
      return;
    }
    final (songs, oldPath) = job;
    final size = await File(newPath).length();
    final db = ref.read(dbProvider);
    final uses = [for (final e in state.files.entries) if (e.value == oldPath) e.key];
    if (uses.isEmpty) {
      if (!state.files.containsValue(newPath)) await File(newPath).delete(); // the song was taken off the device meanwhile
      return;
    }
    final kept = [
      for (final id in uses)
        db.addDownload(songs.where((x) => x.id == id).firstOrNull ?? songs.first, newPath, id == songs.first.id ? size : 0),
    ];
    for (final l in _copies.values) {
      for (var i = 0; i < l.length; i++) {
        if (l[i].$2 == oldPath) l[i] = (l[i].$1, newPath);
      }
    }
    state = state.copy(files: {...state.files, for (final id in uses) id: newPath});
    await Future.wait(kept);
    final busy = state.files.entries.any((e) => e.value == newPath && (fileInUse?.call(e.key) ?? false));
    if (await _sharedFile(oldPath)) {
      // another account's download too: it keeps the old file
    } else if (busy) {
      await keptPrefs.setStringList('deleteLater', [...?keptPrefs.getStringList('deleteLater'), oldPath]);
    } else {
      try {
        await File(oldPath).delete();
      } catch (_) {}
    }
  }

  /// Episodes you finished more than a week ago don't stay on the phone (your place and "played" do).
  Future<void> cleanPlayedEpisodes() async {
    final done = (jsonDecode(prefs.getString('podcastDone') ?? '{}') as Map).cast<String, dynamic>();
    final week = DateTime.now().subtract(const Duration(days: 7)).millisecondsSinceEpoch;
    final old = [
      for (final e in done.entries)
        if ((e.value as num) < week && state.files.containsKey(e.key)) e.key,
    ];
    if (old.isNotEmpty) await remove(old);
    done.removeWhere((k, v) => (v as num) < week);
    await prefs.setString('podcastDone', jsonEncode(done));
  }

  /// Everything off this device: the songs that are here, those still waiting or on their way, and every collection's
  /// switch.
  Future<void> removeAll() async {
    await loaded;
    _savePins(const {});
    await remove({...state.files.keys, ..._queue.keys, for (final l in _waiting.values) ...l.map((s) => s.id)});
  }

  Future<void> remove(Iterable<String> ids) async {
    final all = ids.toSet();
    // First everything that says what's here and what's on its way, with nothing waited for in between: songs arrive
    // and are asked for while the files go, and the app may be closed before they have.
    final files = {...state.files}, progress = {...state.progress};
    final gone = <String>{}, parts = <String>{};
    final twins = <Song>[]; // they waited for the file of a song that's called off
    var dequeued = false;
    for (final l in _waiting.values) {
      l.removeWhere((s) => all.contains(s.id));
    }
    for (final id in all) {
      final q = _queue.remove(id); // still on its way: called off, and its partial file goes
      if (q != null) {
        dequeued = true;
        progress.remove(id);
        _inFlight[_recording(q.song)]?.removeWhere((s) => s.id == id);
        twins.addAll(_waiting.remove(id) ?? const []);
        if (_running.contains(id)) {
          _cancel.add(id);
        } else {
          parts.add(id);
        }
      }
      final path = files.remove(id);
      if (path != null) gone.add(path);
    }
    gone.removeAll(files.values.toSet()); // another copy uses the file
    for (final l in _copies.values) {
      l.removeWhere((e) => gone.contains(e.$2));
    }
    final manual = (prefs.getStringList('manualDownloads') ?? const <String>[]).toSet()..removeAll(all);
    prefs.setStringList('manualDownloads', manual.toList());
    if (anonymous) {
      // taken off the device, which lasts
      final was = keptPrefs.getStringList('manualDownloads') ?? const <String>[];
      keptPrefs.setStringList('manualDownloads', [for (final id in was) if (!all.contains(id)) id]);
    }
    if (dequeued) _saveQueue();
    final gen = _gen;
    final rows = ref.read(dbProvider).removeDownloads(all);
    state = state.copy(files: files, progress: progress);
    if (dequeued) _keepAwake();
    await rows;
    if (parts.isNotEmpty) await _deleteParts(parts);
    for (final path in gone) {
      try {
        // (unless it was downloaded again meanwhile)
        if (!await _sharedFile(path) && !state.files.containsValue(path)) await File(path).delete();
      } catch (_) {}
    }
    if (_disposed || gen != _gen) return; // switched to another server meanwhile
    if (twins.isNotEmpty) await download(twins);
    saveCovers(); // their pictures go too (unless other downloads use them)
    final c = ref.read(clientProvider);
    if (c != null) await savedLyrics?.remove(c.creds.base, all.where((id) => !has(id)));
    _lyricsChecked.removeAll(all);
  }

  /// Anonymous mode ends: what was downloaded in it isn't on this device any more, and what's on its way stops. (The
  /// files themselves go with the mode's folder: data/anonymous_mode.dart.) How many songs there were.
  Future<int> forgetAnonymous() async {
    final had = {for (final e in state.files.entries) if (isAnonymousFile(e.value)) e.key};
    final coming = {for (final q in _queue.values) if (q.hidden) q.song.id};
    final running = coming.intersection(_running);
    for (final id in coming) {
      final q = _queue.remove(id)!;
      _inFlight[_recording(q.song)]?.removeWhere((s) => s.id == id);
      _waiting.remove(id);
    }
    _cancel.addAll(running);
    state = state.copy(
      files: {...state.files}..removeWhere((id, _) => had.contains(id)),
      progress: {...state.progress}..removeWhere((id, _) => coming.contains(id)),
    );
    for (final l in _copies.values) {
      l.removeWhere((e) => isAnonymousFile(e.$2));
    }
    await ref.read(dbProvider).removeDownloads(had);
    // one that's writing its file stops first: a moment, or at once when its connection hangs
    for (var i = 0; i < 30 && _running.any(running.contains); i++) {
      if (i == 10) {
        _net?.close(force: true);
        _net = null;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    // (one that arrived while it was called off)
    final late = {for (final e in state.files.entries) if (isAnonymousFile(e.value)) e.key};
    await ref.read(dbProvider).removeDownloads(late);
    return had.length + late.length;
  }

  // ── Collections kept downloaded (like Spotify's download switch) ──
  bool isPinned(String key) => state.pins.contains(key);

  void _savePins(Set<String> pins) {
    prefs.setStringList('downloadPins', pins.toList());
    if (anonymous) {
      // one switched off stays off (else its songs would come back); one switched on goes with the mode
      final was = keptPrefs.getStringList('downloadPins') ?? const <String>[];
      keptPrefs.setStringList('downloadPins', [for (final k in was) if (pins.contains(k)) k]);
    }
    state = state.copy(pins: pins);
  }

  Future<void> pin(String key, List<Song> songs) async {
    _savePins({...state.pins, key});
    await download(songs);
    await _pinSongs(key, keep: true); // its page, to open it offline
  }

  /// Switch a collection off: its songs go, unless another kept collection or a single download needs them.
  Future<void> unpin(String key, List<Song> songs) async {
    _savePins({...state.pins}..remove(key));
    if (state.pins.contains('library')) return;
    final keep = <String>{...prefs.getStringList('manualDownloads') ?? const <String>[]};
    for (final k in state.pins) {
      final l = await _pinSongs(k);
      if (l == null) return; // can't tell what another kept collection needs: delete nothing rather than too much
      keep.addAll(l.map((s) => s.id));
    }
    await remove(songs.map((s) => s.id).where((id) => !keep.contains(id)));
  }

  /// The songs of a kept collection, or null when they can't be looked up right now. [keep]: an album or playlist
  /// goes into the copy of the library as it is now ([Repo.album]).
  Future<List<Song>?> _pinSongs(String key, {bool keep = false}) async {
    final repo = ref.read(repoProvider);
    try {
      if (key == 'library') return await ref.read(dbProvider).allSongs();
      if (key == 'starred') return (await repo.starred()).songs;
      if (key.startsWith('album:')) return (await repo.album(key.substring(6), keep: keep)).songs;
      if (key.startsWith('playlist:')) return (await repo.playlist(key.substring(9), keep: keep)).songs;
      return const [];
    } catch (_) {
      return null;
    }
  }

  /// Download what's new in every kept collection (songs added to a playlist, newly hearted songs...). Returns
  /// how many songs that set off.
  Future<int> refreshPins() async {
    if (!ref.read(repoProvider).online || anonymous) return 0; // (what's new would go with the mode)
    await loaded;
    final fresh = <String>{};
    for (final k in state.pins) {
      final l = await _pinSongs(k, keep: true);
      if (l == null || !state.pins.contains(k)) continue; // (switched off meanwhile)
      final list = l.where((s) => !s.isLookup && !has(s.id) && !_queue.containsKey(s.id)).toList();
      fresh.addAll(list.map((s) => s.id));
      await download(list);
    }
    return fresh.length;
  }

  /// The songs on this device and those still on their way (the newest first).
  Future<List<Song>> mine() async {
    await loaded;
    final rows = await ref.read(dbProvider).downloads();
    return [for (final (s, _, _) in rows) s, for (final q in _queue.values) q.song];
  }

  /// Collections that aren't on the server any more (a playlist that was deleted) are no longer kept downloaded.
  void dropPins(Iterable<String> keys) {
    final gone = keys.toSet();
    if (state.pins.any(gone.contains)) _savePins(state.pins.difference(gone));
  }

  /// The songs that are on this device only because of a collection kept downloaded that they've since left (taken
  /// out of the playlist, unhearted, gone from the album or the library, on any device: [LibraryDb.leftovers]),
  /// and that nothing else keeps here: not picked one by one, not in another kept collection. They're only
  /// listed, for a resync to offer taking them off the device ([remove]). null: what the kept collections hold
  /// can't be looked up right now, so there's no telling.
  Future<List<Song>?> leftoverDownloads() async {
    final db = ref.read(dbProvider);
    final left = await db.leftovers();
    if (left.isEmpty) return const [];
    final keep = <String>{...prefs.getStringList('manualDownloads') ?? const <String>[]};
    for (final k in state.pins) {
      final l = await _pinSongs(k);
      if (l == null) return null;
      keep.addAll(l.map((s) => s.id));
    }
    final seen = <String>{};
    final out = [
      for (final s in await mine())
        if (left.contains(s.id) && !keep.contains(s.id) && seen.add(s.id)) s,
    ];
    // (the rest aren't on this device, or are kept again: forgotten)
    await db.setLeftovers(seen);
    return out;
  }
}

final downloadsProvider = NotifierProvider<DownloadsNotifier, DownloadsState>(DownloadsNotifier.new);

/// A song waiting to download, and how (kept across restarts in the 'downloadQueue' setting).
class _Queued {
  _Queued(this.song, this.format, this.kbps, {this.hidden = false});
  final bool hidden; // asked for in anonymous mode: it goes when that ends
  final Song song;
  final String format; // 'raw' (the original file) or what the server converts to, e.g. 'opus'
  final int kbps;
  int tries = 0;
  DateTime? waitUntil; // failed a moment ago: tried again after this

  Map<String, dynamic> toJson() => {'song': song.toJson(), 'format': format, 'kbps': kbps};
  static _Queued fromJson(Map<String, dynamic> j) => _Queued(
    Song.fromJson((j['song'] as Map).cast<String, dynamic>()),
    '${j['format'] ?? 'raw'}',
    (j['kbps'] as num?)?.toInt() ?? 160,
  );
}
