// "Resync with the server" (data/resync.dart): the saved library becomes exactly what the server has, in the server's
// own order (songs, artists, playlists, each playlist's songs, your liked songs), all of it or nothing; the downloads
// take the server's current details; what the server no longer has is found and listed, and leaves the device only
// when asked to.
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/resync.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, Object?> song(String id, String title, {String artist = 'Someone', String album = 'An Album', int? track}) => {
  'id': id,
  'title': title,
  'artist': artist,
  'album': album,
  'albumId': 'al-$album',
  'track': ?track,
};

/// A pretend server: what it has, in the order it lists it.
class Server {
  var songs = <Map<String, Object?>>[]; // your library
  var others = <Map<String, Object?>>[]; // on the server, not in your library
  var artists = <Map<String, Object?>>[];
  var albums = <Map<String, Object?>>[];
  var playlists = <String, List<String>>{}; // id (its name too) -> song ids
  var liked = <String>[]; // song ids, the newest heart first
  final failing = <String>{}; // methods, or playlist ids, that answer with an error
  final dropping = <String>{}; // methods that get no answer at all (the connection drops)
  final asked = <String>[];

  Map<String, Object?>? _song(String id) {
    for (final s in songs) {
      if (s['id'] == id) return s;
    }
    for (final s in others) {
      if (s['id'] == id) return {...s, 'inLibrary': false};
    }
    return null;
  }

  http.Response _ok(Map<String, Object?> body) =>
      http.Response(jsonEncode({'subsonic-response': {'status': 'ok', 'version': '1.16.1', ...body}}), 200);
  http.Response _error(int code, String message) => http.Response(
    jsonEncode({'subsonic-response': {'status': 'failed', 'error': {'code': code, 'message': message}}}),
    200,
  );

  http.Client get client => MockClient((req) async {
    final u = req.method == 'POST' ? req.url.replace(query: req.body) : req.url;
    final m = u.pathSegments.last, q = u.queryParameters;
    asked.add(m);
    if (dropping.contains(m)) throw http.ClientException('Connection closed');
    if (failing.contains(m) || (m == 'getPlaylist' && failing.contains(q['id']))) return _error(0, 'The server is busy');
    switch (m) {
      case 'getArtists':
        return _ok({'artists': {'index': [{'artist': artists}]}});
      case 'getAlbumList2':
        return _ok({'albumList2': {'album': albums.skip(int.parse(q['offset'] ?? '0')).take(int.parse(q['size'] ?? '50')).toList()}});
      case 'search3':
        final from = int.parse(q['songOffset'] ?? '0'), n = int.parse(q['songCount'] ?? '20');
        return _ok({'searchResult3': {'song': songs.skip(from).take(n).toList()}});
      case 'getStarred2':
        return _ok({'starred2': {'song': [for (final id in liked) ?_song(id)]}});
      case 'getPlaylists':
        return _ok({'playlists': {'playlist': [for (final e in playlists.entries) {'id': e.key, 'name': e.key, 'songCount': e.value.length}]}});
      case 'getPlaylist':
        final ids = playlists[q['id']];
        if (ids == null) return _error(70, 'Playlist not found');
        return _ok({'playlist': {'id': q['id'], 'name': q['id'], 'entry': [for (final id in ids) ?_song(id)]}});
      case 'getSong':
        final s = _song(q['id'] ?? '');
        return s == null ? _error(70, 'Song not found') : _ok({'song': s});
    }
    return _ok({});
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late Server srv;
  final leftQueue = <String>{};
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    ResyncNotifier.leaveQueue = (ids) async => leftQueue.addAll(ids);
  });
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('resync');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    m.setMockMethodCallHandler(const MethodChannel('encore/system'), (_) async => true);
    await databaseFactory.setDatabasesPath(tmp.path);
    libraryDb = await LibraryDb.open(file: 'resync.db');
    await FileDownloader().resetUpdates(); // (its updates can be listened to once: each test's downloads anew)
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    leftQueue.clear();
    srv = Server()
      ..songs = [
        song('s1', 'Zebra', artist: 'Abba', track: 2),
        song('s2', 'Apple', artist: 'Zappa', track: 1),
        song('s3', 'Mango', artist: 'Moby'),
      ]
      ..artists = [
        {'id': 'ar2', 'name': 'The Beatles'}, // the server files it under B
        {'id': 'ar1', 'name': 'Moby'},
        {'id': 'ar3', 'name': 'Zappa'},
      ]
      ..albums = [
        {'id': 'al2', 'name': 'The Wall', 'artist': 'Pink Floyd'}, // under W
        {'id': 'al1', 'name': 'Zenyatta', 'artist': 'The Police'},
      ]
      ..playlists = {
        'Road trip': ['s3', 's1', 's3'], // not by name, and one song twice
        'Chill': ['s2'],
      }
      ..liked = ['s2', 's3'];
  });
  tearDown(() async {
    await libraryDb.close();
    await tmp.delete(recursive: true);
  });

  ProviderContainer container() {
    final client = SubsonicClient(const Credentials('https://server.test', 'me', 'pw'), httpClient: srv.client);
    final c = ProviderContainer(overrides: [
      clientProvider.overrideWithValue(client),
      offlineProvider.overrideWithValue(false),
      connectivityProvider.overrideWith((ref) => Stream.value([ConnectivityResult.wifi])),
    ]);
    addTearDown(c.dispose);
    c.read(syncProvider);
    c.read(downloadsProvider);
    return c;
  }

  /// A song on this device: a file big enough to count as audio, listed as a download.
  Future<void> downloaded(Song s) async {
    final f = File(p.join(tmp.path, '${s.id}.mp3'));
    await f.writeAsBytes(List.filled(600 * 1024, 1));
    await libraryDb.addDownload(s, f.path, 600 * 1024);
  }

  List<String> ids(Iterable<Song> l) => [for (final s in l) s.id];

  group('the saved library', () {
    test('lists everything in the order the server gave it', () async {
      final c = container();
      expect(await c.read(resyncProvider.notifier).run(), isNotNull);
      final db = libraryDb;
      expect(ids(await db.allSongs()), ['s1', 's2', 's3']); // (by artist it would be s1, s3, s2)
      expect([for (final a in await db.artists()) a.name], ['The Beatles', 'Moby', 'Zappa']);
      expect([for (final a in await db.albums()) a.name], ['The Wall', 'Zenyatta']);
      expect([for (final pl in await db.playlists()) pl.name], ['Road trip', 'Chill']);
      expect(ids(await db.playlistSongs('Road trip')), ['s3', 's1', 's3']);
      expect(ids(await db.playlistSongs('Chill')), ['s2']);
      expect(ids(await db.starredSongs()), ['s2', 's3']); // the newest heart first, as the server lists them
    });

    test('pages of songs come back whole, and a song the server lists twice is kept once', () async {
      srv.songs = [for (var i = 0; i < 1203; i++) song('n$i', 'Song $i'), song('n7', 'Song 7')];
      final c = container();
      final r = await c.read(resyncProvider.notifier).run();
      expect(r!.songs, 1203);
      final all = ids(await libraryDb.allSongs());
      expect(all.length, 1203);
      expect(all.take(3), ['n0', 'n1', 'n2']);
      expect(all.last, 'n1202');
    });

    test('follows the server when it changes: a song gone, a playlist reordered, one deleted', () async {
      final c = container();
      await c.read(resyncProvider.notifier).run();
      srv.songs.removeWhere((s) => s['id'] == 's2');
      srv.playlists = {'Road trip': ['s1', 's3']};
      srv.liked = ['s3'];
      final r = await c.read(resyncProvider.notifier).run();
      expect(r!.songs, 2);
      expect(r.playlists, 1);
      expect(ids(await libraryDb.allSongs()), ['s1', 's3']);
      expect([for (final pl in await libraryDb.playlists()) pl.name], ['Road trip']);
      expect(ids(await libraryDb.playlistSongs('Road trip')), ['s1', 's3']);
      expect(ids(await libraryDb.starredSongs()), ['s3']);
    });

    test('a song of a playlist that is not in your library is still in the playlist', () async {
      srv.others = [song('x1', 'Borrowed')];
      srv.playlists['Chill'] = ['s2', 'x1'];
      final c = container();
      await c.read(resyncProvider.notifier).run();
      expect(ids(await libraryDb.playlistSongs('Chill')), ['s2', 'x1']);
      expect(ids(await libraryDb.allSongs()), ['s1', 's2', 's3']); // and not in the library
    });

    test('a library saved by an older Encore opens, and takes the order at its next sync', () async {
      final path = p.join(tmp.path, 'old.db');
      final old = await openDatabase(
        path,
        version: 2,
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE songs(id TEXT PRIMARY KEY, json TEXT, album_id TEXT, artist_id TEXT, '
            'title_lc TEXT, artist_lc TEXT, album_lc TEXT, genre TEXT, starred INTEGER, year INTEGER, track INTEGER, disc INTEGER)',
          );
          await db.execute(
            'CREATE TABLE albums(id TEXT PRIMARY KEY, json TEXT, artist_id TEXT, name_lc TEXT, artist_lc TEXT, '
            'year INTEGER, created TEXT, genre TEXT, starred INTEGER, play_count INTEGER)',
          );
          await db.execute('CREATE TABLE artists(id TEXT PRIMARY KEY, json TEXT, name_lc TEXT, starred INTEGER)');
          await db.execute('CREATE TABLE playlists(id TEXT PRIMARY KEY, json TEXT)');
          await db.execute('CREATE TABLE playlist_songs(playlist_id TEXT, pos INTEGER, song_id TEXT)');
          await db.execute('CREATE TABLE downloads(song_id TEXT PRIMARY KEY, path TEXT, size INTEGER, added INTEGER, json TEXT)');
          await db.execute('CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)');
          await db.execute('CREATE TABLE extra_songs(id TEXT PRIMARY KEY, json TEXT)');
          for (final (id, artist) in [('a', 'zappa'), ('b', 'abba')]) {
            await db.insert('songs', {
              'id': id,
              'json': jsonEncode(Song(id: id, title: id, artist: artist).toJson()),
              'artist_lc': artist,
              'title_lc': id,
              'album_lc': '',
              'starred': id == 'a' ? 1 : 0,
            });
          }
        },
      );
      await old.close();
      final db = await LibraryDb.open(file: 'old.db');
      addTearDown(db.close);
      expect(ids(await db.allSongs()), ['b', 'a']); // as before: by artist
      expect(ids(await db.starredSongs()), ['a']);
      await db.replaceLibrary(
        artists: const [],
        albums: const [],
        songs: const [Song(id: 'a', title: 'a', artist: 'zappa'), Song(id: 'b', title: 'b', artist: 'abba')],
        playlists: const [],
        playlistSongs: const {},
      );
      expect(ids(await db.allSongs()), ['a', 'b']);
    });

    test('a song hearted here since the sync is first among the liked songs; the others keep their places', () async {
      final c = container();
      await c.read(resyncProvider.notifier).run();
      await libraryDb.updateSong(Song.fromJson({...song('s1', 'Zebra', artist: 'Abba'), 'starred': '2026-12-18T00:00:00Z'}));
      await libraryDb.updateSong(Song.fromJson({...song('s3', 'Mango', artist: 'Moby'), 'starred': 'x', 'userRating': 5}));
      expect(ids(await libraryDb.starredSongs()), ['s1', 's2', 's3']);
    });
  });

  group('all of it or nothing', () {
    test('a playlist the server will not give stops the resync: the copy stays as it was', () async {
      final c = container();
      await c.read(resyncProvider.notifier).run();
      srv.songs.removeAt(0);
      srv.playlists['Chill'] = ['s3'];
      srv.failing.add('Road trip');
      expect(await c.read(resyncProvider.notifier).run(), isNull);
      expect(c.read(resyncProvider).error, contains('nothing was changed'));
      expect(c.read(resyncProvider).running, isFalse);
      expect(c.read(syncProvider).running, isFalse);
      expect(ids(await libraryDb.allSongs()), ['s1', 's2', 's3']);
      expect(ids(await libraryDb.playlistSongs('Chill')), ['s2']);
    });

    test('the everyday sync carries on past it, and that playlist keeps the songs it had', () async {
      final c = container();
      await c.read(resyncProvider.notifier).run();
      srv.playlists['Chill'] = ['s3'];
      srv.failing.add('Road trip');
      await c.read(syncProvider.notifier).sync();
      expect(c.read(syncProvider).message, contains('saved'));
      expect(ids(await libraryDb.playlistSongs('Road trip')), ['s3', 's1', 's3']);
      expect(ids(await libraryDb.playlistSongs('Chill')), ['s3']);
    });

    test('a server that lists no songs where it had some changes nothing', () async {
      final c = container();
      await c.read(resyncProvider.notifier).run();
      await downloaded(const Song(id: 's1', title: 'Zebra'));
      srv.songs = [];
      srv.playlists = {};
      expect(await c.read(resyncProvider.notifier).run(), isNull);
      expect(c.read(resyncProvider).error, contains('no songs'));
      expect(ids(await libraryDb.allSongs()), ['s1', 's2', 's3']);
      expect((await libraryDb.downloads()).length, 1);
    });

    test('offline: said so, and nothing asked of the server', () async {
      final client = SubsonicClient(const Credentials('https://server.test', 'me', 'pw'), httpClient: srv.client);
      final c = ProviderContainer(overrides: [clientProvider.overrideWithValue(client), offlineProvider.overrideWithValue(true)]);
      addTearDown(c.dispose);
      expect(await c.read(resyncProvider.notifier).run(), isNull);
      expect(c.read(resyncProvider).error, contains("can't be reached"));
      expect(srv.asked, isEmpty);
    });
  });

  group('the downloads', () {
    test('take the details the server has now', () async {
      await downloaded(const Song(id: 's1', title: 'Zebra (old name)', artist: 'Abba', album: 'Old Album', track: 9));
      await downloaded(const Song(id: 's2', title: 'Apple', artist: 'Zappa', album: 'An Album', albumId: 'al-An Album', track: 1));
      final c = container();
      final r = await c.read(resyncProvider.notifier).run();
      expect(r!.updated, 1);
      final now = {for (final (s, _, _) in await libraryDb.downloads()) s.id: s};
      expect(now['s1']!.title, 'Zebra');
      expect(now['s1']!.album, 'An Album');
      expect(now['s1']!.track, 2);
      expect(r.extras, 0);
    });

    test('one the server no longer has is found and listed, and leaves the device only when asked to', () async {
      await downloaded(const Song(id: 's1', title: 'Zebra'));
      await downloaded(const Song(id: 'old', title: 'Deleted on the server'));
      await downloaded(const Song(id: 'pe-1', title: 'A podcast episode')); // not the music server's: left alone
      final c = container();
      final n = c.read(resyncProvider.notifier);
      final r = await n.run();
      expect(ids(r!.gone), ['old']);
      expect(r.extras, 1);
      // found, not removed
      expect(c.read(downloadsProvider.notifier).has('old'), isTrue);
      expect(File(p.join(tmp.path, 'old.mp3')).existsSync(), isTrue);
      expect(leftQueue, isEmpty);

      expect(await n.removeExtras(), 1);
      expect(c.read(downloadsProvider.notifier).has('old'), isFalse);
      expect(File(p.join(tmp.path, 'old.mp3')).existsSync(), isFalse);
      expect(leftQueue, {'old'});
      expect(c.read(downloadsProvider.notifier).has('s1'), isTrue);
      expect(c.read(downloadsProvider.notifier).has('pe-1'), isTrue);
      expect(c.read(resyncProvider).report!.extras, 0);
    });

    test('one the server has but your library does not is kept, with its details', () async {
      srv.others = [song('x1', 'Borrowed')];
      await downloaded(const Song(id: 'x1', title: 'Borrowed (old)'));
      final c = container();
      final r = await c.read(resyncProvider.notifier).run();
      expect(r!.gone, isEmpty);
      expect((await libraryDb.downloads()).single.$1.title, 'Borrowed');
    });

    test('a server that stops answering is not asked about every download, and none is taken for gone', () async {
      for (var i = 0; i < 30; i++) {
        await downloaded(Song(id: 'q$i', title: 'Song $i'));
      }
      srv.dropping.add('getSong');
      final c = container();
      final r = await c.read(resyncProvider.notifier).run();
      expect(r!.gone, isEmpty);
      expect(r.unsure, 30);
      expect(srv.asked.where((m) => m == 'getSong').length, 8); // the first few, then no more
      expect((await libraryDb.downloads()).length, 30);
    });

    test('one the server gives no answer about is not taken for gone', () async {
      await downloaded(const Song(id: 'x9', title: 'Who knows'));
      srv.failing.add('getSong');
      final c = container();
      final r = await c.read(resyncProvider.notifier).run();
      expect(r!.gone, isEmpty);
      expect(r.unsure, 1);
    });
  });

  group('playlists kept downloaded', () {
    test('what is new in one downloads; what left it is listed, unless something else keeps it', () async {
      SharedPreferences.setMockInitialValues({
        'downloadPins': ['playlist:Road trip', 'playlist:Chill'],
        'manualDownloads': ['s1'],
      });
      prefs = await SharedPreferences.getInstance();
      final c = container();
      final n = c.read(resyncProvider.notifier);
      await downloaded(const Song(id: 's1', title: 'Zebra'));
      await downloaded(const Song(id: 's2', title: 'Apple'));
      await downloaded(const Song(id: 's3', title: 'Mango'));
      c.invalidate(downloadsProvider);
      c.read(downloadsProvider);
      var r = await n.run();
      expect(r!.extras, 0);
      expect(r.downloading, 0);

      // on another device: Mango and Zebra taken out of Road trip, a new song put in; Chill untouched
      srv.songs.add(song('s4', 'New one'));
      srv.playlists['Road trip'] = ['s4'];
      r = await n.run();
      expect(r!.downloading, 1);
      expect(c.read(downloadsProvider).progress.containsKey('s4'), isTrue);
      expect(ids(r.left), ['s3']); // s1 was picked by hand, so it stays; s2 is still in Chill
      expect(r.gone, isEmpty);
      expect(c.read(downloadsProvider.notifier).has('s3'), isTrue); // listed, not removed

      expect(await n.removeExtras(), 1);
      expect(c.read(downloadsProvider.notifier).has('s3'), isFalse);
      expect(c.read(downloadsProvider.notifier).has('s1'), isTrue);
      expect(c.read(downloadsProvider.notifier).has('s2'), isTrue);
    });

    test('a song that left at an everyday sync is remembered for the resync; one put back is forgotten', () async {
      SharedPreferences.setMockInitialValues({'downloadPins': ['playlist:Road trip', 'playlist:Chill']});
      prefs = await SharedPreferences.getInstance();
      final c = container();
      await downloaded(const Song(id: 's1', title: 'Zebra'));
      await downloaded(const Song(id: 's2', title: 'Apple'));
      await downloaded(const Song(id: 's3', title: 'Mango'));
      c.invalidate(downloadsProvider);
      c.read(downloadsProvider);
      await c.read(syncProvider.notifier).sync();
      srv.playlists['Road trip'] = ['s3'];
      srv.playlists['Chill'] = [];
      await c.read(syncProvider.notifier).sync(); // the everyday sync: notes them, removes nothing
      expect(await libraryDb.leftovers(), {'s1', 's2'});
      expect((await libraryDb.downloads()).length, 3);
      srv.playlists['Chill'] = ['s2']; // put back
      final r = await c.read(resyncProvider.notifier).run();
      expect(ids(r!.left), ['s1']);
    });

    test('a playlist deleted on the server is no longer kept, and its songs are listed', () async {
      SharedPreferences.setMockInitialValues({'downloadPins': ['playlist:Chill']});
      prefs = await SharedPreferences.getInstance();
      final c = container();
      await downloaded(const Song(id: 's2', title: 'Apple'));
      c.invalidate(downloadsProvider);
      c.read(downloadsProvider);
      await c.read(resyncProvider.notifier).run();
      srv.playlists.remove('Chill');
      final r = await c.read(resyncProvider.notifier).run();
      expect(c.read(downloadsProvider).pins, isEmpty);
      expect(prefs.getStringList('downloadPins'), isEmpty);
      expect(ids(r!.left), ['s2']);
    });
  });

  test('every list on screen is asked for again after a resync', () async {
    final c = container();
    expect(c.read(resyncsProvider), 0);
    await c.read(resyncProvider.notifier).run();
    expect(c.read(resyncsProvider), 1);
    expect(c.read(resyncProvider).report!.summary, 'Matches the server: 3 songs, 2 albums, 2 playlists');
  });
}
