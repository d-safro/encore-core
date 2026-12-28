// "Get" on an album: the songs of it you don't have yet (⬇) are downloaded by your server. On an album you have part
// of, that's a heart on each missing song (a heart on the album itself downloads nothing), and pressing Get twice
// takes nothing back.
import 'dart:convert';
import 'dart:io';

import 'package:encore_core/core/appearance.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/browse.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

Map<String, Object?> _missing(int i) => {'id': 'dz-t-$i', 'title': '⬇ Missing $i', 'artist': 'Alpha', 'albumId': 'al-1'};

/// What was asked: "star id=dz-t-1,dz-t-2", "unstar albumId=al-1".
final _hearts = <String>[];
bool _fail = false;

http.Client _server() => MockClient((req) async {
  final u = req.method == 'POST' ? req.url.replace(query: req.body) : req.url;
  final q = u.queryParametersAll, method = u.pathSegments.last;
  http.Response ok(Map<String, Object?> b) =>
      http.Response.bytes(utf8.encode(jsonEncode({'subsonic-response': {'status': 'ok', 'version': '1.16.1', ...b}})), 200);
  switch (method) {
    case 'star' || 'unstar':
      if (_fail) return http.Response('no', 500);
      _hearts.add('$method ${[for (final k in ['id', 'albumId']) if (q[k] != null) '$k=${q[k]!.join(',')}'].join(' ')}');
    case 'getAlbum' when q['id']!.single == 'al-1':
      return ok({
        'album': {
          'id': 'al-1', 'name': 'First', 'artist': 'Alpha',
          'song': [{'id': 'tr-1', 'title': 'Mine', 'albumId': 'al-1'}, _missing(1), _missing(2)],
        },
      });
    case 'getAlbum':
      return ok({
        'album': {
          'id': 'dz-a-7', 'name': '⬇ Whole', 'artist': 'Alpha', 'song': [_missing(3)],
          if (_hearts.contains('star albumId=dz-a-7')) 'starred': '2026-01-01T00:00:00Z',
        },
      });
  }
  return ok({});
});

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    await databaseFactory.setDatabasesPath((await Directory.systemTemp.createTemp('get_album')).path);
    libraryDb = await LibraryDb.open();
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    _hearts.clear();
    _fail = false;
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t, String id) async {
    t.view.physicalSize = const Size(1000, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final box = ProviderContainer(overrides: [
      clientProvider.overrideWithValue(
        SubsonicClient(const Credentials('http://conductor.test', 'me', 'pw'), httpClient: _server()),
      ),
      offlineProvider.overrideWithValue(false),
      downloadsProvider.overrideWith(_NoDownloads.new),
    ]);
    audioHandler = EncoreAudioHandler(box);
    addTearDown(() async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 5));
      box.dispose();
    });
    await t.pumpWidget(UncontrolledProviderScope(
      container: box,
      child: MaterialApp(theme: ThemeData(extensions: [AppLook.from(const Settings())]), home: AlbumScreen(id: id)),
    ));
    await settle(t);
  }

  Future<void> press(WidgetTester t) async {
    await t.tap(find.text('Get'));
    await settle(t);
  }

  testWidgets('an album you have part of: Get asks for the missing songs and says so', (t) async {
    await open(t, 'al-1');
    expect(find.text("2 songs aren't in your library"), findsOneWidget);
    await press(t);
    expect(_hearts, ['star id=dz-t-1,dz-t-2']);
    expect(find.text('Downloading 2 songs to your library'), findsOneWidget);
    await press(t);
    expect(_hearts.where((h) => h.startsWith('unstar')), isEmpty, reason: 'a second press takes nothing back');
  });

  testWidgets('an album you have nothing of: the whole album, and a second press keeps it', (t) async {
    await open(t, 'dz-a-7');
    await press(t);
    expect(_hearts, ['star albumId=dz-a-7']);
    expect(find.textContaining('Downloading "'), findsOneWidget);
    await press(t);
    expect(_hearts, everyElement('star albumId=dz-a-7'));
  });

  testWidgets('the server says no: it says so', (t) async {
    await open(t, 'al-1');
    _fail = true;
    await press(t);
    expect(find.textContaining("Couldn't get"), findsOneWidget);
  });
}
