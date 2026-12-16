// More pages that use the desktop window's width: a show's page with an album's header, radio stations and
// folders as cards side by side, and Appearance drawn and worded for a window (no phone, no phone-only options).
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:encore_core/core/appearance.dart';
import 'package:encore_core/core/platform.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/appearance.dart';
import 'package:encore_core/ui/screens/browse.dart';
import 'package:encore_core/ui/screens/following.dart';
import 'package:encore_core/ui/screens/settings.dart';
import 'package:encore_core/ui/screens/podcasts.dart';
import 'package:encore_core/ui/state.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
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

/// A library with nothing downloaded (the real one answers from another thread, which a widget test's clock
/// never waits for).
class _EmptyDb extends Fake implements LibraryDb {
  @override
  Future<List<(Song, String, int)>> downloads() async => const [];
  @override
  Future<List<Song>> allSongs({int limit = 100000, int offset = 0}) async => const [];
}

Future<ProviderContainer> _pump(
  WidgetTester t,
  Widget page, {
  List<Override> overrides = const [],
  Size size = const Size(1200, 900),
  SubsonicClient? client,
}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final container = ProviderContainer(
    overrides: [
      clientProvider.overrideWithValue(client),
      offlineProvider.overrideWithValue(false),
      downloadsProvider.overrideWith(_NoDownloads.new),
      ...overrides,
    ],
  );
  addTearDown(container.dispose);
  audioHandler = EncoreAudioHandler(container); // a player with nothing in it (rows ask what's playing)
  await t.pumpWidget(UncontrolledProviderScope(container: container, child: MaterialApp(home: page)));
  await t.pump();
  await t.pump();
  // let go of the page and the player's timers when the test ends
  addTearDown(() async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 5));
  });
  return container;
}

/// A server that answers one folder: two folders and two songs in it.
SubsonicClient _folderServer() => SubsonicClient(
  const Credentials('http://server', 'me', 'pw'),
  httpClient: MockClient((req) async {
    Map<String, dynamic> body = {'status': 'failed', 'error': {'code': 70, 'message': 'not here'}};
    if (req.url.path.contains('getMusicDirectory')) {
      body = {
        'status': 'ok',
        'directory': {
          'id': 'd1',
          'child': [
            {'id': 'd2', 'title': 'Live recordings', 'isDir': true},
            {'id': 'd3', 'title': 'Studio', 'isDir': true},
            {'id': 's1', 'title': 'Lighthouse', 'artist': 'Marisol Vega', 'isDir': false, 'duration': 150},
            {'id': 's2', 'title': 'Paper Moon', 'artist': 'Marisol Vega', 'isDir': false, 'duration': 200},
          ],
        },
      };
    }
    return http.Response(
      jsonEncode({'subsonic-response': body}),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }),
);

const _stations = [
  InternetRadio('r1', 'Harbour FM', 'https://stream.harbour.example/live', 'https://www.harbour.example/'),
  InternetRadio('r2', 'Jazz Lounge 24/7', 'http://jazz.example:8000/stream.mp3', ''),
  InternetRadio('r3', 'Night Shift Ambient', 'https://night.example/a', 'https://night.example'),
];

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath((await Directory.systemTemp.createTemp('desktop_pages')).path);
    libraryDb = await LibraryDb.open();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  test('an address under a name: no "https://", no "www.", no bare slash at the end', () {
    expect(tidyAddress('https://www.harbour.example/'), 'harbour.example');
    expect(tidyAddress('http://jazz.example:8000/stream.mp3'), 'jazz.example:8000/stream.mp3');
    expect(tidyAddress('HTTPS://WWW.Night.example/listen/'), 'Night.example/listen');
    expect(tidyAddress('  radio.example  '), 'radio.example');
    expect(tidyAddress(''), '');
  });

  test('cards go as many across as fit at a readable width, and never none', () {
    expect(RowCardGrid.across(0), 1);
    expect(RowCardGrid.across(250), 1);
    expect(RowCardGrid.across(484), 1); // the smallest window's page
    expect(RowCardGrid.across(608), 2);
    expect(RowCardGrid.across(1168), 3);
    expect(RowCardGrid.across(1900), 6);
  });

  group('Internet radio', () {
    testWidgets('the stations are cards side by side, each with its tidy address and its menu', (t) async {
      await _pump(t, const RadioScreen(), overrides: [radiosProvider.overrideWith((ref) async => _stations)]);
      for (final r in _stations) {
        expect(find.text(r.name), findsOneWidget);
      }
      if (!isDesktop) return;
      expect(find.byType(RowCard), findsNWidgets(3));
      // the site when the station has one, else where it streams from
      expect(find.text('harbour.example'), findsOneWidget);
      expect(find.text('jazz.example:8000/stream.mp3'), findsOneWidget);
      final a = t.getRect(find.byType(RowCard).at(0)), b = t.getRect(find.byType(RowCard).at(1));
      expect(a.top, b.top, reason: 'on one row');
      expect(b.left, greaterThan(a.right));
      expect(a.width, greaterThanOrEqualTo(RowCardGrid.minWidth));
      expect(find.byTooltip('More'), findsNWidgets(3));
      expect(t.takeException(), isNull);
    });

    testWidgets('the station that is playing says so', (t) async {
      await _pump(
        t,
        const RadioScreen(),
        overrides: [
          radiosProvider.overrideWith((ref) async => _stations),
          mediaItemProvider.overrideWith((ref) => Stream.value(const MediaItem(id: 'radio-r2', title: 'Jazz Lounge 24/7'))),
        ],
      );
      if (!isDesktop) return;
      final mark = find.byWidgetPredicate((w) => w is Icon && w.semanticLabel == 'Playing');
      expect(mark, findsOneWidget);
      final playing = t.widget<RowCard>(find.ancestor(of: mark, matching: find.byType(RowCard)));
      expect(playing.title, 'Jazz Lounge 24/7');
    });

    testWidgets('a narrow window: one card a row, nothing overflows, long names are cut', (t) async {
      await _pump(
        t,
        const RadioScreen(),
        size: const Size(380, 700),
        overrides: [
          radiosProvider.overrideWith(
            (ref) async => const [
              InternetRadio('r1', 'A station with a very long name that cannot fit on one line of a card', 'https://a.example', ''),
              InternetRadio('r2', 'B', 'https://b.example', ''),
            ],
          ),
        ],
      );
      expect(t.takeException(), isNull);
      if (!isDesktop) return;
      final a = t.getRect(find.byType(RowCard).at(0)), b = t.getRect(find.byType(RowCard).at(1));
      expect(b.top, greaterThan(a.bottom - 1));
    });

    testWidgets('no stations: says so in the middle of the page', (t) async {
      await _pump(t, const RadioScreen(), overrides: [radiosProvider.overrideWith((ref) async => const <InternetRadio>[])]);
      expect(find.textContaining('No radio stations yet'), findsOneWidget);
      if (isDesktop) expect(find.byType(EmptyState), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  });

  group('Folders', () {
    testWidgets('folders side by side, the songs in the folder under them', (t) async {
      await _pump(t, const FoldersScreen(id: 'd1', title: 'Marisol Vega'), client: _folderServer());
      for (var i = 0; i < 5; i++) {
        await t.pump(const Duration(milliseconds: 20));
      }
      expect(find.text('Marisol Vega'), findsWidgets);
      expect(find.text('Live recordings'), findsOneWidget);
      expect(find.text('Studio'), findsOneWidget);
      expect(find.text('Lighthouse'), findsOneWidget);
      expect(find.text('Paper Moon'), findsOneWidget);
      expect(t.takeException(), isNull);
      if (!isDesktop) return;
      expect(find.byType(RowCard), findsNWidgets(2));
      final a = t.getRect(find.byType(RowCard).at(0)), b = t.getRect(find.byType(RowCard).at(1));
      expect(a.top, b.top, reason: 'on one row');
      expect(t.getTopLeft(find.text('Lighthouse')).dy, greaterThan(a.bottom), reason: 'songs under the folders');
      expect(
        find.descendant(of: find.byType(RowCard), matching: find.byTooltip('More')),
        findsNothing,
        reason: 'a folder has no menu, so no button for one',
      );
    });
  });

  group('a podcast\'s page', () {
    final show = PodcastChannel(
      id: 'pc1',
      title: 'The Listening Room',
      author: 'Northbound Static',
      description: 'Stories about music and the people who make it.',
      unplayed: 2,
      episodes: [
        for (var i = 0; i < 4; i++)
          PodcastEpisode(
            id: 'e$i',
            channelId: 'pc1',
            title: 'Episode ${120 - i}',
            duration: 1800,
            published: DateTime(2026, 11, 20 - i),
            played: i >= 2,
          ),
      ],
    );

    testWidgets('has an album\'s header: the big title, who makes it, how many episodes', (t) async {
      await _pump(t, const PodcastScreen(id: 'pc1'), overrides: [podcastProvider('pc1').overrideWith((ref) async => show)]);
      expect(find.text('Northbound Static'), findsOneWidget);
      expect(find.text('4 episodes · 2 new'), findsOneWidget);
      expect(find.textContaining('Play latest: Episode 120'), findsOneWidget);
      expect(find.text('Episodes'), findsOneWidget);
      expect(t.takeException(), isNull);
      if (!isDesktop) return;
      expect(find.byType(CollectionHeader), findsOneWidget);
      final title = find.descendant(of: find.byType(CollectionHeader), matching: find.text('The Listening Room'));
      expect(title, findsOneWidget);
      // the header's art runs up under the page's bar, as on an album
      expect(t.getTopLeft(find.byType(CollectionHeader)).dy, 0);
      // the title is beside the cover, the button under both
      final cover = t.getRect(find.byWidgetPredicate((w) => w is Cover && w.size == 200));
      expect(t.getTopLeft(title).dx, greaterThan(cover.right));
      expect(t.getTopLeft(find.textContaining('Play latest')).dy, greaterThan(cover.bottom));
    });

    testWidgets('fits a narrow window', (t) async {
      await _pump(
        t,
        const PodcastScreen(id: 'pc1'),
        size: const Size(420, 800),
        overrides: [podcastProvider('pc1').overrideWith((ref) async => show)],
      );
      expect(find.text('The Listening Room'), findsWidgets);
      expect(t.takeException(), isNull);
    });
  });

  testWidgets('Following with no one followed says so in the middle of the page', (t) async {
    await _pump(t, const FollowingScreen());
    expect(find.text('No one yet'), findsOneWidget);
    expect(find.textContaining('Follow on an artist\'s page'), findsOneWidget);
    expect(t.takeException(), isNull);
    if (!isDesktop) return;
    final text = t.getCenter(find.text('No one yet'));
    expect(text.dx, closeTo(600, 1));
    expect(text.dy, greaterThan(350), reason: 'it sat at the top of the tab');
  });

  testWidgets('Downloads on a wide window: the switches stay near their names', (t) async {
    await _pump(
      t,
      const DownloadsScreen(),
      size: const Size(1800, 900),
      overrides: [dbProvider.overrideWithValue(_EmptyDb())],
    );
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 20));
    }
    final liked = find.widgetWithText(SwitchListTile, 'Liked songs');
    expect(liked, findsOneWidget);
    final right = t.getRect(find.descendant(of: liked, matching: find.byType(Switch))).right;
    expect(right, isDesktop ? lessThanOrEqualTo(optionsWidth) : greaterThan(1700));
    expect(t.takeException(), isNull);
  });

  group('Appearance on the desktop', () {
    Future<ProviderContainer> open(WidgetTester t, {Size size = const Size(1400, 900)}) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final c = ProviderContainer();
      addTearDown(c.dispose);
      await t.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: MaterialApp(
            theme: ThemeData(extensions: [AppLook.from(c.read(settingsProvider))]),
            home: const AppearanceScreen(),
          ),
        ),
      );
      return c;
    }

    testWidgets('each look is drawn as a window, not a phone', (t) async {
      await open(t);
      expect(find.byType(LookPreview), findsNWidgets(Look.values.length));
      final size = t.getSize(find.byType(LookPreview).first);
      if (isDesktop) {
        expect(size, const Size(LookPreview.deskWidth, LookPreview.deskHeight));
        expect(size.width, greaterThan(size.height));
      } else {
        expect(size, const Size(LookPreview.width, LookPreview.height));
      }
      // the names under the drawings are all on screen at once
      for (final l in Look.values) {
        expect(t.getRect(find.text(l.label)).right, lessThan(1400));
      }
      expect(t.takeException(), isNull);
    });

    testWidgets('every look draws without overflowing, whatever the options', (t) async {
      for (final l in Look.values) {
        for (final extra in [
          <String, Object>{},
          {'showGreeting': false, 'showQuickPills': false, 'albumGrid': false, 'compact': true},
          {'cardSize': 'large', 'corners': 'round', 'highContrast': true, 'albumGrid': true},
          {'cardSize': 'small', 'albumGrid': false},
        ]) {
          await t.pumpWidget(
            MaterialApp(home: Center(child: LookPreview(settings: l.applyTo(const Settings()).copyWith(extra)))),
          );
          expect(t.takeException(), isNull, reason: '${l.label} $extra');
        }
      }
    });

    testWidgets('the phone\'s player bar and tabs have no options here, and nothing is called the phone\'s', (t) async {
      await open(t);
      final page = find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down);
      // to the end of the page: every option has been built by then
      await t.scrollUntilVisible(find.text('Blurred artwork behind'), 300, scrollable: page);
      await t.pumpAndSettle();
      if (isDesktop) {
        expect(find.text('Player bar'), findsNothing);
        expect(find.text('Tabs'), findsNothing);
        expect(find.text('Tab names'), findsNothing);
        expect(find.textContaining('phone'), findsNothing);
        expect(find.textContaining('Phone'), findsNothing);
      } else {
        await t.scrollUntilVisible(find.text('Tab names'), 300, scrollable: page);
        expect(find.text('Player bar'), findsOneWidget);
      }
    });

    testWidgets('a wide window: a switch stays near its name', (t) async {
      await open(t, size: const Size(1800, 900));
      final pureBlack = find.widgetWithText(SwitchListTile, 'Pure black');
      expect(pureBlack, findsOneWidget);
      final right = t.getRect(find.descendant(of: pureBlack, matching: find.byType(Switch))).right;
      if (isDesktop) {
        expect(right, lessThanOrEqualTo(optionsWidth));
      } else {
        expect(right, greaterThan(1700));
      }
      // and on a small one the page is as wide as the window lets it be
      await open(t, size: const Size(700, 900));
      await t.pump();
      expect(t.getRect(find.descendant(of: pureBlack, matching: find.byType(Switch))).right, greaterThan(600));
      expect(t.takeException(), isNull);
    });

    test('a look\'s line of text does not promise a player bar the desktop does not change', () {
      for (final l in Look.values) {
        expect(l.desktopDescription.toLowerCase(), isNot(contains('player bar')), reason: l.label);
        expect(l.desktopDescription, isNotEmpty);
      }
    });
  });
}
