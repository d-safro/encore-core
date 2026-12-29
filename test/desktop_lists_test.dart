// The computer's lists and pages, on a pretend server.
import 'dart:io';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/browse.dart';
import 'package:encore_core/ui/widgets.dart' show SongTile;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/fake_server.dart';

const _creds = Credentials('https://music.example.test', 'demo', 'demo');

class _Account extends AccountNotifier {
  @override
  Future<Credentials?> build() async => _creds;
}

class _NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _pump(WidgetTester t, Widget page, {Size size = const Size(1000, 900)}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final container = ProviderContainer(overrides: [
    accountProvider.overrideWith(_Account.new),
    clientProvider.overrideWithValue(SubsonicClient(_creds, httpClient: fakeServer())),
    offlineProvider.overrideWithValue(false),
    downloadsProvider.overrideWith(_NoDownloads.new),
  ]);
  addTearDown(container.dispose);
  audioHandler = EncoreAudioHandler(container);
  await t.pumpWidget(UncontrolledProviderScope(container: container, child: MaterialApp(home: page)));
  await _settle(t);
  addTearDown(() async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 5));
  });
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    await databaseFactory.setDatabasesPath((await Directory.systemTemp.createTemp('desktop-lists')).path);
    libraryDb = await LibraryDb.open();
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({'settings': '{}'});
    prefs = await SharedPreferences.getInstance();
    playlistStore = FakePlaylists([FakePlaylist('pl1', 'Road trip', ['s0-0', 's1-1', 's2-2', 's3-3'])]);
  });
  tearDown(() => playlistStore = null);

  testWidgets("the ⋯ of a song in your playlist's wide list has what a right click has", (t) async {
    await _pump(t, const PlaylistScreen(id: 'pl1'));
    await t.tap(find.descendant(of: find.byType(SongTile).first, matching: find.byTooltip('More')));
    await _settle(t);
    expect(find.text('Go to album'), findsOneWidget);
    expect(find.text('Remove from this playlist'), findsOneWidget);
  });
}
