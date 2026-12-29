import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'local_files.dart' show isLocalFileId;
import 'models.dart';
import 'search_text.dart';

/// Local copy of the library (for offline browsing and search) plus the list of downloaded songs.
class LibraryDb {
  LibraryDb._(this.db, this.file);
  final Database db;
  final String file; // one per server

  Future<void> close() => db.close();

  /// The library's names as search compares them (search_text.dart): read once, and again after a sync.
  SearchIndex? _index;
  Future<SearchIndex>? _reading;
  int _changes = 0; // goes up when the names change: what was being read meanwhile isn't kept

  void _namesChanged() {
    _changes++;
    _index = null;
    _reading = null;
  }

  Future<SearchIndex> _names() async {
    final have = _index;
    if (have != null) return have;
    final at = _changes;
    final reading = _reading ??= _readIndex();
    try {
      final index = await reading;
      if (at == _changes) _index = index;
      return index;
    } finally {
      if (identical(_reading, reading)) _reading = null;
    }
  }

  /// The tables that keep the server's order: `pos` is the row's place in the list the server gave.
  static const _ordered = ['songs', 'albums', 'artists', 'playlists'];

  static Future<LibraryDb> open({String file = 'encore.db'}) async {
    final path = p.join(await getDatabasesPath(), file);
    final db = await openDatabase(
      path,
      version: 3,
      // 2: extra_songs (songs of your playlists that aren't in your library)
      // 3: pos, each row's place in the server's own order (filled by the next sync; until then, by name)
      onUpgrade: (db, from, _) async {
        if (from < 2) await db.execute('CREATE TABLE IF NOT EXISTS extra_songs(id TEXT PRIMARY KEY, json TEXT)');
        if (from < 3) {
          for (final t in _ordered) {
            // (only where it's missing: a table that isn't there, or already has it, is left alone)
            final cols = [for (final r in await db.rawQuery('PRAGMA table_info($t)')) r['name']];
            if (cols.isNotEmpty && !cols.contains('pos')) await db.execute('ALTER TABLE $t ADD COLUMN pos INTEGER');
          }
        }
      },
      onCreate: (db, _) async {
        final b = db.batch();
        b.execute(
          'CREATE TABLE songs(id TEXT PRIMARY KEY, json TEXT, album_id TEXT, artist_id TEXT, '
          'title_lc TEXT, artist_lc TEXT, album_lc TEXT, genre TEXT, starred INTEGER, year INTEGER, track INTEGER, '
          'disc INTEGER, pos INTEGER)',
        );
        b.execute('CREATE INDEX songs_album ON songs(album_id)');
        b.execute('CREATE INDEX songs_artist ON songs(artist_id)');
        b.execute(
          'CREATE TABLE albums(id TEXT PRIMARY KEY, json TEXT, artist_id TEXT, name_lc TEXT, artist_lc TEXT, '
          'year INTEGER, created TEXT, genre TEXT, starred INTEGER, play_count INTEGER, pos INTEGER)',
        );
        b.execute('CREATE TABLE artists(id TEXT PRIMARY KEY, json TEXT, name_lc TEXT, starred INTEGER, pos INTEGER)');
        b.execute('CREATE TABLE playlists(id TEXT PRIMARY KEY, json TEXT, pos INTEGER)');
        b.execute('CREATE TABLE playlist_songs(playlist_id TEXT, pos INTEGER, song_id TEXT)');
        b.execute(
          'CREATE TABLE downloads(song_id TEXT PRIMARY KEY, path TEXT, size INTEGER, added INTEGER, json TEXT)',
        );
        b.execute('CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)');
        b.execute('CREATE TABLE extra_songs(id TEXT PRIMARY KEY, json TEXT)');
        await b.commit(noResult: true);
      },
    );
    return LibraryDb._(db, file);
  }

  // ── Writing (library sync) ──
  /// The copy becomes what the server gave, in the order it gave it: every list is read back in that order
  /// (`pos`), a playlist's songs in the playlist's order. [likedSongs], [likedAlbums]: the ids of what you
  /// liked, in the server's order (null: not known, each one's own heart is kept and they're listed by name).
  Future<void> replaceLibrary({
    required List<Artist> artists,
    required List<Album> albums,
    required List<Song> songs,
    required List<Playlist> playlists,
    required Map<String, List<String>> playlistSongs,
    List<Song> extraSongs = const [],
    List<String>? likedSongs,
    List<String>? likedAlbums,
  }) async {
    _namesChanged();
    // (the first place counts for an id listed twice)
    Map<String, int> places(List<String>? ids) => {for (final (i, id) in (ids ?? const <String>[]).indexed.toList().reversed) id: i + 1};
    final liked = places(likedSongs), likedAl = places(likedAlbums);
    await db.transaction((tx) async {
      for (final t in ['songs', 'albums', 'artists', 'playlists', 'playlist_songs', 'extra_songs']) {
        await tx.delete(t);
      }
      final b = tx.batch();
      // (a row the server listed twice, e.g. the library changed between two pages: its first place is kept)
      const once = ConflictAlgorithm.ignore;
      // songs of your playlists that aren't in your library (an account with its own library): kept beside it,
      // so the playlists are whole offline and the library lists only what's yours
      final mine = {for (final s in songs) s.id};
      for (final s in extraSongs) {
        if (mine.add(s.id)) b.insert('extra_songs', {'id': s.id, 'json': jsonEncode(s.toJson())});
      }
      for (final (i, a) in artists.indexed) {
        b.insert('artists', {
          'id': a.id,
          'json': jsonEncode(a.toJson()),
          'name_lc': a.name.toLowerCase(),
          'starred': a.starred ? 1 : 0,
          'pos': i,
        }, conflictAlgorithm: once);
      }
      for (final (i, a) in albums.indexed) {
        final row = _albumRow(a);
        row['pos'] = i;
        if (likedAlbums != null) row['starred'] = likedAl[a.id] ?? 0;
        b.insert('albums', row, conflictAlgorithm: once);
      }
      for (final (i, s) in songs.indexed) {
        final row = _songRow(s);
        row['pos'] = i;
        // `starred` is the song's place among your liked songs when the server's list of them is known
        // (0: not liked), so they're read back in the server's order
        if (likedSongs != null) row['starred'] = liked[s.id] ?? 0;
        b.insert('songs', row, conflictAlgorithm: once);
      }
      for (final (i, pl) in playlists.indexed) {
        b.insert('playlists', {'id': pl.id, 'json': jsonEncode(pl.toJson()), 'pos': i}, conflictAlgorithm: once);
        final ids = playlistSongs[pl.id] ?? const [];
        for (var i = 0; i < ids.length; i++) {
          b.insert('playlist_songs', {'playlist_id': pl.id, 'pos': i, 'song_id': ids[i]});
        }
      }
      await b.commit(noResult: true);
      await tx.insert('meta', {
        'key': 'synced',
        'value': DateTime.now().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
    _namesChanged();
  }

  Map<String, Object?> _albumRow(Album a) => {
    'id': a.id,
    'json': jsonEncode(a.toJson()),
    'artist_id': a.artistId,
    'name_lc': a.name.toLowerCase(),
    'artist_lc': a.artist.toLowerCase(),
    'year': a.year,
    'created': a.created?.toIso8601String(),
    'genre': a.genre,
    'starred': a.starred ? 1 : 0,
    'play_count': a.playCount ?? 0,
  };

  Map<String, Object?> _songRow(Song s) => {
    'id': s.id,
    'json': jsonEncode(s.toJson()),
    'album_id': s.albumId,
    'artist_id': s.artistId,
    'title_lc': s.title.toLowerCase(),
    'artist_lc': s.artist.toLowerCase(),
    'album_lc': s.album.toLowerCase(),
    'genre': s.genre,
    'starred': s.starred ? 1 : 0,
    'year': s.year,
    'track': s.track,
    'disc': s.disc,
  };

  // ── Writing between two syncs: what you download can be opened and found offline at once ──
  /// Songs of your library that aren't in the copy yet (they came after the last sync) are added to it.
  Future<void> keepSongs(Iterable<Song> songs) => db.transaction((tx) => _keepSongs(tx, songs));

  Future<void> _keepSongs(DatabaseExecutor tx, Iterable<Song> songs) async {
    final want = {
      for (final s in songs)
        if (s.inLibrary && !s.isLookup && !isPodcastId(s.id) && !isLocalFileId(s.id)) s.id: s,
    };
    final ids = want.keys.toList();
    for (var i = 0; i < ids.length; i += 500) {
      final chunk = ids.skip(i).take(500).toList();
      final have = await tx.rawQuery('SELECT id FROM songs WHERE id IN (${List.filled(chunk.length, '?').join(',')})', chunk);
      for (final r in have) {
        want.remove(r['id']);
      }
    }
    if (want.isEmpty) return;
    var pos = await _nextPos(tx, 'songs');
    final b = tx.batch();
    for (final s in want.values) {
      b.insert('songs', _songRow(s)..['pos'] = pos++, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await b.commit(noResult: true);
    _namesChanged();
  }

  /// The place after the last one (until the next sync brings the server's own order).
  static Future<int> _nextPos(DatabaseExecutor tx, String table) async =>
      (Sqflite.firstIntValue(await tx.rawQuery('SELECT MAX(pos) FROM $table')) ?? -1) + 1;

  /// [a], an album kept downloaded, as the server has it now ([Album.songs] with it).
  Future<void> keepAlbum(Album a) async {
    if (!a.inLibrary || a.isLookup) return;
    await db.transaction((tx) async {
      await tx.insert('albums', _albumRow(a)..['pos'] = await _nextPos(tx, 'albums'), conflictAlgorithm: ConflictAlgorithm.ignore);
      await _keepSongs(tx, a.songs);
    });
    _namesChanged();
  }

  /// [pl], a playlist kept downloaded, as the server has it now ([Playlist.songs] with it). Songs that left it since
  /// are noted, as a sync does ([leftovers]).
  Future<void> keepPlaylist(Playlist pl) async {
    final before = await pinSongIds('playlist:${pl.id}');
    await db.transaction((tx) async {
      final row = {'json': jsonEncode(pl.toJson())};
      if (await tx.update('playlists', row, where: 'id = ?', whereArgs: [pl.id]) == 0) {
        await tx.insert('playlists', {'id': pl.id, ...row, 'pos': await _nextPos(tx, 'playlists')});
      }
      await tx.delete('playlist_songs', where: 'playlist_id = ?', whereArgs: [pl.id]);
      final b = tx.batch();
      for (final (i, s) in pl.songs.indexed) {
        b.insert('playlist_songs', {'playlist_id': pl.id, 'pos': i, 'song_id': s.id});
        // (not in your library: beside it, as in replaceLibrary)
        if (!s.inLibrary && !s.isLookup) {
          b.insert('extra_songs', {'id': s.id, 'json': jsonEncode(s.toJson())}, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
      await b.commit(noResult: true);
      await _keepSongs(tx, pl.songs);
    });
    await addLeftovers(before.difference({for (final s in pl.songs) s.id}));
  }

  /// Forget the library copy (signing out, or switching to another server). Downloads are kept.
  Future<void> clearLibrary() async {
    _namesChanged();
    await db.transaction((tx) async {
      for (final t in ['songs', 'albums', 'artists', 'playlists', 'playlist_songs', 'extra_songs', 'meta']) {
        await tx.delete(t);
      }
    });
  }

  Future<void> updateSong(Song s) async {
    // (a heart or a rating changes no name: the names read for search stay)
    final had = await db.query(
      'songs',
      columns: ['title_lc', 'artist_lc', 'album_lc', 'starred'],
      where: 'id = ?',
      whereArgs: [s.id],
    );
    if (had.isNotEmpty &&
        (had.first['title_lc'] != s.title.toLowerCase() ||
            had.first['artist_lc'] != s.artist.toLowerCase() ||
            had.first['album_lc'] != s.album.toLowerCase())) {
      _namesChanged();
    }
    final row = _songRow(s);
    // still liked: it keeps its place among your liked songs (one hearted just now goes first, as on the server)
    final place = had.isEmpty ? 0 : (had.first['starred'] as int?) ?? 0;
    if (s.starred && place > 0) row['starred'] = place;
    await db.update('songs', row, where: 'id = ?', whereArgs: [s.id]);
    await db.update('downloads', {'json': jsonEncode(s.toJson())}, where: 'song_id = ?', whereArgs: [s.id]);
  }

  /// The downloads' own copies of their songs (what the Downloads list and offline playback show) become the
  /// server's current ones ([now], by id). Returns how many look different for it: a song renamed, moved to
  /// another album or place on it, or given another cover since it was downloaded.
  Future<int> refreshDownloads(Map<String, Song> now) async {
    var changed = 0;
    await db.transaction((tx) async {
      for (final r in await tx.query('downloads', columns: ['song_id', 'json'])) {
        final s = now[r['song_id']];
        if (s == null) continue;
        final json = jsonEncode(s.toJson());
        if (json == r['json']) continue;
        await tx.update('downloads', {'json': json}, where: 'song_id = ?', whereArgs: [s.id]);
        Song? had;
        try {
          had = Song.fromJson(jsonDecode(r['json'] as String) as Map<String, dynamic>);
        } catch (_) {}
        if (had == null ||
            had.title != s.title ||
            had.artist != s.artist ||
            had.album != s.album ||
            had.albumId != s.albumId ||
            had.track != s.track ||
            had.disc != s.disc ||
            had.coverArt != s.coverArt) {
          changed++;
        }
      }
    });
    return changed;
  }

  /// The ids of the songs of a collection that can be kept downloaded ([key]: `library`, `starred`, `album:<id>`
  /// or `playlist:<id>`), as the copy has it.
  Future<Set<String>> pinSongIds(String key) async {
    final rows = key == 'library'
        ? await db.rawQuery('SELECT id FROM songs')
        : key == 'starred'
        ? await db.rawQuery('SELECT id FROM songs WHERE starred > 0')
        : key.startsWith('album:')
        ? await db.rawQuery('SELECT id FROM songs WHERE album_id = ?', [key.substring(6)])
        : key.startsWith('playlist:')
        ? await db.rawQuery('SELECT song_id AS id FROM playlist_songs WHERE playlist_id = ?', [key.substring(9)])
        : const <Map<String, Object?>>[];
    return {for (final r in rows) r['id'] as String};
  }

  /// Songs that were in a collection kept downloaded and, at a later sync, weren't any more (taken out of the
  /// playlist, unhearted, gone from the album or the library, on any device). Only noted here: a resync offers
  /// to take the ones nothing else keeps off the device.
  Future<Set<String>> leftovers() async {
    final r = await db.query('meta', where: 'key = ?', whereArgs: ['leftovers']);
    if (r.isEmpty) return {};
    try {
      return {for (final x in jsonDecode(r.first['value'] as String) as List) '$x'};
    } catch (_) {
      return {};
    }
  }

  Future<void> addLeftovers(Iterable<String> ids) async {
    if (ids.isEmpty) return;
    await setLeftovers({...await leftovers(), ...ids});
  }

  Future<void> setLeftovers(Set<String> ids) => db.insert('meta', {
    'key': 'leftovers',
    'value': jsonEncode(ids.toList()),
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<DateTime?> lastSync() async {
    final r = await db.query('meta', where: 'key = ?', whereArgs: ['synced']);
    return r.isEmpty ? null : DateTime.tryParse(r.first['value'] as String);
  }

  // ── Reading ──
  /// An album's songs as servers list them: by disc (none: the first), then track number, then title.
  static const _albumOrder = 'COALESCE(disc, 1), track, title_lc';

  List<Song> _songs(List<Map<String, Object?>> rows) =>
      rows.map((r) => Song.fromJson(jsonDecode(r['json'] as String) as Map<String, dynamic>)).toList();
  List<Album> _albums(List<Map<String, Object?>> rows) =>
      rows.map((r) => Album.fromJson(jsonDecode(r['json'] as String) as Map<String, dynamic>)).toList();

  Future<int> songCount() async => Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM songs')) ?? 0;

  Future<List<Song>> allSongs({int limit = 100000, int offset = 0}) async =>
      _songs(await db.query('songs', orderBy: 'pos, artist_lc, album_lc, disc, track', limit: limit, offset: offset));

  Future<List<Album>> albums({String orderBy = 'pos, name_lc', int limit = 100000, int offset = 0, String? genre}) async =>
      _albums(
        await db.query(
          'albums',
          where: genre != null ? 'genre = ?' : null,
          whereArgs: genre != null ? [genre] : null,
          orderBy: orderBy,
          limit: limit,
          offset: offset,
        ),
      );

  Future<List<Artist>> artists() async => (await db.query(
    'artists',
    orderBy: 'pos, name_lc',
  )).map((r) => Artist.fromJson(jsonDecode(r['json'] as String) as Map<String, dynamic>)).toList();

  Future<Album?> album(String id) async {
    final r = await db.query('albums', where: 'id = ?', whereArgs: [id]);
    if (r.isEmpty) return null;
    final a = _albums(r).first;
    final songs = _songs(await db.query('songs', where: 'album_id = ?', whereArgs: [id], orderBy: _albumOrder));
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
      songs: songs,
      created: a.created,
    );
  }

  Future<Artist?> artist(String id) async {
    final r = await db.query('artists', where: 'id = ?', whereArgs: [id]);
    if (r.isEmpty) return null;
    final a = Artist.fromJson(jsonDecode(r.first['json'] as String) as Map<String, dynamic>);
    final albums = _albums(await db.query('albums', where: 'artist_id = ?', whereArgs: [id], orderBy: 'year, pos, name_lc'));
    return Artist(
      id: a.id,
      name: a.name,
      coverArt: a.coverArt,
      albumCount: albums.length,
      starred: a.starred,
      albums: albums,
    );
  }

  Future<List<Playlist>> playlists() async =>
      (await db.query('playlists', orderBy: 'pos, rowid'))
          .map((r) => Playlist.fromJson(jsonDecode(r['json'] as String) as Map<String, dynamic>))
          .toList();

  /// Playlist id -> its cover id.
  Future<Map<String, String>> playlistCovers() async => {for (final p in await playlists()) p.id: p.coverArt};

  /// Playlist id -> the ids of its songs.
  Future<Map<String, Set<String>>> playlistSongIds() async =>
      {for (final e in (await playlistEntries()).entries) e.key: e.value.toSet()};

  /// Playlist id -> the ids of its songs, in the playlist's order (a song that's in it twice is listed twice).
  Future<Map<String, List<String>>> playlistEntries() async {
    final m = <String, List<String>>{};
    for (final r in await db.rawQuery('SELECT playlist_id, song_id FROM playlist_songs ORDER BY playlist_id, pos')) {
      (m[r['playlist_id'] as String] ??= []).add(r['song_id'] as String);
    }
    return m;
  }

  Future<List<Song>> playlistSongs(String id) async => _songs(
    await db.rawQuery(
      'SELECT COALESCE(s.json, x.json) AS json FROM playlist_songs ps LEFT JOIN songs s ON s.id = ps.song_id '
      'LEFT JOIN extra_songs x ON x.id = ps.song_id '
      'WHERE ps.playlist_id = ? AND COALESCE(s.json, x.json) IS NOT NULL ORDER BY ps.pos',
      [id],
    ),
  );

  /// Songs on the phone's copy of the library whose artist is [name] (any case).
  Future<List<Song>> songsByArtist(String name) async =>
      _songs(await db.query('songs', where: 'artist_lc = ?', whereArgs: [name.toLowerCase()]));

  Future<List<Song>> songsByIds(List<String> ids) async {
    final out = <Song>[];
    for (var i = 0; i < ids.length; i += 500) {
      final chunk = ids.skip(i).take(500).toList();
      out.addAll(
        _songs(await db.query('songs', where: 'id IN (${List.filled(chunk.length, '?').join(',')})', whereArgs: chunk)),
      );
    }
    return out;
  }

  /// Your liked songs, in the server's order (see [replaceLibrary]); one hearted here since the sync comes first.
  Future<List<Song>> starredSongs() async =>
      _songs(await db.query('songs', where: 'starred > 0', orderBy: 'starred, artist_lc, pos'));

  Future<List<Song>> songsByGenre(String genre, {int limit = 100000, int offset = 0}) async => _songs(
    await db.query(
      'songs',
      where: 'genre = ?',
      whereArgs: [genre],
      orderBy: 'artist_lc, album_lc, track, id',
      limit: limit,
      offset: offset,
    ),
  );

  Future<Map<String, int>> genreSongCounts() async => {
    for (final r in await db.rawQuery("SELECT genre, COUNT(*) AS n FROM songs WHERE genre != '' GROUP BY genre"))
      r['genre'] as String: r['n'] as int,
  };

  /// Your liked albums, in the server's order (see [replaceLibrary]).
  Future<List<Album>> starredAlbums() async =>
      _albums(await db.query('albums', where: 'starred > 0', orderBy: 'starred, pos, name_lc'));

  Future<List<Album>> albumsByIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    return _albums(
      await db.query('albums', where: 'id IN (${List.filled(ids.length, '?').join(',')})', whereArgs: ids),
    );
  }

  Future<List<Artist>> artistsByIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    return (await db.query(
      'artists',
      where: 'id IN (${List.filled(ids.length, '?').join(',')})',
      whereArgs: ids,
    )).map((r) => Artist.fromJson(jsonDecode(r['json'] as String) as Map<String, dynamic>)).toList();
  }

  Future<SearchIndex> _readIndex() async {
    final f = Folder();
    String s(Object? v) => v is String ? f(v) : '';
    int n(Object? v) => v is int ? v : 0;
    // (a very large library: a frame is drawn now and then while its names are read)
    final breath = Breath();
    final songs = <SearchEntry>[];
    for (final r in await db.rawQuery('SELECT id, title_lc, artist_lc, album_lc, genre, year FROM songs')) {
      songs.add(
        SearchEntry(
          r['id'] as String,
          fold((r['title_lc'] as String?) ?? ''),
          artist: s(r['artist_lc']),
          album: s(r['album_lc']),
          genre: s(r['genre']),
          year: n(r['year']),
        ),
      );
      if (songs.length % 512 == 0) await breath.take();
    }
    final albums = [
      for (final r in await db.rawQuery('SELECT id, name_lc, artist_lc, genre, year FROM albums'))
        SearchEntry(
          r['id'] as String,
          s(r['name_lc']),
          artist: s(r['artist_lc']),
          genre: s(r['genre']),
          year: n(r['year']),
        ),
    ];
    final artists = [
      for (final r in await db.rawQuery('SELECT id, name_lc FROM artists'))
        SearchEntry(r['id'] as String, s(r['name_lc'])),
    ];
    return SearchIndex(songs: songs, albums: albums, artists: artists);
  }

  /// The copy of the library, searched as Conductor searches (search_text.dart): misspelt words, accents and
  /// signs forgiven, the best matches first, `artist:` `album:` `title:` `genre:` `year:` to narrow it down.
  Future<SearchResult> search(String q) async {
    final query = SearchQuery.parse(q);
    if (!query.hasNames) return const SearchResult();
    final index = await _names();
    final found = await index.find(query);
    List<T> inOrder<T>(List<String> ids, List<T> got, String Function(T) id) {
      final by = {for (final x in got) id(x): x};
      return [for (final i in ids) ?by[i]];
    }

    return SearchResult(
      artists: inOrder(found.artists, await artistsByIds(found.artists), (a) => a.id),
      albums: inOrder(found.albums, await albumsByIds(found.albums), (a) => a.id),
      songs: inOrder(found.songs, await songsByIds(found.songs), (s) => s.id),
    );
  }

  // ── Downloads ──
  Future<void> addDownload(Song s, String path, int size) => db.insert('downloads', {
    'song_id': s.id,
    'path': path,
    'size': size,
    'added': DateTime.now().millisecondsSinceEpoch,
    'json': jsonEncode(s.toJson()),
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<void> removeDownload(String songId) => db.delete('downloads', where: 'song_id = ?', whereArgs: [songId]);
  Future<void> removeDownloads(Iterable<String> songIds) async {
    final b = db.batch();
    for (final id in songIds) {
      b.delete('downloads', where: 'song_id = ?', whereArgs: [id]);
    }
    await b.commit(noResult: true);
  }

  /// Whether the library file [file] lists any downloads. (Can't tell, e.g. a damaged file: true.)
  static Future<bool> hasDownloads(String file) async {
    final path = p.join(await getDatabasesPath(), file);
    if (!await databaseExists(path)) return false;
    try {
      final d = await openDatabase(path, readOnly: true, singleInstance: false);
      try {
        return (await d.rawQuery('SELECT 1 FROM downloads LIMIT 1')).isNotEmpty;
      } finally {
        await d.close();
      }
    } catch (_) {
      return true;
    }
  }

  /// Whether the library file of another server or account on this device lists [path] as a download.
  /// (Can't tell, e.g. a damaged file: true, so nothing it may need is deleted.)
  Future<bool> otherLibraryHas(String path) async {
    final dir = await getDatabasesPath();
    final others = <String>[];
    try {
      for (final f in Directory(dir).listSync()) {
        final name = p.basename(f.path);
        if (f is File && name.startsWith('encore') && name.endsWith('.db') && name != file) others.add(f.path);
      }
    } catch (_) {
      return true;
    }
    for (final o in others) {
      try {
        final d = await openDatabase(o, readOnly: true, singleInstance: false);
        try {
          final r = await d.rawQuery('SELECT 1 FROM downloads WHERE path = ? LIMIT 1', [path]);
          if (r.isNotEmpty) return true;
        } finally {
          await d.close();
        }
      } catch (_) {
        return true;
      }
    }
    return false;
  }

  Future<Map<String, String>> downloadPaths() async => {
    for (final r in await db.query('downloads', columns: ['song_id', 'path']))
      r['song_id'] as String: r['path'] as String,
  };

  Future<List<(Song, String, int)>> downloads() async => (await db.query('downloads', orderBy: 'added DESC'))
      .map(
        (r) => (
          Song.fromJson(jsonDecode(r['json'] as String) as Map<String, dynamic>),
          r['path'] as String,
          (r['size'] as int?) ?? 0,
        ),
      )
      .toList();
}
