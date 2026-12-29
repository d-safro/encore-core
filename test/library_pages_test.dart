// Library › Albums and a genre's page on a pretend server that hands albums and songs out a page at a time.
import 'dart:convert';
import 'dart:io';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/library.dart';
import 'package:encore_core/ui/widgets.dart';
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

/// 300 albums, [played] of them played by this account.
class _Server {
  _Server({this.played = 300});
  final int played;
  Duration delay = Duration.zero;
  bool failing = false;
  final asked = <String>[];
  static String _n(int i) => '$i'.padLeft(4, '0');

  late final client = MockClient((r) async {
    final m = r.url.pathSegments.last.replaceAll('.view', '');
    final q = {...r.url.queryParameters, if (r.body.isNotEmpty) ...Uri.splitQueryString(r.body)};
    int p(String k, int d) => int.tryParse(q[k] ?? '') ?? d;
    Map<String, dynamic> body = {};
    if (m == 'getAlbumList2') {
      final type = q['type']!, size = p('size', 10).clamp(0, 500), from = p('offset', 0);
      asked.add('$type@$from');
      final (kind, total) = type == 'recent' ? ('Recent', played) : ('Name', 300);
      body = {
        'albumList2': {
          'album': [
            for (var i = from; i < from + size && i < total; i++)
              {'id': '$kind$i', 'name': '$kind ${_n(i)}', 'artist': 'X', 'artistId': 'x', 'songCount': 1},
          ],
        },
      };
    }
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    return http.Response(
      jsonEncode({
        'subsonic-response': failing && m == 'getAlbumList2'
            ? {'status': 'failed', 'version': '1.16.1', 'error': {'code': 0, 'message': 'Broken'}}
            : {'status': 'ok', 'version': '1.16.1', ...body},
      }),
      200,
    );
  });
}

Future<void> _pump(WidgetTester t, _Server server, Widget page, {Size size = const Size(1200, 900)}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final c = ProviderContainer(overrides: [
    clientProvider.overrideWithValue(
      SubsonicClient(const Credentials('https://music.example.test', 'demo', 'demo'), httpClient: server.client),
    ),
    offlineProvider.overrideWithValue(false),
    downloadsProvider.overrideWith(_NoDownloads.new),
  ]);
  addTearDown(c.dispose);
  audioHandler = EncoreAudioHandler(c);
  await t.pumpWidget(UncontrolledProviderScope(container: c, child: MaterialApp(home: page)));
  addTearDown(() async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 5));
  });
  await t.pump();
}

Future<void> _settle(WidgetTester t, [int ms = 1500]) async {
  for (var i = 0; i < ms ~/ 50; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _sort(WidgetTester t, String from, String to) async {
  await t.tap(find.text(from));
  await _settle(t, 100);
  await t.tap(find.widgetWithText(MenuItemButton, to));
  await _settle(t, 50);
}

String _first(WidgetTester t) => t.widget<AlbumCard>(find.byType(AlbumCard).first).album.name;
int _listed(WidgetTester t) =>
    (t.widget<SliverGrid>(find.byType(SliverGrid)).delegate as SliverChildBuilderDelegate).childCount!;

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    await databaseFactory.setDatabasesPath((await Directory.systemTemp.createTemp('library-pages')).path);
    libraryDb = await LibraryDb.open();
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  for (final played in [300, 45]) {
    testWidgets('a sort picked while albums load is the one shown ($played played)', (t) async {
      final server = _Server(played: played)..delay = const Duration(seconds: 1);
      await _pump(t, server, const LibraryScreen(initialTab: 2));
      await _settle(t, 300);
      await _sort(t, 'Recently played', 'Name');
      await _settle(t, 3000);
      expect(_first(t), 'Name 0000');
      expect(server.asked, ['recent@0', 'alphabeticalByName@0']);
      await t.drag(find.byType(CustomScrollView), const Offset(0, -9000));
      await _settle(t, 3000);
      expect(server.asked.last, 'alphabeticalByName@60');
      expect(_listed(t), 120);
    });
  }

  testWidgets('a window that all the first albums fit in gets more', (t) async {
    final server = _Server();
    await _pump(t, server, const LibraryScreen(initialTab: 2), size: const Size(3840, 2081));
    await _settle(t);
    final scroll = t.state<ScrollableState>(
      find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable)).first,
    );
    expect(server.asked.take(2), ['recent@0', 'recent@60']);
    expect(scroll.position.maxScrollExtent, greaterThan(0));
    final some = _listed(t);
    expect(some, lessThan(300), reason: 'only what fills the window');
    // a bigger window
    t.view.physicalSize = const Size(7680, 4000);
    await _settle(t);
    expect(_listed(t), greaterThan(some));
  });

  testWidgets("a page that can't be had isn't asked for over and over", (t) async {
    final server = _Server();
    await _pump(t, server, const LibraryScreen(initialTab: 2), size: const Size(3840, 2081));
    server.failing = true;
    server.asked.clear();
    t.view.physicalSize = const Size(7680, 4000);
    await _settle(t, 5000);
    expect(server.asked.length, lessThan(2));
  });

  testWidgets('an account that has played nothing is told so, and shown the way to the albums', (t) async {
    final server = _Server(played: 0);
    await _pump(t, server, const LibraryScreen(initialTab: 2));
    await _settle(t);
    expect(find.textContaining('scanned your music'), findsNothing);
    expect(find.text('Nothing played yet'), findsOneWidget);
    await t.tap(find.text('Show all albums'));
    await _settle(t);
    expect(_first(t), 'Name 0000');
    expect(find.widgetWithText(TextButton, 'Name'), findsOneWidget, reason: 'the sort button says so too');
  });
}
