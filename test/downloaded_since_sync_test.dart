// The copy of the library on this device is made anew at most every 12 hours. A playlist or album you keep downloaded
// (and a song you download) is put into it at once, so it can be opened and found offline straight away.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, Object?> song(String id, String title, {String album = 'Old', bool mine = true}) => {
  'id': id, 'title': title, 'artist': 'Someone', 'album': album, 'albumId': 'al-$album', 'inLibrary': mine,
};

/// A pretend server: what it has now.
class Server {
  var songs = [song('s1', 'Zebra'), song('s2', 'Apple')];
  var albums = [
    {'id': 'al-Old', 'name': 'Old', 'artist': 'Someone'},
  ];
  var playlists = {
    'Chill': ['s2'],
  };
  final asked = <String>[];
  Completer<void>? hold; // the playlists answer once this is done
  var asking = Completer<void>(); // they were asked for while [hold] is there

  http.Client get client => MockClient((req) async {
    final u = req.method == 'POST' ? req.url.replace(query: req.body) : req.url;
    final m = u.pathSegments.last, q = u.queryParameters;
    asked.add(m);
    http.Response ok(Map<String, Object?> b) =>
        http.Response(jsonEncode({'subsonic-response': {'status': 'ok', 'version': '1.16.1', ...b}}), 200);
    switch (m) {
      case 'getAlbumList2':
        return ok({'albumList2': {'album': q['offset'] == '0' ? albums : const []}});
      case 'getAlbum':
        return ok({
          'album': {
            ...albums.firstWhere((a) => a['id'] == q['id']),
            'song': [for (final s in songs) if (s['albumId'] == q['id']) s],
          },
        });
      case 'search3':
        return ok({'searchResult3': {'song': q['songOffset'] == '0' ? [for (final s in songs) if (s['inLibrary'] == true) s] : const []}});
      case 'getPlaylists':
        if (hold != null && !asking.isCompleted) asking.complete();
        await hold?.future;
        return ok({'playlists': {'playlist': [for (final k in playlists.keys) {'id': k, 'name': k}]}});
      case 'getPlaylist':
        return ok({
          'playlist': {
            'id': q['id'], 'name': q['id'],
            'entry': [for (final id in playlists[q['id']]!) songs.firstWhere((s) => s['id'] == id)],
          },
        });
    }
    return ok({});
  });
}

class _Off extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;
}

final _off = NotifierProvider<_Off, bool>(_Off.new);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late Server srv;
  late ProviderContainer c;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('since_sync');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    m.setMockMethodCallHandler(const MethodChannel('encore/system'), (_) async => true);
    await databaseFactory.setDatabasesPath(tmp.path);
    libraryDb = await LibraryDb.open(file: 'since_sync.db');
    await FileDownloader().resetUpdates(); // (its updates can be listened to once: each test's downloads anew)
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    srv = Server();
    c = ProviderContainer(overrides: [
      clientProvider.overrideWithValue(
        SubsonicClient(const Credentials('https://server.test', 'me', 'pw'), httpClient: srv.client),
      ),
      offlineProvider.overrideWith((ref) => ref.watch(_off)),
      connectivityProvider.overrideWith((ref) => Stream.value([ConnectivityResult.wifi])),
    ]);
    // (its files are here already: nothing is fetched)
    for (final (id, title) in [('s1', 'Zebra'), ('s2', 'Apple'), ('s9', 'Brandnew'), ('s8', 'Borrowed')]) {
      final f = File(p.join(tmp.path, '$id.mp3'))..writeAsBytesSync(List.filled(600 * 1024, 1));
      await libraryDb.addDownload(Song.fromJson(song(id, title, album: id == 's9' ? 'Fresh' : 'Old')), f.path, 600 * 1024);
    }
    await c.read(downloadsProvider.notifier).loaded;
    await c.read(syncProvider.notifier).sync();
    srv.asked.clear();
  });
  tearDown(() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    c.dispose();
    await libraryDb.close();
    await tmp.delete(recursive: true);
  });

  DownloadsNotifier dl() => c.read(downloadsProvider.notifier);
  Repo online() => c.read(repoProvider);
  Repo offline() {
    c.read(_off.notifier).set(true);
    final r = c.read(repoProvider);
    expect(r.online, isFalse);
    return r;
  }

  test('an album and a playlist downloaded since the last sync open offline, and their songs are found', () async {
    srv.songs.add(song('s9', 'Brandnew', album: 'Fresh'));
    srv.albums.add({'id': 'al-Fresh', 'name': 'Fresh', 'artist': 'Someone'});
    srv.playlists['Trip'] = ['s9', 's1'];
    await dl().pin('playlist:Trip', (await online().playlist('Trip')).songs);
    await dl().pin('album:al-Fresh', (await online().album('al-Fresh')).songs);
    expect(srv.asked, isNot(contains('getArtists')), reason: 'without a sync of everything');
    final repo = offline();
    expect([for (final x in await repo.playlists()) x.name], ['Chill', 'Trip']);
    expect([for (final s in (await repo.playlist('Trip')).songs) s.id], ['s9', 's1']);
    expect([for (final s in (await repo.album('al-Fresh')).songs) s.id], ['s9']);
    expect([for (final s in (await repo.search('Brandnew')).songs) s.id], ['s9']);
    expect([for (final a in await repo.albums('recent', size: 60)) a.name], containsAll(['Fresh', 'Old']));
  });

  test('"Recently played" offline: every album with downloads once, a page at a time', () async {
    srv.albums = [for (var i = 0; i < 70; i++) if (i != 5) {'id': 'al-A$i', 'name': 'A$i', 'artist': 'Someone'}];
    await c.read(syncProvider.notifier).sync();
    await libraryDb.db.delete('downloads');
    for (var i = 0; i < 70; i++) {
      final s = Song.fromJson(song('t$i', 'T$i', album: 'A$i'));
      await libraryDb.db.insert('downloads', {'song_id': s.id, 'path': '/x$i', 'size': 1, 'added': 1000 - i, 'json': jsonEncode(s.toJson())});
    }
    final repo = offline();
    final pages = [for (final at in [0, 60, 69]) [for (final a in await repo.albums('recent', size: 60, offset: at)) a.name]];
    // (A5 isn't in the copy of the library: left out, and the page isn't cut short for it)
    expect(pages, [[for (var i = 0; i < 61; i++) if (i != 5) 'A$i'], [for (var i = 61; i < 70; i++) 'A$i'], isEmpty]);
  });

  test('a kept playlist that changed: the next look at it brings the copy along, and what left it is noted', () async {
    await dl().pin('playlist:Chill', (await online().playlist('Chill')).songs);
    srv.songs.add(song('s8', 'Borrowed', mine: false)); // someone else's, on a server with a library for each account
    srv.playlists['Chill'] = ['s8', 's1'];
    await dl().refreshPins();
    expect(await libraryDb.leftovers(), {'s2'}, reason: 'a resync offers to take it off the device');
    final repo = offline();
    expect([for (final s in (await repo.playlist('Chill')).songs) s.id], ['s8', 's1']);
    expect([for (final s in await libraryDb.allSongs()) s.id], ['s1', 's2'], reason: 'the library lists only yours');
  });

  test('a change made while the library is syncing is in the copy too, once that sync is over', () async {
    final sync = c.read(syncProvider.notifier);
    srv.hold = Completer<void>();
    final first = sync.sync();
    await srv.asking.future; // the songs were read; its playlists are on their way
    srv.songs[1] = song('s2', 'Apple fixed');
    final follows = [sync.syncAgain(), sync.syncAgain()]; // (two changes make one)
    srv.hold!.complete();
    await Future.wait([first, ...follows]);
    expect((await libraryDb.songsByIds(['s2'])).single.title, 'Apple fixed');
    expect(srv.asked.where((m) => m == 'getArtists'), hasLength(2));
    expect(c.read(syncProvider).running, isFalse);
    // with none running it's just a sync
    srv.songs[1] = song('s2', 'Apple again');
    await sync.syncAgain();
    expect((await libraryDb.songsByIds(['s2'])).single.title, 'Apple again');
  });

  test('a new song downloaded by itself is found offline', () async {
    await dl().download([Song.fromJson(song('s9', 'Brandnew', album: 'Fresh'))], manual: true);
    expect([for (final s in (await offline().search('Brandnew')).songs) s.id], ['s9']);
  });
}
