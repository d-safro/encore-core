// Song radio as a page of the desktop window (/song-radio/<id>): the radio is started by what opens the page
// (openSongRadio), not by the page being shown, so coming back to the page through Back or Forward doesn't
// restart it over what plays by then. The phone's screen starts it by being shown, as before.
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:encore_core/core/platform.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/radio.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

Song _song(String id, String title) =>
    Song.fromJson({'id': id, 'title': title, 'artist': 'The Band', 'album': 'The Album', 'duration': 200});

/// A player that starts a radio without any sound: the song, then three like it (or none: [finds]).
class _Player extends EncoreAudioHandler {
  _Player(super.container);
  bool finds = true;
  final asked = <String>[];
  var _queue = const <Song>[];

  @override
  List<Song> get songs => _queue;

  @override
  Future<bool> songRadio(Song seed) async {
    asked.add(seed.id);
    if (!finds) return false;
    radioSeed = seed;
    said([seed, for (var i = 1; i <= 3; i++) _song('like$i', 'Like it $i')]);
    return true;
  }

  /// Something else is played: the radio is over.
  void playsAnAlbum() {
    radioSeed = null;
    said([for (var i = 1; i <= 3; i++) _song('album$i', 'Album song $i')]);
  }

  void said(List<Song> songs) {
    _queue = songs;
    MediaItem item(Song s) => MediaItem(id: s.id, title: s.title, artist: s.artist);
    queue.add([for (final s in songs) item(s)]);
    mediaItem.add(item(songs.first));
    playbackState.add(PlaybackState(processingState: AudioProcessingState.ready, queueIndex: 0));
  }
}

late _Player _player;

/// A window with a Home page (a button that opens [seed]'s radio) inside a router that has the radio's page.
Future<GoRouter> _pump(WidgetTester t, Song seed) async {
  t.view.physicalSize = const Size(1200, 900);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final container = ProviderContainer(
    overrides: [
      clientProvider.overrideWithValue(null),
      offlineProvider.overrideWithValue(false),
      downloadsProvider.overrideWith(_NoDownloads.new),
    ],
  );
  addTearDown(container.dispose);
  audioHandler = _player = _Player(container);
  final router = GoRouter(
    initialLocation: '/home',
    routes: [
      GoRoute(
        path: '/home',
        builder: (context, _) => Scaffold(
          body: Center(
            child: TextButton(onPressed: () => openSongRadio(context, seed), child: const Text('Open the radio')),
          ),
        ),
      ),
      GoRoute(path: '/song-radio/:id', builder: (_, s) => SongRadioPage(id: s.pathParameters['id']!)),
    ],
  );
  addTearDown(router.dispose);
  await t.pumpWidget(UncontrolledProviderScope(container: container, child: MaterialApp.router(routerConfig: router)));
  await t.pump();
  // let go of the page and the player's timers when the test ends
  addTearDown(() async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 5));
  });
  return router;
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 120));
  }
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath((await Directory.systemTemp.createTemp('song_radio_page')).path);
    libraryDb = await LibraryDb.open();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  test('the page\'s address carries the song\'s id, whatever is in it', () {
    expect(songRadioPath('s1'), '/song-radio/s1');
    expect(songRadioPath('dz-t-1/2 3'), '/song-radio/dz-t-1%2F2%203');
  });

  // (the rest is the desktop's way; on the phone the screen is pushed over the player and starts the radio itself)
  if (!isDesktop) return;

  testWidgets('opening a song\'s radio starts it and shows its page: the song, then what\'s next', (t) async {
    final seed = _song('s-open', 'Seed Song');
    final router = await _pump(t, seed);
    await t.tap(find.text('Open the radio'));
    await _settle(t);
    expect(_player.asked, ['s-open']);
    expect(router.state.uri.path, '/song-radio/s-open');
    expect(find.text('SONG RADIO'), findsOneWidget);
    expect(find.text('Seed Song'), findsWidgets);
    expect(find.text('Up next'), findsOneWidget);
    expect(find.byType(SongTile), findsNWidgets(3));
    expect(find.text('Like it 1'), findsOneWidget);
  });

  testWidgets('opening the radio that already plays only shows it', (t) async {
    final seed = _song('s-again', 'Seed Song');
    final router = await _pump(t, seed);
    await t.tap(find.text('Open the radio'));
    await _settle(t);
    router.pop();
    await _settle(t);
    await t.tap(find.text('Open the radio'));
    await _settle(t);
    expect(_player.asked, ['s-again']);
    expect(find.text('Up next'), findsOneWidget);
  });

  testWidgets('coming back to the page later doesn\'t restart the radio over what plays now', (t) async {
    final seed = _song('s-back', 'Seed Song');
    final router = await _pump(t, seed);
    await t.tap(find.text('Open the radio'));
    await _settle(t);
    router.pop();
    await _settle(t);
    _player.playsAnAlbum();
    // the window's Forward: the page by its address
    router.push(songRadioPath('s-back'));
    await _settle(t);
    expect(_player.asked, ['s-back']);
    expect(_player.radioSeed, isNull);
    expect(find.text('Seed Song'), findsWidgets);
    expect(find.text('Up next'), findsNothing);
    // it starts again when asked: the button in the list, or the round one
    await t.tap(find.text('Start this radio'));
    await _settle(t);
    expect(_player.asked, ['s-back', 's-back']);
    expect(find.text('Up next'), findsOneWidget);
    _player.playsAnAlbum();
    await _settle(t);
    await t.tap(find.byTooltip('Start this radio'));
    await _settle(t);
    expect(_player.asked, ['s-back', 's-back', 's-back']);
  });

  testWidgets('no songs like it: the page says so, and nothing else was changed', (t) async {
    final seed = _song('s-none', 'Seed Song');
    await _pump(t, seed);
    _player.finds = false;
    await t.tap(find.text('Open the radio'));
    await _settle(t);
    expect(_player.asked, ['s-none']);
    expect(find.textContaining('No sound-alikes for this song yet'), findsOneWidget);
    expect(find.text('Up next'), findsNothing);
  });
}
