import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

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

  static Future<LibraryDb> open({String file = 'encore.db'}) async {
    final path = p.join(await getDatabasesPath(), file);
    final db = await openDatabase(
      path,
      version: 2,
      // 2: extra_songs (songs of your playlists that aren't in your library)
      onUpgrade: (db, from, _) async {
        if (from < 2) await db.execute('CREATE TABLE IF NOT EXISTS extra_songs(id TEXT PRIMARY KEY, json TEXT)');
      },
      onCreate: (db, _) async {
        final b = db.batch();
        b.execute(
          'CREATE TABLE songs(id TEXT PRIMARY KEY, json TEXT, album_id TEXT, artist_id TEXT, '
          'title_lc TEXT, artist_lc TEXT, album_lc TEXT, genre TEXT, starred INTEGER, year INTEGER, track INTEGER, disc INTEGER)',
        );
        b.execute('CREATE INDEX songs_album ON songs(album_id)');
        b.execute('CREATE INDEX songs_artist ON songs(artist_id)');
        b.execute(
          'CREATE TABLE albums(id TEXT PRIMARY KEY, json TEXT, artist_id TEXT, name_lc TEXT, artist_lc TEXT, '
          'year INTEGER, created TEXT, genre TEXT, starred INTEGER, play_count INTEGER)',
        );
        b.execute('CREATE TABLE artists(id TEXT PRIMARY KEY, json TEXT, name_lc TEXT, starred INTEGER)');
        b.execute('CREATE TABLE playlists(id TEXT PRIMARY KEY, json TEXT)');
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
  Future<void> replaceLibrary({
    required List<Artist> artists,
    required List<Album> albums,
    required List<Song> songs,
    required List<Playlist> playlists,
    required Map<String, List<String>> playlistSongs,
    List<Song> extraSongs = const [],
  }) async {
    _namesChanged();
    await db.transaction((tx) async {
      for (final t in ['songs', 'albums', 'artists', 'playlists', 'playlist_songs', 'extra_songs']) {
        await tx.delete(t);
      }
      final b = tx.batch();
      // songs of your playlists that aren't in your library (an account with its own library): kept beside it,
      // so the playlists are whole offline and the library lists only what's yours
      final mine = {for (final s in songs) s.id};
      for (final s in extraSongs) {
        if (mine.add(s.id)) b.insert('extra_songs', {'id': s.id, 'json': jsonEncode(s.toJson())});
      }
      for (final a in artists) {
        b.insert('artists', {
          'id': a.id,
          'json': jsonEncode(a.toJson()),
          'name_lc': a.name.toLowerCase(),
          'starred': a.starred ? 1 : 0,
        });
      }
      for (final a in albums) {
        b.insert('albums', {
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
        });
      }
      for (final s in songs) {
        b.insert('songs', _songRow(s));
      }
      for (final pl in playlists) {
        b.insert('playlists', {'id': pl.id, 'json': jsonEncode(pl.toJson())});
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
      columns: ['title_lc', 'artist_lc', 'album_lc'],
      where: 'id = ?',
      whereArgs: [s.id],
    );
    if (had.isNotEmpty &&
        (had.first['title_lc'] != s.title.toLowerCase() ||
            had.first['artist_lc'] != s.artist.toLowerCase() ||
            had.first['album_lc'] != s.album.toLowerCase())) {
      _namesChanged();
    }
    await db.update('songs', _songRow(s), where: 'id = ?', whereArgs: [s.id]);
    await db.update('downloads', {'json': jsonEncode(s.toJson())}, where: 'song_id = ?', whereArgs: [s.id]);
  }

  Future<DateTime?> lastSync() async {
    final r = await db.query('meta', where: 'key = ?', whereArgs: ['synced']);
    return r.isEmpty ? null : DateTime.tryParse(r.first['value'] as String);
  }

  // ── Reading ──
  List<Song> _songs(List<Map<String, Object?>> rows) =>
      rows.map((r) => Song.fromJson(jsonDecode(r['json'] as String) as Map<String, dynamic>)).toList();
  List<Album> _albums(List<Map<String, Object?>> rows) =>
      rows.map((r) => Album.fromJson(jsonDecode(r['json'] as String) as Map<String, dynamic>)).toList();

  Future<int> songCount() async => Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM songs')) ?? 0;

  Future<List<Song>> allSongs({int limit = 100000, int offset = 0}) async =>
      _songs(await db.query('songs', orderBy: 'artist_lc, album_lc, disc, track', limit: limit, offset: offset));

  Future<List<Album>> albums({String orderBy = 'name_lc', int limit = 100000, int offset = 0, String? genre}) async =>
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
    orderBy: 'name_lc',
  )).map((r) => Artist.fromJson(jsonDecode(r['json'] as String) as Map<String, dynamic>)).toList();

  Future<Album?> album(String id) async {
    final r = await db.query('albums', where: 'id = ?', whereArgs: [id]);
    if (r.isEmpty) return null;
    final a = _albums(r).first;
    final songs = _songs(await db.query('songs', where: 'album_id = ?', whereArgs: [id], orderBy: 'disc, track'));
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
    final albums = _albums(await db.query('albums', where: 'artist_id = ?', whereArgs: [id], orderBy: 'year'));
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
      (await db.query('playlists'))
          .map((r) => Playlist.fromJson(jsonDecode(r['json'] as String) as Map<String, dynamic>))
          .toList();

  /// Playlist id -> its cover id.
  Future<Map<String, String>> playlistCovers() async => {for (final p in await playlists()) p.id: p.coverArt};

  /// Playlist id -> the ids of its songs.
  Future<Map<String, Set<String>>> playlistSongIds() async {
    final m = <String, Set<String>>{};
    for (final r in await db.rawQuery('SELECT playlist_id, song_id FROM playlist_songs')) {
      (m[r['playlist_id'] as String] ??= {}).add(r['song_id'] as String);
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

  Future<List<Song>> starredSongs() async =>
      _songs(await db.query('songs', where: 'starred = 1', orderBy: 'artist_lc'));

  Future<List<Song>> songsByGenre(String genre) async =>
      _songs(await db.query('songs', where: 'genre = ?', whereArgs: [genre], orderBy: 'artist_lc, album_lc, track'));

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

  /// The details kept with each download (title, artist, album, track, cover) become the library copy's: after a
  /// sync, the Downloads list and albums offline say what the server says. Returns how many read differently now
  /// (a play count or a heart alone isn't counted).
  Future<int> downloadsFollowLibrary() async {
    final rows = await db.rawQuery(
      'SELECT d.song_id AS id, d.json AS old, COALESCE(s.json, x.json) AS new FROM downloads d '
      'LEFT JOIN songs s ON s.id = d.song_id LEFT JOIN extra_songs x ON x.id = d.song_id '
      'WHERE COALESCE(s.json, x.json) IS NOT NULL AND COALESCE(s.json, x.json) != d.json',
    );
    if (rows.isEmpty) return 0;
    Song song(Object? json) => Song.fromJson(jsonDecode(json as String) as Map<String, dynamic>);
    var changed = 0;
    final b = db.batch();
    for (final r in rows) {
      final was = song(r['old']), now = song(r['new']);
      if (was.title != now.title ||
          was.artist != now.artist ||
          was.album != now.album ||
          was.albumId != now.albumId ||
          was.track != now.track ||
          was.disc != now.disc ||
          was.coverArt != now.coverArt) {
        changed++;
      }
      b.update('downloads', {'json': r['new']}, where: 'song_id = ?', whereArgs: [r['id']]);
    }
    await b.commit(noResult: true);
    return changed;
  }

  /// The details of one download, as the server has them now.
  Future<void> updateDownload(Song s) =>
      db.update('downloads', {'json': jsonEncode(s.toJson())}, where: 'song_id = ?', whereArgs: [s.id]);

  /// Downloaded songs that the library copy doesn't have (neither your library nor your playlists).
  Future<List<Song>> downloadsNotInLibrary() async => _songs(
    await db.rawQuery(
      'SELECT json FROM downloads WHERE song_id NOT IN (SELECT id FROM songs) '
      'AND song_id NOT IN (SELECT id FROM extra_songs)',
    ),
  );

  /// The ids of every song the library copy has: your library's and your playlists'.
  Future<Set<String>> knownSongIds() async => {
    for (final r in await db.rawQuery('SELECT id FROM songs UNION SELECT id FROM extra_songs')) r['id'] as String,
  };

  /// What each collection kept downloaded holds, by the library copy: `library`, `starred`, `album:<id>`,
  /// `playlist:<id>` -> song ids. Null for an album or playlist the copy doesn't have (it can't say what was in it).
  Future<Map<String, Set<String>?>> keptSongIds(Iterable<String> pins) async {
    Future<Set<String>> ids(String sql, [List<Object?> args = const []]) async => {
      for (final r in await db.rawQuery(sql, args)) r['id'] as String,
    };
    Future<bool> has(String table, String id) async =>
        (await db.rawQuery('SELECT 1 FROM $table WHERE id = ? LIMIT 1', [id])).isNotEmpty;
    final out = <String, Set<String>?>{};
    for (final k in pins) {
      if (k == 'library') {
        out[k] = await ids('SELECT id FROM songs');
      } else if (k == 'starred') {
        out[k] = await ids('SELECT id FROM songs WHERE starred = 1');
      } else if (k.startsWith('album:')) {
        final id = k.substring(6);
        out[k] = await has('albums', id) ? await ids('SELECT id FROM songs WHERE album_id = ?', [id]) : null;
      } else if (k.startsWith('playlist:')) {
        final id = k.substring(9);
        out[k] = await has('playlists', id)
            ? await ids('SELECT song_id AS id FROM playlist_songs WHERE playlist_id = ?', [id])
            : null;
      }
    }
    return out;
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
