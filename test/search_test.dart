// Search forgives: a misspelt word, a missing accent, names written together or apart, a word too many. It
// narrows down with artist: album: title: genre: year:, and finds a song by a line of its lyrics. The same on
// Conductor (its own search), on any other server and offline (the copy of the library on this device).
import 'dart:convert';
import 'dart:io';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/local_files.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/saved_lyrics.dart';
import 'package:encore_core/data/search_text.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/ui/screens/search.dart';
import 'package:encore_core/ui/state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _songs = [
  Song(id: 's1', title: 'Yesterday', artist: 'The Beatles', album: 'Help!', genre: 'Rock', year: 1965),
  Song(id: 's2', title: 'Help!', artist: 'The Beatles', album: 'Help!', genre: 'Rock', year: 1965),
  Song(id: 's3', title: 'Halo', artist: 'Beyoncé', album: 'I Am… Sasha Fierce', genre: 'Pop', year: 2008),
  Song(id: 's4', title: 'Back in Black', artist: 'AC/DC', album: 'Back in Black', genre: 'Hard Rock', year: 1980),
  Song(id: 's5', title: "Don't Stop Me Now", artist: 'Queen', album: 'Jazz', genre: 'Rock', year: 1978),
  Song(id: 's6', title: 'So What', artist: 'P!nk', album: 'Funhouse', genre: 'Pop', year: 2008),
  Song(id: 's7', title: 'So What', artist: 'Miles Davis', album: 'Kind of Blue', genre: 'Jazz', year: 1959),
  Song(id: 's8', title: 'Yesterday Once More', artist: 'Carpenters', album: 'Now & Then', genre: 'Pop', year: 1973),
  Song(id: 's9', title: 'Bohemian Rhapsody', artist: 'Queen', album: 'A Night at the Opera', genre: 'Rock', year: 1975),
  Song(
    id: 's10',
    title: 'Stairway to Heaven',
    artist: 'Led Zeppelin',
    album: 'Led Zeppelin IV',
    genre: 'Rock',
    year: 1971,
  ),
];

const _albums = [
  Album(id: 'al1', name: 'Help!', artist: 'The Beatles', genre: 'Rock', year: 1965),
  Album(id: 'al2', name: 'Back in Black', artist: 'AC/DC', genre: 'Hard Rock', year: 1980),
  Album(id: 'al3', name: 'Kind of Blue', artist: 'Miles Davis', genre: 'Jazz', year: 1959),
  Album(id: 'al4', name: 'A Night at the Opera', artist: 'Queen', genre: 'Rock', year: 1975),
];

const _artists = [
  Artist(id: 'ar1', name: 'The Beatles'),
  Artist(id: 'ar2', name: 'Beyoncé'),
  Artist(id: 'ar3', name: 'AC/DC'),
  Artist(id: 'ar4', name: 'Queen'),
  Artist(id: 'ar5', name: 'Led Zeppelin'),
];

SearchIndex _index() => SearchIndex(
  songs: [
    for (final s in _songs)
      SearchEntry(
        s.id,
        fold(s.title),
        artist: fold(s.artist),
        album: fold(s.album),
        genre: fold(s.genre),
        year: s.year ?? 0,
      ),
  ],
  albums: [
    for (final a in _albums)
      SearchEntry(a.id, fold(a.name), artist: fold(a.artist), genre: fold(a.genre), year: a.year ?? 0),
  ],
  artists: [for (final a in _artists) SearchEntry(a.id, fold(a.name))],
);

Future<SearchFound> _find(String q) => _index().find(SearchQuery.parse(q));

http.Response _ok(Map<String, dynamic> body) => http.Response.bytes(
  utf8.encode(
    jsonEncode({
      'subsonic-response': {'status': 'ok', ...body},
    }),
  ),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

/// A server. [smart]: it has Conductor's search (encore.search). What it's asked is noted in [asked].
SubsonicClient _server({
  required bool smart,
  required List<Uri> asked,
  SearchResult found = const SearchResult(),
  List<(Song, String)> lyrics = const [],
}) => SubsonicClient(
  const Credentials('https://music.test', 'me', 'pw'),
  httpClient: MockClient((req) async {
    asked.add(req.url);
    final call = req.url.pathSegments.last.replaceAll('.view', '');
    switch (call) {
      case 'getOpenSubsonicExtensions':
        return _ok({
          'openSubsonicExtensions': [
            {
              'name': 'formPost',
              'versions': [1],
            },
            if (smart)
              {
                'name': 'encore.search',
                'versions': [1],
              },
          ],
        });
      case 'search3':
        return _ok({
          'searchResult3': {
            'song': [for (final s in found.songs) s.toJson()],
            'album': [for (final a in found.albums) a.toJson()],
            'artist': [for (final a in found.artists) a.toJson()],
          },
        });
      case 'searchLyrics':
        return _ok({
          'lyricsSearch': {
            'match': [
              for (final (s, line) in lyrics) {'line': line, 'song': s.toJson()},
            ],
          },
        });
    }
    return _ok({});
  }),
);

void main() {
  group('the words as search compares them', () {
    test('case, accents, apostrophes and signs don\'t count', () {
      expect(fold('Beyoncé'), 'beyonce');
      expect(fold('AC/DC'), 'ac dc');
      expect(fold("Don't Stop"), 'dont stop');
      expect(fold('Don’t  Stop!'), 'dont stop');
      expect(fold('P!nk'), 'pink');
      expect(fold('Ke\$ha'), 'kesha');
      expect(fold('\$uicideboy\$'), 'suicideboys');
      expect(fold('Wham!'), 'wham');
      expect(fold('\$100 Bill'), '100 bill');
      expect(fold('Simon & Garfunkel'), 'simon and garfunkel');
      expect(fold('Motörhead'), 'motorhead');
      expect(fold('Sigur Rós'), 'sigur ros');
      expect(fold('Mötley Crüe'), 'motley crue');
      expect(fold('Straße'), 'strasse');
      expect(fold('Björk'), 'bjork');
      expect(fold('Кино — Группа крови'), 'кино группа крови');
      expect(fold('Ёлка'), 'елка');
      expect(fold('  ...  '), '');
      // an accent written as a mark of its own (as some tags have it)
      expect(fold('Beyoncé'), 'beyonce');
    });

    test('how many slips apart two words are', () {
      expect(slips('beatles', 'beatles', 2), 0);
      expect(slips('beatls', 'beatles', 2), 1);
      expect(slips('baetles', 'beatles', 2), 1); // two letters swapped: one slip
      expect(slips('beetlez', 'beatles', 2), 2);
      expect(slips('queen', 'green', 1), isNull);
      expect(slips('abc', 'abcdef', 2), isNull);
    });

    test('what was typed, taken apart', () {
      final q = SearchQuery.parse('artist:"The Beatles" help year:60s genre:rock');
      expect(q.terms, ['help']);
      expect(q.artist, ['the beatles']);
      expect(q.genre, ['rock']);
      expect(q.years, (1960, 1969));
      expect(q.lyrics, isNull);
      expect(SearchQuery.parse('year:1975').years, (1975, 1975));
      expect(SearchQuery.parse('year:1990-1985').years, (1985, 1990));
      expect(SearchQuery.parse('year:1970..1979').years, (1970, 1979));
      expect(SearchQuery.parse('year:00s').years, (2000, 2009));
      expect(SearchQuery.parse('year:soon').years, isNull);
      final l = SearchQuery.parse('lyrics: is this the real life');
      expect(l.lyrics, 'is this the real life');
      expect(l.hasNames, isFalse);
      final both = SearchQuery.parse('lyrics:"real life" artist:queen');
      expect(both.lyrics, 'real life');
      expect(both.artist, ['queen']);
      // a phrase stays together; a word with a colon that's no filter is just a word
      expect(SearchQuery.parse('"so what" re:stacks').terms, ['so what', 're stacks']);
      expect(SearchQuery.parse('   ').hasNames, isFalse);
    });
  });

  group('the names on this device', () {
    test('a misspelt word finds the nearest word there is', () async {
      expect((await _find('beatls yestrday')).songs, ['s1']);
      expect((await _find('bohemian rapsody')).songs, ['s9']);
      expect((await _find('stairway to heavan')).songs, ['s10']);
      final f = await _find('beyonse');
      expect(f.artists, ['ar2']);
      expect(f.songs, ['s3']);
      expect(f.loose, isTrue);
      expect((await _find('beatles')).loose, isFalse);
    });

    test('accents, apostrophes and signs don\'t have to be typed', () async {
      expect((await _find('beyonce halo')).songs, ['s3']);
      expect((await _find('dont stop me now')).songs, ['s5']);
      expect((await _find('pink so what')).songs, ['s6']);
      expect((await _find('now and then')).songs, ['s8']);
    });

    test('names written together or apart', () async {
      expect((await _find('acdc')).artists, ['ar3']);
      expect((await _find('acdc')).songs, ['s4']);
      expect((await _find('ledzeppelin')).artists, ['ar5']);
      expect((await _find('ac dc back')).songs, ['s4']);
    });

    test('the best match first', () async {
      // the song called just that, before the one that starts with it
      expect((await _find('yesterday')).songs, ['s1', 's8']);
      // the title, before the album and the artist's other songs
      expect((await _find('help')).songs.first, 's2');
      expect((await _find('help')).albums, ['al1']);
      // still typing: the start of a word is enough
      expect((await _find('yest')).songs, ['s1', 's8']);
      expect((await _find('quee')).artists, ['ar4']);
    });

    test('a word too many still finds the rest', () async {
      expect((await _find('queen bohemian rhapsody remastered')).songs, ['s9']);
      // (not for a short query: both words have to be there)
      expect((await _find('queen yesterday')).isEmpty, isTrue);
    });

    test('filters narrow it down', () async {
      expect((await _find('so what artist:miles')).songs, ['s7']);
      expect((await _find('artist:queen year:1975')).songs, ['s9']);
      expect((await _find('genre:jazz')).songs, ['s7']);
      expect((await _find('genre:jazz')).albums, ['al3']);
      expect((await _find('year:60s')).songs.toSet(), {'s1', 's2'});
      expect((await _find('year:1978-1980')).songs.toSet(), {'s4', 's5'});
      expect((await _find('album:"kind of blue"')).songs, ['s7']);
      expect((await _find('title:halo')).songs, ['s3']);
      // a filter asks for songs or albums: no artist is listed for a year
      expect((await _find('year:1975')).artists, isEmpty);
      // a misspelt filter is forgiven too
      expect((await _find('artist:beatels yesterday')).songs, ['s1']);
    });

    test('nothing typed, or only signs: nothing', () async {
      expect((await _find('')).isEmpty, isTrue);
      expect((await _find('!!!')).isEmpty, isTrue);
      expect((await _find('zzzzqqq')).isEmpty, isTrue);
    });

    test('short lists by name: playlists and genres', () {
      const names = ['Road Trip', 'Sunday Morning', 'Hard Rock', 'Rock', 'Café del Mar'];
      expect(matchNames('rock', names), [3, 2]); // the one called just that first
      expect(matchNames('raod trip', names), [0]);
      expect(matchNames('cafe', names), [4]);
      expect(matchNames('sunday night', names), isEmpty);
      expect(matchNames('artist:queen', names), isEmpty);
    });

    test('the line of a song that has the words', () {
      const lines = ['Is this the real life?', 'Is this just fantasy?', '', 'Caught in a landslide'];
      expect(bestLyricLine(['just', 'fantasy'], lines), (2, 'Is this just fantasy?'));
      expect(bestLyricLine(['caught', 'land'], lines), (2, 'Caught in a landslide')); // still typing the last word
      expect(bestLyricLine(['nowhere'], lines).$1, 0);
      expect(hasWords(fold(lines.join(' ')), ['real', 'fantasy']), isTrue);
      expect(hasWords(fold(lines.join(' ')), ['fant', 'real']), isFalse); // only the last word may be unfinished
    });

    test('the files on this device are searched the same way', () {
      const lib = LocalLibrary(
        tracks: [
          LocalTrack(uri: '/m/a.mp3', title: 'Für Elise', artist: 'Beethoven', album: 'Piano'),
          LocalTrack(uri: '/m/b.mp3', title: 'Moonlight Sonata', artist: 'Beethoven', album: 'Piano'),
          LocalTrack(uri: '/m/c.mp3', title: 'Elise', artist: 'The Cure', album: 'Wish'),
        ],
      );
      expect([for (final s in lib.search('fur elise')) s.title], ['Für Elise']);
      expect([for (final s in lib.search('bethoven moonligt')) s.title], ['Moonlight Sonata']);
      expect([for (final s in lib.search('elise')) s.title], ['Elise', 'Für Elise']);
      expect([for (final s in lib.search('artist:cure')) s.title], ['Elise']);
      expect(lib.search(''), isEmpty);
      expect(const LocalLibrary().search('elise'), isEmpty);
    });
  });

  group('the copy of the library', () {
    late LibraryDb db;
    late Directory tmp;

    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      tmp = await Directory.systemTemp.createTemp('search_test');
      await databaseFactory.setDatabasesPath(tmp.path);
      db = await LibraryDb.open(file: 'search.db');
      await db.replaceLibrary(
        artists: _artists,
        albums: _albums,
        songs: _songs,
        playlists: const [],
        playlistSongs: const {},
      );
    });

    tearDownAll(() async {
      await db.close();
      savedLyrics = null;
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('offline, a misspelt search still finds it, the best first', () async {
      final r = await db.search('beatls yestrday');
      expect([for (final s in r.songs) s.title], ['Yesterday']);
      final y = await db.search('yesterday');
      expect([for (final s in y.songs) s.title], ['Yesterday', 'Yesterday Once More']);
      final a = await db.search('acdc');
      expect([for (final x in a.artists) x.name], ['AC/DC']);
      expect([for (final x in a.albums) x.name], ['Back in Black']);
      expect((await db.search('artist:queen year:1975')).songs.single.title, 'Bohemian Rhapsody');
      expect((await db.search('')).isEmpty, isTrue);
    });

    test('what a sync brings is found at once, a renamed song by its new name', () async {
      expect((await db.search('wonderwall')).isEmpty, isTrue);
      const more = Song(id: 's11', title: 'Wonderwall', artist: 'Oasis', album: 'Morning Glory');
      await db.replaceLibrary(
        artists: _artists,
        albums: _albums,
        songs: [..._songs, more],
        playlists: const [],
        playlistSongs: const {},
      );
      expect((await db.search('wonderwal')).songs.single.id, 's11');
      await db.updateSong(more.copyWith(starred: true)); // a heart: the same names
      expect((await db.search('wonderwall')).songs.single.starred, isTrue);
      await db.updateSong(const Song(id: 's11', title: 'Champagne Supernova', artist: 'Oasis', album: 'Morning Glory'));
      expect((await db.search('wonderwall')).isEmpty, isTrue);
      expect((await db.search('champagne')).songs.single.id, 's11');
    });

    test(
      'Conductor searches itself: asked once, without the lyrics it adds when they\'re listed on their own',
      () async {
        final asked = <Uri>[];
        final c = _server(
          smart: true,
          asked: asked,
          found: const SearchResult(
            songs: [Song(id: 'x', title: 'From the server')],
          ),
        );
        final repo = Repo(c, db, false, const Settings());
        final r = await repo.search('beatls', lyrics: false);
        expect([for (final s in r.songs) s.title], ['From the server']);
        final search = asked.singleWhere((u) => u.path.contains('search3'));
        expect(search.queryParameters['query'], 'beatls');
        expect(search.queryParameters['lyrics'], 'false');
        asked.clear();
        await repo.search('beatls'); // (voice search, the song picker: with them)
        expect(asked.single.queryParameters.containsKey('lyrics'), isFalse, reason: 'the extensions are asked once');
      },
    );

    test('any other server: what the copy on this device finds is added', () async {
      final asked = <Uri>[];
      // the server knows no misspelling: it finds nothing for it
      final none = Repo(_server(smart: false, asked: asked), db, false, const Settings());
      expect([for (final s in (await none.search('beatls yestrday')).songs) s.title], ['Yesterday']);
      // what the server found comes first, and nothing is listed twice
      final some = Repo(
        _server(
          smart: false,
          asked: asked,
          found: SearchResult(
            songs: [
              _songs[7],
              const Song(id: 'new', title: 'Yesterday (new)'),
            ],
          ),
        ),
        db,
        false,
        const Settings(),
      );
      expect([for (final s in (await some.search('yesterday')).songs) s.id], ['s8', 'new', 's1']);
      // filters mean nothing to it: answered from the copy
      asked.clear();
      expect((await some.search('artist:queen year:1975')).songs.single.title, 'Bohemian Rhapsody');
      expect(asked.where((u) => u.path.contains('search3')), isEmpty);
    });

    test('by lyrics: Conductor is asked; elsewhere and offline, the lyrics kept with the downloads', () async {
      final asked = <Uri>[];
      final smart = Repo(
        _server(smart: true, asked: asked, lyrics: [(_songs[8], 'Is this the real life?')]),
        db,
        false,
        const Settings(),
      );
      final found = await smart.searchLyrics('real life', count: 12);
      expect(found.single.item.title, 'Bohemian Rhapsody');
      expect(found.single.line, 'Is this the real life?');
      final call = asked.singleWhere((u) => u.path.contains('searchLyrics'));
      expect(call.queryParameters['query'], 'real life');
      expect(call.queryParameters['count'], '12');

      // downloads with their lyrics kept
      final store = savedLyrics = await SavedLyrics.open(Directory('${tmp.path}/lyrics'));
      const server = 'https://music.test';
      await db.addDownload(_songs[8], '/d/s9.mp3', 1);
      await db.addDownload(_songs[0], '/d/s1.mp3', 1);
      await store.write(
        server,
        's9',
        SavedLyric(
          lyrics: Lyrics.plain('Is this the real life?\nIs this just fantasy?\nCaught in a landslide'),
          at: DateTime.now(),
        ),
      );
      await store.write(
        server,
        's1',
        SavedLyric(
          lyrics: Lyrics.plain('Yesterday\nAll my troubles seemed so far away\nIs this real, this life?'),
          at: DateTime.now(),
        ),
      );
      for (final repo in [
        Repo(_server(smart: false, asked: asked), db, false, const Settings()),
        Repo(_server(smart: true, asked: asked), db, true, const Settings()), // offline
      ]) {
        final r = await repo.searchLyrics('Real Life');
        // both have the words; the song with them on one line... both do: the newest download first
        expect({for (final f in r) f.item.id}, {'s9', 's1'});
        expect((await repo.searchLyrics('just fantasy')).single.line, 'Is this just fantasy?');
        expect((await repo.searchLyrics('troubles away')).single.item.id, 's1');
        expect(await repo.searchLyrics('nothing like this'), isEmpty);
      }
      // new lyrics for a song are searched at once
      await store.write(server, 's1', SavedLyric(lyrics: Lyrics.plain('Entirely other words'), at: DateTime.now()));
      final offline = Repo(_server(smart: true, asked: asked), db, true, const Settings());
      expect(await offline.searchLyrics('troubles away'), isEmpty);
      expect((await offline.searchLyrics('entirely other')).single.item.id, 's1');
    });
  });

  group('the search page', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
    });

    testWidgets('songs found by their lyrics are listed with the line', (t) async {
      final asked = <Uri>[];
      final c = _server(
        smart: true,
        asked: asked,
        found: SearchResult(songs: [_songs[0]]),
        lyrics: [(_songs[0], 'Yesterday, all my troubles'), (_songs[8], 'Is this the real life?')],
      );
      // The downloader listens for the network when it starts. A test has no plugin to answer, and that failure
      // arrives a moment later, in whatever test is running then: sometimes this one. So something answers.
      t.binding.defaultBinaryMessenger.setMockStreamHandler(
        const EventChannel('dev.fluttercommunity.plus/connectivity_status'),
        MockStreamHandler.inline(onListen: (_, _) {}),
      );
      await t.runAsync(() async {
        await t.pumpWidget(
          ProviderScope(
            overrides: [
              repoProvider.overrideWithValue(Repo(c, _NoDb(), false, const Settings())),
              offlineProvider.overrideWithValue(false),
              playlistsProvider.overrideWith(
                (ref) => Stream.value(const [
                  Playlist(id: 'pl1', name: 'Real Life Mix'),
                  Playlist(id: 'pl2', name: 'Other'),
                ]),
              ),
              genresProvider.overrideWith((ref) async => const [Genre('Rock', 3, 1)]),
              mediaItemProvider.overrideWith((ref) => Stream.value(null)),
            ],
            child: const MaterialApp(home: SearchScreen(initialQuery: 'real life')),
          ),
        );
        for (
          var i = 0;
          i < 20 && (find.text('In the lyrics').evaluate().isEmpty || find.text('Playlists').evaluate().isEmpty);
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await t.pump();
        }
      });
      expect(find.text('In the lyrics'), findsOneWidget);
      expect(find.byType(LyricFindTile), findsOneWidget, reason: 'the song listed for its name isn\'t listed again');
      expect(find.text('Bohemian Rhapsody'), findsOneWidget);
      expect(find.textContaining('Is this the real life?', findRichText: true), findsOneWidget);
      // playlists by name too
      expect(find.text('Playlists'), findsOneWidget);
      expect(find.text('Real Life Mix'), findsOneWidget);
      expect(find.text('Other'), findsNothing);
      expect(find.text('Genres'), findsNothing);
      // the names were asked for without the lyrics (they have their own list)
      expect(asked.singleWhere((u) => u.path.contains('search3')).queryParameters['lyrics'], 'false');

      // a name of one character is searched for too
      asked.clear();
      await t.runAsync(() async {
        await t.enterText(find.byType(TextField), '恋');
        for (var i = 0; i < 40 && asked.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await t.pump();
        }
      });
      expect(asked.where((u) => u.path.contains('search3')), isNotEmpty);
    });
  });
}

/// No copy of the library (the page doesn't need one online).
class _NoDb implements LibraryDb {
  @override
  Future<SearchResult> search(String q) async => const SearchResult();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
