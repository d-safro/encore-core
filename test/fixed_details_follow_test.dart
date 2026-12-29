// "Fix details" (Conductor's encore.tags): the album you came from, the Downloads list and the queue follow.
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:encore_core/core/appearance.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/events.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/song_details.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/browse.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_audio.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late Map<String, Object?> song; // on the server; its album goes by the album's name
  late ProviderContainer c;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    JustAudioPlatform.instance = FakeAudio();
  });

  final server = MockClient((req) async {
    final u = req.method == 'POST' ? req.url.replace(query: req.body) : req.url;
    final q = u.queryParameters;
    http.Response answer(Map<String, Object?> b, {String status = 'ok'}) =>
        http.Response(jsonEncode({'subsonic-response': {'status': status, 'version': '1.16.1', ...b}}), 200);
    final first = q['offset'] != '500' && q['songOffset'] != '500';
    final album = {'id': song['albumId'], 'name': song['album'], 'artist': 'Someone', 'songCount': 1};
    return switch (u.pathSegments.last) {
      'getAlbumList2' => answer({'albumList2': {'album': [if (first) album]}}),
      'getAlbum' => q['id'] == song['albumId']
          ? answer({'album': {...album, 'song': [song]}})
          : answer({'error': {'code': 70, 'message': 'Album not found'}}, status: 'failed'),
      'search3' => answer({'searchResult3': {'song': [if (first) song]}}),
      _ => answer({}),
    };
  });

  Future<void> begin(WidgetTester t) async {
    t.view.physicalSize = const Size(1000, 2000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.runAsync(() async {
      song = {'id': 's1', 'title': 'Zebra', 'artist': 'Someone', 'album': 'Old', 'albumId': 'al-Old', 'duration': 100};
      tmp = await Directory.systemTemp.createTemp('fixed');
      final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
      m.setMockMethodCallHandler(const MethodChannel('encore/system'), (_) async => true);
      m.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/connectivity_status'), (_) async => null);
      await databaseFactory.setDatabasesPath(tmp.path);
      libraryDb = await LibraryDb.open(file: 'fixed.db');
      await FileDownloader().resetUpdates();
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      c = ProviderContainer(overrides: [
        clientProvider.overrideWithValue(SubsonicClient(const Credentials('https://server.test', 'me', 'pw'), httpClient: server)),
        offlineProvider.overrideWithValue(false),
        liveEventsProvider.overrideWithValue(null),
        connectivityProvider.overrideWith((ref) => Stream.value([ConnectivityResult.wifi])),
      ]);
      audioHandler = EncoreAudioHandler(c);
      await c.read(syncProvider.notifier).sync();
      final s = Song.fromJson(song);
      final f = File('${tmp.path}/s1.mp3')..writeAsBytesSync(List.filled(600 * 1024, 1));
      await libraryDb.addDownload(s, f.path, 600 * 1024);
      await audioHandler.playSongs([s]);
    });
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(theme: ThemeData(extensions: [AppLook.from(const Settings())]), home: const AlbumScreen(id: 'al-Old')),
    ));
    await settle(t);
    expect(find.text('Zebra'), findsWidgets);
    addTearDown(() async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 5));
      await t.runAsync(() async {
        await audioHandler.clearQueue(); // (not disposed: the player still asks it)
        await libraryDb.close();
        await tmp.delete(recursive: true);
      });
    });
  }

  testWidgets('a new title shows on the album page at once, then in Downloads and in the queue', (t) async {
    await begin(t);
    song = {...song, 'title': 'Quagga'};
    c.read(detailsChangedProvider.notifier).changed();
    await t.pump();
    expect(find.text('Zebra'), findsWidgets, reason: 'what is shown stays up while it is asked for');
    await settle(t);
    expect(find.text('Quagga'), findsWidgets);
    expect(find.text('Zebra'), findsNothing);
    await t.pump(const Duration(seconds: 3)); // the sync that follows
    await settle(t);
    expect(await t.runAsync(() async => (await libraryDb.downloads()).single.$1.title), 'Quagga');
    expect((audioHandler.songs.single.title, audioHandler.mediaItem.value?.title), ('Quagga', 'Quagga'));
  });

  testWidgets("an album whose only song moved to another one stays up: it isn't an error", (t) async {
    await begin(t);
    song = {...song, 'album': 'New', 'albumId': 'al-New'};
    c.read(detailsChangedProvider.notifier).changed();
    for (var i = 0; i < 5; i++) {
      await settle(t);
      expect(find.text('Zebra'), findsWidgets);
      expect(find.text('Album not found'), findsNothing);
    }
  });
}

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 12; i++) {
    await t.pump(const Duration(milliseconds: 100));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
  }
}
