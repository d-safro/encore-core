// Offline, a playlist's own page shows its cover as the sidebar and the lists do: the page used to get the
// playlist without its cover id (an empty square with the playlist icon), and a picture the cache only had
// small (from a list) didn't show large.
import 'dart:io';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:file/local.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _server = 'https://music.example';

/// The picture cache, as files in a folder: only what [coverAtOtherSize] uses.
class _FolderCache implements BaseCacheManager {
  _FolderCache(this.dir);
  final Directory dir;
  final files = <String, File>{};

  void put(String id, int size, List<int> bytes) =>
      files['$_server|$id|$size'] = File('${dir.path}/${files.length}.jpg')..writeAsBytesSync(bytes);

  @override
  Future<FileInfo?> getFileFromCache(String key, {bool ignoreMemCache = false}) async {
    final f = files[key];
    return f == null
        ? null
        : FileInfo(
            const LocalFileSystem().file(f.path),
            FileSource.Cache,
            DateTime.now().add(const Duration(days: 30)),
            key,
          );
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

List<int> _picture(int seed) => [0xFF, 0xD8, 0xFF, for (var i = 0; i < 300; i++) (i * seed) % 256];

void main() {
  group('the playlist from the copy of the library', () {
    late LibraryDb db;
    late Directory tmp;

    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      tmp = await Directory.systemTemp.createTemp('offline_playlist_cover');
      await databaseFactory.setDatabasesPath(tmp.path);
      db = await LibraryDb.open(file: 'offline_playlist_cover.db');
      await db.replaceLibrary(
        artists: const [],
        albums: const [],
        songs: const [
          Song(id: 's1', title: 'Tin Man', artist: 'America', album: 'Holiday'),
          Song(id: 's2', title: 'American Pie', artist: 'Don McLean', album: 'American Pie'),
        ],
        playlists: const [
          Playlist(id: 'p1', name: 'Car', comment: 'Synced from Spotify', coverArt: 'pl-p1_65a0'),
          Playlist(id: 'p2', name: 'No picture'),
        ],
        playlistSongs: const {
          'p1': ['s2', 's1'],
          'p2': ['s1'],
        },
      );
    });

    tearDownAll(() async {
      await db.close();
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('has its cover, as the list of playlists does', () async {
      final repo = Repo(null, db, true, const Settings());
      final listed = (await repo.playlists()).firstWhere((p) => p.id == 'p1');
      final page = await repo.playlist('p1');
      expect(page.coverArt, 'pl-p1_65a0');
      expect(page.coverArt, listed.coverArt);
      expect(page.name, 'Car');
      expect(page.comment, 'Synced from Spotify');
      expect([for (final s in page.songs) s.id], ['s2', 's1']);
      expect((await repo.playlist('p2')).coverArt, '');
    });
  });

  group('a cover the picture cache has at another size', () {
    late Directory dir;
    late _FolderCache cache;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('covers');
      cache = _FolderCache(dir);
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('the sizes covers are asked for', () {
      expect([for (final px in [22, 200, 201, 500, 501, 4000]) coverBucket(px)], [200, 200, 500, 500, 1000, 1000]);
    });

    test('only small (a list showed it): that one shows large too', () async {
      cache.put('pl-p1', 200, _picture(3));
      final f = await coverAtOtherSize(cache, _server, 'pl-p1', 1000);
      expect(f?.path, cache.files['$_server|pl-p1|200']!.path);
      expect((await coverAtOtherSize(cache, _server, 'pl-p1', 500))?.path, f?.path);
    });

    test('the largest there is', () async {
      cache.put('pl-p1', 200, _picture(3));
      cache.put('pl-p1', 500, _picture(5));
      final f = await coverAtOtherSize(cache, _server, 'pl-p1', 1000);
      expect(f?.path, cache.files['$_server|pl-p1|500']!.path);
    });

    test("nothing, another cover's, another server's, or not a picture: none", () async {
      expect(await coverAtOtherSize(cache, _server, 'pl-p1', 1000), isNull);
      cache.put('pl-p2', 200, _picture(3));
      expect(await coverAtOtherSize(cache, _server, 'pl-p1', 1000), isNull);
      expect(await coverAtOtherSize(cache, 'https://other.example', 'pl-p2', 1000), isNull);
      cache.put('pl-p1', 200, ('{"error":"not found"}' * 10).codeUnits); // what the server sent while it had trouble
      expect(await coverAtOtherSize(cache, _server, 'pl-p1', 1000), isNull);
      // the size asked for isn't "another size" (that one was looked for already)
      cache.put('pl-p3', 1000, _picture(7));
      expect(await coverAtOtherSize(cache, _server, 'pl-p3', 1000), isNull);
    });
  });
}
