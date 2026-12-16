// The desktop's Library uses the window's width: artists, podcasts and genres in grids (they were phone lists
// stretched across it), Liked songs with a playlist's header, and hints that say "click", not "tap".
import 'dart:io';

import 'package:encore_core/core/platform.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/browse.dart';
import 'package:encore_core/ui/screens/library.dart';
import 'package:encore_core/ui/screens/podcasts.dart';
import 'package:encore_core/ui/state.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// How well [text] reads on [on] (WCAG contrast ratio, 1 to 21).
double _contrast(Color text, Color on) {
  final a = text.computeLuminance(), b = on.computeLuminance();
  return (a > b ? a + 0.05 : b + 0.05) / (a > b ? b + 0.05 : a + 0.05);
}

class _NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

Future<void> _pump(WidgetTester t, Widget page, {List<Override> overrides = const [], Size size = const Size(1200, 900)}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final container = ProviderContainer(
    overrides: [
      clientProvider.overrideWithValue(null),
      offlineProvider.overrideWithValue(false),
      downloadsProvider.overrideWith(_NoDownloads.new),
      ...overrides,
    ],
  );
  addTearDown(container.dispose);
  audioHandler = EncoreAudioHandler(container); // a player with nothing in it (song rows ask what's playing)
  await t.pumpWidget(UncontrolledProviderScope(container: container, child: MaterialApp(home: page)));
  await t.pump();
  await t.pump();
  // let go of the page and the player's timers when the test ends
  addTearDown(() async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 5));
  });
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath((await Directory.systemTemp.createTemp('desktop_library')).path);
    libraryDb = await LibraryDb.open();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  test('hints name what you press with: click on a computer, tap on a phone', () {
    expect(tapWord, isDesktop ? 'Click' : 'Tap');
    expect(tapWordLower, isDesktop ? 'click' : 'tap');
  });

  group('a genre\'s colour', () {
    const names = ['Jazz', 'Hip-Hop', 'Ambient', 'Klassik', 'Русский рок', 'K-Pop', ''];
    test('is the same every time, whatever the capitals', () {
      expect(genreColor('Jazz', Brightness.dark), genreColor('Jazz', Brightness.dark));
      expect(genreColor('jazz', Brightness.dark), genreColor('JAZZ', Brightness.dark));
    });
    test('differs between genres', () {
      expect({for (final n in names) genreColor(n, Brightness.dark)}.length, greaterThan(4));
    });
    test('lets the name read on it in both themes', () {
      for (final n in names) {
        expect(_contrast(Colors.white, genreColor(n, Brightness.dark)), greaterThan(4.5), reason: '$n, dark');
        expect(_contrast(Colors.black, genreColor(n, Brightness.light)), greaterThan(4.5), reason: '$n, light');
      }
    });
  });

  testWidgets('Library › Artists: round pictures side by side, the heart on the ones you like', (t) async {
    final semantics = t.ensureSemantics();
    await _pump(
      t,
      const LibraryScreen(initialTab: 3),
      overrides: [
        artistsProvider.overrideWith((ref) async => [
              for (var i = 0; i < 8; i++) Artist(id: 'ar$i', name: 'Artist $i', albumCount: i + 1, starred: i == 2),
            ]),
      ],
    );
    expect(find.text('Followed artists'), findsOneWidget); // still on top
    expect(find.text('Artist 0'), findsOneWidget);
    expect(find.text('1 album'), findsOneWidget);
    expect(find.text('4 albums'), findsOneWidget);
    final first = t.getCenter(find.text('Artist 0')), second = t.getCenter(find.text('Artist 1'));
    if (isDesktop) {
      expect(second.dy, first.dy); // beside it, not under it
      expect(second.dx, greaterThan(first.dx + 100));
      expect(find.bySemanticsLabel(RegExp('Liked')), findsWidgets);
      final picture = find.ancestor(of: find.byType(Cover).first, matching: find.byType(AspectRatio)).first;
      expect(t.getSize(picture).width, t.getSize(picture).height);
      expect(t.getSize(picture).width, greaterThan(120)); // a picture, not a row's thumbnail
    } else {
      expect(second.dy, greaterThan(first.dy));
    }
    semantics.dispose();
  });

  testWidgets('Library › Genres: a coloured tile each, with what\'s in it', (t) async {
    await _pump(
      t,
      const LibraryScreen(initialTab: 6),
      overrides: [
        genresProvider.overrideWith((ref) async => const [Genre('Jazz', 66, 5), Genre('Soul', 105, 8), Genre('Demo', 1, 0)]),
      ],
    );
    expect(find.text('5 albums · 66 songs'), findsOneWidget);
    expect(find.text('1 song'), findsOneWidget); // no "0 albums"
    if (!isDesktop) return;
    final jazz = t.getCenter(find.text('Jazz')), soul = t.getCenter(find.text('Soul'));
    expect(soul.dy, jazz.dy);
    final tile = t.widget<Material>(find.ancestor(of: find.text('Jazz'), matching: find.byType(Material)).first);
    expect(tile.color, genreColor('Jazz', Brightness.light));
    expect(tile.color, isNot(genreColor('Soul', Brightness.light)));
  });

  testWidgets('Library › Podcasts: covers in a grid, new episodes counted on the cover', (t) async {
    final semantics = t.ensureSemantics();
    await _pump(
      t,
      const Scaffold(body: PodcastsTab()),
      overrides: [
        podcastsProvider.overrideWith((ref) async => const [
              PodcastChannel(id: 'p1', title: 'The Listening Room', author: 'Northbound Static', unplayed: 3),
              PodcastChannel(id: 'p2', title: 'Liner Notes', unplayed: 120),
              PodcastChannel(id: 'p3', title: 'Quiet one'),
            ]),
      ],
    );
    expect(find.text('The Listening Room'), findsOneWidget);
    expect(find.text('Northbound Static'), findsOneWidget);
    expect(find.text('3'), findsOneWidget);
    expect(find.text('99+'), findsOneWidget);
    if (!isDesktop) return semantics.dispose();
    final a = t.getCenter(find.text('The Listening Room')), b = t.getCenter(find.text('Liner Notes'));
    expect(b.dy, a.dy);
    expect(find.byType(ListTile), findsNothing);
    // the count sits on its show's cover
    final cover = t.getRect(find.byType(Cover).first);
    expect(cover.contains(t.getCenter(find.text('3'))), isTrue);
    expect(find.bySemanticsLabel(RegExp('3 new episodes')), findsWidgets);
    semantics.dispose();
  });

  testWidgets('Liked songs: a playlist\'s header (its heart, its name, how much is in it) on the desktop', (t) async {
    await _pump(
      t,
      const LikedSongsScreen(),
      overrides: [
        starredProvider.overrideWith((ref) async => const SearchResult(
              songs: [
                Song(id: 's-1', title: 'First', duration: 100),
                Song(id: 's-2', title: 'Second', duration: 85),
              ],
            )),
      ],
    );
    expect(find.text('First'), findsOneWidget);
    if (!isDesktop) {
      expect(find.byType(CollectionHeader), findsNothing);
      return;
    }
    final header = find.byType(CollectionHeader);
    expect(header, findsOneWidget);
    expect(find.descendant(of: header, matching: find.text('Liked songs')), findsOneWidget);
    expect(find.text('Playlist · 2 songs · 3:05'), findsOneWidget);
    // one heart in the header: on the picture, not a second giant one behind the title
    expect(find.descendant(of: header, matching: find.byIcon(Icons.favorite_rounded)), findsOneWidget);
    expect(find.descendant(of: header, matching: find.byType(LikedArt)), findsNWidgets(2)); // picture and colours behind
    expect(t.getTopLeft(find.text('First')).dy, greaterThan(t.getBottomLeft(header).dy));
  });

  testWidgets('a header with its own picture draws it in the cover\'s place', (t) async {
    await _pump(
      t,
      const Scaffold(
        body: CollectionHeader(cover: '', title: 'Mine', lines: [], art: ColoredBox(key: Key('art'), color: Colors.red)),
      ),
    );
    expect(t.getSize(find.byKey(const Key('art')).last), const Size(200, 200));
    expect(find.descendant(of: find.byType(CollectionHeader), matching: find.byType(Cover)), findsNothing);
  });
}
