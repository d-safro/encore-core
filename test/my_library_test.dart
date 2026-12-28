// A library for each account (Conductor's encore.library): what isn't in your library comes marked and can be
// added; what is can be taken out (it stays on the server); an account chooses its own library or the shared one;
// an admin adds people, each with their own library unless they say otherwise. With a server that has one library
// for everyone, none of this is shown.
import 'dart:convert';
import 'dart:io';

import 'package:encore_core/core/appearance.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/events.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/my_library.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/actions.dart';
import 'package:encore_core/ui/screens/people.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A Conductor with accounts: Ann's library is her own (it has `tr-1`); the admin shares the server's.
class FakeConductor {
  FakeConductor({this.own = true, this.admin = false, this.offered = true});
  bool own;
  final bool admin, offered;
  final mine = <String>{'tr-1'};
  final people = <Map<String, dynamic>>[
    {'username': 'me', 'adminRole': true, 'ownLibrary': false},
    {'username': 'ann', 'adminRole': false, 'ownLibrary': true},
  ];
  final asked = <Uri>[];

  List<Uri> calls(String method) => asked.where((u) => u.path.endsWith('/$method')).toList();

  http.Response _ok(Map<String, dynamic> body) =>
      http.Response(jsonEncode({'subsonic-response': {'status': 'ok', 'version': '1.16.1', ...body}}), 200);
  http.Response _failed(int code, String message) => http.Response(
    jsonEncode({'subsonic-response': {'status': 'failed', 'error': {'code': code, 'message': message}}}),
    200,
  );

  Map<String, dynamic> get _library => {
    'own': own,
    'songCount': own ? mine.length : 3,
    'albumCount': 1,
    'artistCount': 1,
    'serverSongCount': 3,
  };

  http.Client get client => MockClient((req) async {
    final u = req.method == 'POST' ? req.url.replace(query: req.body) : req.url;
    asked.add(u);
    final ids = u.queryParametersAll['id'] ?? const <String>[];
    switch (u.pathSegments.last) {
      case 'getOpenSubsonicExtensions':
        return _ok({
          'openSubsonicExtensions': [
            if (offered) {'name': 'encore.library', 'versions': [1]},
          ],
        });
      case 'getLibrary':
        return _ok({'library': _library});
      case 'addToLibrary':
        final before = mine.length;
        mine.addAll(ids);
        return _ok({'library': {..._library, 'added': mine.length - before}});
      case 'removeFromLibrary':
        if (!own) return _ok({'library': {..._library, 'removed': 0, 'shared': ids.length}});
        final before = mine.length;
        mine.removeAll(ids);
        return _ok({'library': {..._library, 'removed': before - mine.length, 'shared': 0}});
      case 'setLibrary':
        final who = u.queryParameters['username'];
        if (who == null) {
          own = u.queryParameters['own'] == 'true';
        } else {
          people.firstWhere((p) => p['username'] == who)['ownLibrary'] = u.queryParameters['own'] == 'true';
        }
        return _ok({'library': _library});
      case 'getUser':
        return _ok({'user': {'username': u.queryParameters['username'], 'adminRole': admin, 'ownLibrary': own}});
      case 'getUsers':
        return admin ? _ok({'users': {'user': people}}) : _failed(50, 'Only admins can list users');
      case 'createUser':
        if (people.any((p) => p['username'] == u.queryParameters['username'])) return _failed(0, 'That name is taken');
        people.add({
          'username': u.queryParameters['username'],
          'adminRole': u.queryParameters['adminRole'] == 'true',
          'ownLibrary': u.queryParameters['ownLibrary'] == 'true',
        });
        return _ok({});
      case 'deleteUser':
        people.removeWhere((p) => p['username'] == u.queryParameters['username']);
        return _ok({});
      case 'getAlbum':
        final whole = u.queryParameters['library'] == 'server';
        return _ok({
          'album': {
            'id': 'al-1',
            'name': 'First',
            'artist': 'Alpha',
            'song': [
              {'id': 'tr-1', 'title': 'One', 'albumId': 'al-1'},
              if (whole) {'id': 'tr-2', 'title': 'Two', 'albumId': 'al-1', 'inLibrary': false},
            ],
          },
        });
    }
    return _ok({});
  });
}

SubsonicClient _client(FakeConductor s) =>
    SubsonicClient(const Credentials('http://conductor.test', 'me', 'pw'), httpClient: s.client);

class NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

const _mine = Song(id: 'tr-1', title: 'One', artist: 'Alpha');
const _theirs = Song(id: 'tr-2', title: 'Two', artist: 'Alpha', inLibrary: false);

/// A player with [_mine], liked, in its queue.
class _Queue extends EncoreAudioHandler {
  _Queue(super.container);
  final updated = <String>[];
  @override
  List<Song> get songs => [_mine.copyWith(starred: true), _theirs];
  @override
  void updateSong(Song s) => updated.add(s.id);
}

/// Syncs counted, not made (there's no server to copy).
class CountedSync extends SyncNotifier {
  static int made = 0;
  @override
  Future<void> sync() async => made++;
}

/// The page [body], signed in to [s].
Future<void> _pump(WidgetTester t, FakeConductor s, Widget Function(BuildContext, WidgetRef) body) async {
  final container = ProviderContainer(
    overrides: [
      clientProvider.overrideWithValue(_client(s)),
      liveEventsProvider.overrideWithValue(null),
      offlineProvider.overrideWithValue(false),
      downloadsProvider.overrideWith(NoDownloads.new),
      syncProvider.overrideWith(CountedSync.new),
    ],
  );
  addTearDown(container.dispose);
  audioHandler = EncoreAudioHandler(container); // a player with nothing in it (song rows ask what's playing)
  await t.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: ThemeData(extensions: [AppLook.from(const Settings())]),
        home: Scaffold(body: Consumer(builder: (context, ref, _) => body(context, ref))),
      ),
    ),
  );
  await t.pumpAndSettle();
  // let go of the page and the player's timers when the test ends
  addTearDown(() async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 5));
  });
}

void main() {
  late Directory tmp;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = await Directory.systemTemp.createTemp('my_library_test');
    await databaseFactory.setDatabasesPath(tmp.path);
    libraryDb = await LibraryDb.open();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    CountedSync.made = 0;
  });

  test('a song, album or artist says when it isn\'t in your library; one that is says nothing', () {
    final theirs = Song.fromJson({'id': 'tr-2', 'title': 'Two', 'inLibrary': false});
    expect(theirs.inLibrary, isFalse);
    expect(Song.fromJson(theirs.toJson()).inLibrary, isFalse, reason: 'kept with a saved song');
    expect(theirs.copyWith(starred: true).inLibrary, isFalse);
    expect(theirs.copyWith(inLibrary: true).inLibrary, isTrue);
    final mine = Song.fromJson({'id': 'tr-1', 'title': 'One'});
    expect(mine.inLibrary, isTrue, reason: 'any other server: everything is yours');
    expect(mine.toJson().containsKey('inLibrary'), isFalse);
    expect(Album.fromJson({'id': 'al-1', 'name': 'First', 'inLibrary': false}).inLibrary, isFalse);
    expect(Album.fromJson({'id': 'al-1', 'name': 'First'}).inLibrary, isTrue);
    expect(Artist.fromJson({'id': 'ar-1', 'name': 'Alpha', 'inLibrary': false}).inLibrary, isFalse);
    expect(songSemanticsLabel(theirs, mine: false), contains('not in your library'));
    expect(songSemanticsLabel(mine), isNot(contains('library')));
  });

  test('the calls: your library, adding, taking out, the whole album, changing its kind', () async {
    final s = FakeConductor();
    final c = _client(s);
    final lib = await c.myLibrary();
    expect((lib.own, lib.songs, lib.serverSongs), (true, 1, 3));
    expect(await c.addToLibrary(['tr-2', 'tr-3']), 2);
    expect(s.calls('addToLibrary').single.queryParametersAll['id'], ['tr-2', 'tr-3']);
    expect(await c.removeFromLibrary(['tr-3']), (1, 0));
    final whole = await c.wholeAlbum('al-1');
    expect([for (final x in whole.songs) (x.title, x.inLibrary)], [('One', true), ('Two', false)]);
    expect(s.calls('getAlbum').single.queryParameters['library'], 'server');
    // going to the shared library and back, starting with only what's yours
    expect((await c.setLibrary(own: false)).own, isFalse);
    expect(s.calls('setLibrary').last.queryParameters.containsKey('start'), isFalse);
    expect((await c.setLibrary(own: true, start: LibraryStart.mine)).own, isTrue);
    expect(s.calls('setLibrary').last.queryParameters['start'], 'mine');
    // someone sharing the library can't take a song of it out
    expect(await c.removeFromLibrary(['tr-1']), (1, 0));
    s.own = false;
    expect(await c.removeFromLibrary(['tr-2']), (0, 1));
  });

  test('offered only by a server with encore.library; your library is unknown otherwise', () async {
    for (final offered in [true, false]) {
      final s = FakeConductor(offered: offered);
      final ref = ProviderContainer(overrides: [clientProvider.overrideWithValue(_client(s))]);
      addTearDown(ref.dispose);
      expect(await ref.read(libraryOfferedProvider.future), offered);
      expect((await ref.read(myLibraryProvider.future))?.own, offered ? true : null);
      if (!offered) expect(s.calls('getLibrary'), isEmpty);
    }
  });

  testWidgets('a song that isn\'t yours is marked and has a button that adds it', (tester) async {
    final s = FakeConductor();
    await _pump(tester, s, (_, _) => ListView(children: const [SongTile(_mine), SongTile(_theirs)]));
    expect(find.byType(NotMineBadge), findsOneWidget);
    expect(find.byTooltip('Add to my library'), findsOneWidget);
    await tester.tap(find.byTooltip('Add to my library'));
    await tester.pumpAndSettle();
    expect(s.calls('addToLibrary').single.queryParametersAll['id'], ['tr-2']);
    expect(find.text('Added "Two" to your library'), findsOneWidget);
    // it's yours now: no mark, no button
    expect(find.byType(NotMineBadge), findsNothing);
    expect(find.byTooltip('Add to my library'), findsNothing);
  });

  testWidgets('taking a song out says it stays on the server, and can be undone', (tester) async {
    final s = FakeConductor();
    await _pump(
      tester,
      s,
      (context, ref) => ListView(
        children: [
          const SongTile(_mine),
          TextButton(
            onPressed: () => removeFromMyLibrary(context, ref, [_mine.id], '"One"'),
            child: const Text('take out'),
          ),
        ],
      ),
    );
    await tester.tap(find.text('take out'));
    await tester.pumpAndSettle();
    expect(s.mine, isEmpty);
    expect(find.text('Took "One" out of your library'), findsOneWidget);
    expect(find.byType(NotMineBadge), findsOneWidget, reason: 'still on the server: shown as not yours');
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(s.mine, {'tr-1'});
    expect(find.byType(NotMineBadge), findsNothing);
  });

  testWidgets('taking out a liked song that\'s in the queue: its heart goes there too', (tester) async {
    late WidgetRef page;
    await _pump(tester, FakeConductor(), (context, ref) {
      page = ref;
      return TextButton(
        onPressed: () => removeFromMyLibrary(context, ref, [_mine.id], '"One"'),
        child: const Text('take out'),
      );
    });
    final queue = audioHandler = _Queue(ProviderScope.containerOf(tester.element(find.text('take out'))));
    page.read(heartsProvider.notifier).set(_mine.id, true);
    await tester.tap(find.text('take out'));
    await tester.pumpAndSettle();
    expect(page.read(heartsProvider)[_mine.id], isFalse);
    expect(queue.updated, [_mine.id], reason: 'the player puts the heart known now on it (hearts_in_player_test)');
  });

  testWidgets('someone sharing the library is told a shared song stays', (tester) async {
    final s = FakeConductor(own: false);
    await _pump(
      tester,
      s,
      (context, ref) => TextButton(
        onPressed: () => removeFromMyLibrary(context, ref, ['tr-1'], '"One"'),
        child: const Text('take out'),
      ),
    );
    await tester.tap(find.text('take out'));
    await tester.pumpAndSettle();
    expect(find.textContaining('the library everyone shares'), findsOneWidget);
  });

  testWidgets('Settings: My library says which kind it is; People only for an admin', (tester) async {
    final s = FakeConductor();
    await _pump(tester, s, (_, _) => const LibraryTiles());
    expect(find.text('My library'), findsOneWidget);
    expect(find.text('Your own: 1 song of the 3 on the server'), findsOneWidget);
    expect(find.text('People'), findsNothing);
    // going back to the shared library
    await tester.tap(find.text('My library'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Share the server\'s library'));
    await tester.pumpAndSettle();
    expect(s.calls('setLibrary').single.queryParameters['own'], 'false');
    expect(find.text('The shared library: everything on the server (3 songs)'), findsOneWidget);
    // and to a library of your own with only your hearts and playlists
    await tester.tap(find.text('My library'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('A library of my own, with only my hearts and playlists'));
    await tester.pumpAndSettle();
    expect(s.calls('setLibrary').last.queryParameters, containsPair('start', 'mine'));

    expect(CountedSync.made, 2, reason: 'this device\'s copy is made again each time');
  });

  testWidgets('Settings: an admin also gets People', (tester) async {
    await _pump(tester, FakeConductor(own: false, admin: true), (_, _) => const LibraryTiles());
    expect(find.text('The shared library: everything on the server (3 songs)'), findsOneWidget);
    expect(find.text('People'), findsOneWidget);
  });

  testWidgets('a server with one library for everyone shows none of it', (tester) async {
    final s = FakeConductor(offered: false);
    await _pump(tester, s, (_, _) => ListView(children: const [LibraryTiles(), SongTile(_mine)]));
    expect(find.text('My library'), findsNothing);
    expect(find.byType(NotMineBadge), findsNothing);
  });

  testWidgets('People: someone new gets their own library unless you say otherwise', (tester) async {
    final s = FakeConductor(own: false, admin: true);
    await _pump(tester, s, (_, _) => const PeopleScreen());
    expect(find.text('me (you)'), findsOneWidget);
    expect(find.text('Admin · The shared library'), findsOneWidget);
    expect(find.text('Their own library'), findsOneWidget, reason: 'Ann');
    await tester.tap(find.text('Add someone'));
    await tester.pumpAndSettle();
    // a short password is refused here, before anything is sent
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'ben');
    await tester.enterText(find.widgetWithText(TextField, 'Password'), 'abc');
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();
    expect(find.text('A password needs at least 6 characters'), findsOneWidget);
    expect(s.calls('createUser'), isEmpty);
    await tester.enterText(find.widgetWithText(TextField, 'Password'), 'ben pass 1');
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();
    final made = s.calls('createUser').single.queryParameters;
    expect((made['username'], made['ownLibrary'], made['adminRole']), ('ben', 'true', 'false'));
    expect(s.asked.where((u) => u.path.endsWith('/createUser') && u.toString().contains('ben')), isNotEmpty);
    expect(find.text('ben'), findsOneWidget);

    // Ann is given the shared library; Ben is removed (after asking)
    await tester.tap(find.text('ann'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Library'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Share the server\'s library'));
    await tester.pumpAndSettle();
    final set = s.calls('setLibrary').single.queryParameters;
    expect((set['username'], set['own']), ('ann', 'false'));
    await tester.tap(find.text('ben'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove ben'));
    await tester.pumpAndSettle();
    expect(s.calls('deleteUser'), isEmpty, reason: 'asked first');
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await tester.pumpAndSettle();
    expect(s.calls('deleteUser').single.queryParameters['username'], 'ben');
    expect(find.text('ben'), findsNothing);
    // you can't remove yourself
    await tester.tap(find.text('me (you)'));
    await tester.pumpAndSettle();
    expect(find.text('Remove me'), findsNothing);
  });

  group('the copy of the library on this device', () {
    late LibraryDb db;

    setUpAll(() async => db = await LibraryDb.open(file: 'mine.db'));
    tearDownAll(() => db.close());

    test('a playlist keeps a song that isn\'t in your library; the library doesn\'t list it', () async {
      await db.replaceLibrary(
        artists: const [],
        albums: const [],
        songs: const [_mine],
        playlists: const [Playlist(id: 'pl-1', name: 'Mixed')],
        playlistSongs: const {
          'pl-1': ['tr-2', 'tr-1', 'tr-gone'],
        },
        extraSongs: const [_theirs, _mine],
      );
      final list = await db.playlistSongs('pl-1');
      expect([for (final x in list) (x.title, x.inLibrary)], [('Two', false), ('One', true)]);
      expect([for (final x in await db.allSongs()) x.id], ['tr-1'], reason: 'only what\'s yours');
      expect(await db.songCount(), 1);
      // the next sync without it: gone from the playlist's copy too
      await db.replaceLibrary(
        artists: const [],
        albums: const [],
        songs: const [_mine],
        playlists: const [Playlist(id: 'pl-1', name: 'Mixed')],
        playlistSongs: const {
          'pl-1': ['tr-2', 'tr-1'],
        },
      );
      expect([for (final x in await db.playlistSongs('pl-1')) x.title], ['One']);
    });

    test('a copy made before this (version 1) gains the new table when opened', () async {
      final path = '${tmp.path}/old.db';
      final old = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (d, _) async {
            await d.execute(
              'CREATE TABLE songs(id TEXT PRIMARY KEY, json TEXT, album_id TEXT, artist_id TEXT, title_lc TEXT, '
              'artist_lc TEXT, album_lc TEXT, genre TEXT, starred INTEGER, year INTEGER, track INTEGER, disc INTEGER)',
            );
            await d.execute('CREATE TABLE playlists(id TEXT PRIMARY KEY, json TEXT)');
            await d.execute('CREATE TABLE playlist_songs(playlist_id TEXT, pos INTEGER, song_id TEXT)');
            await d.insert('songs', {'id': 'tr-1', 'json': jsonEncode(_mine.toJson()), 'title_lc': 'one'});
            await d.insert('playlists', {'id': 'pl-1', 'json': jsonEncode(const Playlist(id: 'pl-1', name: 'Old').toJson())});
            await d.insert('playlist_songs', {'playlist_id': 'pl-1', 'pos': 0, 'song_id': 'tr-1'});
          },
        ),
      );
      await old.close();
      final now = await LibraryDb.open(file: 'old.db');
      expect([for (final x in await now.playlistSongs('pl-1')) x.title], ['One'], reason: 'what was saved is still there');
      await now.close();
    });
  });
}
