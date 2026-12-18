import 'dart:convert';
import 'dart:io';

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

void main() {
  group('which downloads go after a resync', () {
    Set<String> left({
      Set<String> downloaded = const {'a', 'b', 'c'},
      Map<String, Set<String>?> before = const {'playlist:p': {'a', 'b', 'c'}},
      Map<String, Set<String>?> after = const {'playlist:p': {'a', 'c'}},
      Set<String> manual = const {},
      Set<String> onServer = const {'a', 'b', 'c'},
    }) => leftKeptCollections(downloaded: downloaded, before: before, after: after, manual: manual, onServer: onServer);

    test('a song taken out of a kept playlist goes', () => expect(left(), {'b'}));

    test('unless it was downloaded on its own', () => expect(left(manual: {'b'}), isEmpty));

    test('or another kept collection still has it', () {
      expect(left(before: {'playlist:p': {'a', 'b', 'c'}, 'starred': {'b'}}, after: {'playlist:p': {'a', 'c'}, 'starred': {'b'}}), isEmpty);
    });

    test("a song the server doesn't have any more is asked about, never removed here", () {
      expect(left(onServer: {'a', 'c'}), isEmpty);
    });

    test('a kept playlist that is gone itself keeps its downloads', () {
      expect(left(after: {'playlist:p': null}), isEmpty);
    });

    test('a download that was never in a kept collection stays', () {
      expect(left(downloaded: {'a', 'b', 'c', 'z'}), {'b'});
    });

    test('nothing was known before (never synced): nothing goes', () {
      expect(left(before: {'playlist:p': null}, after: {'playlist:p': {'a'}}), isEmpty);
    });
  });

  test('what it did, in words', () {
    const r = ResyncResult(songs: 1, albums: 2, playlists: 3, renamed: 1, removed: 2, started: 1);
    expect(r.lines.first, '1 song, 2 albums and 3 playlists match the server.');
    expect(r.lines, contains('1 download got its details from the server.'));
    expect(r.lines.last, contains('2 downloads left what you keep downloaded and were removed'));
    expect(const ResyncResult(songs: 4).lines, hasLength(1));
  });

  group('a resync, end to end', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    late Directory tmp;
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('resync');
      final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
      m.setMockMethodCallHandler(const MethodChannel('encore/system'), (_) async => true);
      await databaseFactory.setDatabasesPath(tmp.path);
      libraryDb = await LibraryDb.open(file: 'resync.db');
      SharedPreferences.setMockInitialValues({
        'downloadPins': ['playlist:p1'],
        'manualDownloads': ['s4'],
      });
      prefs = await SharedPreferences.getInstance();
    });
    tearDown(() async {
      await libraryDb.close();
      await tmp.delete(recursive: true);
    });

    Song song(String id, String title, {int track = 1}) =>
        Song(id: id, title: title, artist: 'Marta Olsen', album: 'Kitchen Radio', albumId: 'al1', track: track, suffix: 'mp3');

    test('the device ends up saying what the server says, and nothing the server lost is deleted unasked', () async {
      // what the device has: the library as it was, and six downloads
      final was = [song('s1', 'Old Title'), song('s2', 'Two', track: 2), song('s3', 'Three', track: 3), song('s4', 'Four', track: 4), song('s9', 'Deleted Later', track: 9)];
      await libraryDb.replaceLibrary(
        artists: const [],
        albums: const [Album(id: 'al1', name: 'Kitchen Radio', artist: 'Marta Olsen')],
        songs: was,
        playlists: const [Playlist(id: 'p1', name: 'Morning')],
        playlistSongs: const {'p1': ['s1', 's2', 's3']},
      );
      final files = <String, File>{};
      for (final s in [...was, const Song(id: 'pe-1', title: 'An episode', suffix: 'mp3')]) {
        final f = files[s.id] = File(p.join(tmp.path, '${s.id}.mp3'))..writeAsBytesSync(List.filled(600 * 1024, 1));
        await libraryDb.addDownload(s, f.path, f.lengthSync());
      }

      // the server now: s1 renamed, the playlist is [s3, s1] (s2 taken out, the order changed), s9 deleted
      final now = [song('s1', 'New Title'), song('s2', 'Two', track: 2), song('s3', 'Three', track: 3), song('s4', 'Four', track: 4)];
      final asked = <String>[];
      final mock = MockClient((req) async {
        final m = req.url.pathSegments.last;
        final id = req.url.queryParameters['id'];
        if (m == 'getSong') {
          asked.add(id!);
          return http.Response(
            jsonEncode({'subsonic-response': {'status': 'failed', 'error': {'code': 70, 'message': 'Song not found'}}}),
            200,
          );
        }
        final Map<String, Object> body = switch (m) {
          'getArtists' => {'artists': {'index': []}},
          'getAlbumList2' => {'albumList2': {'album': [{'id': 'al1', 'name': 'Kitchen Radio', 'artist': 'Marta Olsen'}]}},
          'search3' => {'searchResult3': {'song': [for (final s in now) s.toJson()]}},
          'getPlaylists' => {'playlists': {'playlist': [{'id': 'p1', 'name': 'Morning'}]}},
          'getPlaylist' => {'playlist': {'id': 'p1', 'name': 'Morning', 'entry': [now[2].toJson(), now[0].toJson()]}},
          _ => {},
        };
        return http.Response(jsonEncode({'subsonic-response': {'status': 'ok', ...body}}), 200);
      });
      final client = SubsonicClient(const Credentials('https://a.test', 'me', 'pw'), httpClient: mock);
      final c = ProviderContainer(overrides: [clientProvider.overrideWithValue(client), offlineProvider.overrideWithValue(false)]);
      addTearDown(c.dispose);
      c.read(syncProvider);
      c.read(downloadsProvider);
      await c.read(downloadsProvider.notifier).loaded;
      expect(c.read(downloadsProvider).files.keys, containsAll(['s1', 's2', 's3', 's4', 's9', 'pe-1']));

      final r = await c.read(resyncProvider.notifier).run();
      expect(r.error, isNull);
      expect((r.songs, r.albums, r.playlists), (4, 1, 1));

      // the playlist, in the server's order
      expect([for (final s in await libraryDb.playlistSongs('p1')) s.id], ['s3', 's1']);

      // downloads: the new title; the song taken out of the kept playlist is gone, its file too
      final dl = {for (final (s, _, _) in await libraryDb.downloads()) s.id: s};
      expect(dl['s1']!.title, 'New Title');
      expect(r.renamed, 1);
      expect(dl.containsKey('s2'), isFalse);
      expect(files['s2']!.existsSync(), isFalse);
      expect(r.removed, 1);

      // downloaded on its own, a podcast episode: both stay; only the song the copy didn't know was asked about
      expect(dl.keys, containsAll(['s3', 's4', 'pe-1']));
      expect(asked, ['s9']);

      // the song the server deleted is reported and still here, until the person says to remove it
      expect([for (final s in r.gone) s.id], ['s9']);
      expect(files['s9']!.existsSync(), isTrue);
      await c.read(resyncProvider.notifier).removeGone(r.gone);
      expect(files['s9']!.existsSync(), isFalse);
      expect(c.read(downloadsProvider).files.containsKey('s9'), isFalse);
      expect(c.read(resyncProvider).running, isFalse);
    });

    test("no server: says so and changes nothing", () async {
      final c = ProviderContainer(overrides: [clientProvider.overrideWithValue(null), offlineProvider.overrideWithValue(true)]);
      addTearDown(c.dispose);
      final r = await c.read(resyncProvider.notifier).run();
      expect(r.error, isNotNull);
    });
  });
}
