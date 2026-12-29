import 'dart:convert';

import 'package:encore_core/core/appearance.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/audiobooks.dart';
import 'package:encore_core/data/models.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _a = AbsAccount('https://abs.example', 'tok', user: 'me');
const _id = 'li_8f2c-4a1b-9e77';

final _item = {
  'id': _id,
  'media': {
    'duration': 7200.0,
    'metadata': {'title': 'Dune', 'authorName': 'Frank Herbert', 'narratorName': 'Scott Brick'},
    'chapters': [
      {'start': 0, 'end': 1800, 'title': 'Book One'},
      {'start': 1800, 'end': 7200, 'title': 'Book Two'},
    ],
  },
};

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  test('a book with its chapters and your place', () {
    final b = Book.fromItem(_item, _a, progress: {'currentTime': 2000, 'progress': 0.28, 'isFinished': false});
    expect(b.title, 'Dune');
    expect(b.narrator, 'Scott Brick');
    expect(b.chapters.map((c) => c.title), ['Book One', 'Book Two']);
    expect(b.started, isTrue);
    expect(b.cover, 'https://abs.example/api/items/$_id/cover?token=tok');
    expect(bookLength(3900), '1 h 05 min');
    expect(bookLength(720), '12 min');
  });

  test('places in the book and in its files', () {
    const tracks = [BookTrack(0, 3600, 'u0', ''), BookTrack(3600, 3600, 'u1', '')];
    expect(trackAt(tracks, 4000), (1, 400.0));
    expect(trackAt(tracks, 10), (0, 10.0));
    expect(bookTime(tracks, 1, 400), 4000);
    final songs = bookSongs(Book.fromItem(_item, _a), tracks);
    expect(songs.map((s) => s.id), ['ab-$_id-0', 'ab-$_id-1']);
    expect(songs.every((s) => isPodcastId(s.id) && isAudiobookId(s.id)), isTrue); // spoken word: no scrobbles
    expect(isAudiobookId('pe-1'), isFalse);
  });

  test('a file\'s book, even when book ids have dashes', () {
    expect(bookIdOf('ab-$_id-3'), _id);
    expect(bookIdOf('pe-1'), isNull);
    expect(bookIdOf('ab-x'), isNull);
  });

  test('nothing to reopen when signed out', () async {
    await reopenBooks(['ab-$_id-0']); // no account kept: returns quietly
  });

  test('signs in, lists books, plays from where you were and keeps the place', () async {
    final sent = <String, Object?>{};
    final mock = MockClient((req) async {
      final p = req.url.path;
      if (req.method == 'POST') sent[p] = req.body.isEmpty ? null : jsonDecode(req.body);
      expect(p == '/login' || req.headers['Authorization'] == 'Bearer tok', isTrue);
      final body = switch (p) {
        '/login' => {'user': {'token': 'tok'}},
        '/api/me' => {'mediaProgress': [{'libraryItemId': _id, 'currentTime': 4000, 'progress': 0.55}]},
        '/api/libraries' => {'libraries': [{'id': 'lib1', 'mediaType': 'book'}, {'id': 'pods', 'mediaType': 'podcast'}]},
        '/api/libraries/lib1/items' => {'results': [_item]},
        '/api/items/$_id/play' => {
            'id': 'sess1',
            'currentTime': 4000,
            'audioTracks': [
              {'startOffset': 3600, 'duration': 3600, 'contentUrl': '/api/items/$_id/file/2'},
              {'startOffset': 0, 'duration': 3600, 'contentUrl': '/api/items/$_id/file/1'},
            ],
          },
        _ => <String, Object>{},
      };
      return http.Response(jsonEncode(body), 200);
    });
    final a = await absSignIn('abs.example/', 'me', 'pw', client: mock);
    expect(a.base, 'https://abs.example');
    final c = AbsClient(_a, client: mock);
    final books = await c.books();
    expect(books.single.position, 4000);
    final (session, tracks, at) = await c.play(_id);
    expect(session, 'sess1');
    expect(tracks.first.url, 'https://abs.example/api/items/$_id/file/1?token=tok'); // in order
    expect(at, 4000);
    await c.sync('sess1', 4100, 15, 7200);
    expect(sent['/api/session/sess1/sync'], {'currentTime': 4100, 'timeListened': 15, 'duration': 7200});
  });

  test('signing in and out leaves the bottom tabs alone: audiobooks have no tab', () async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final tabs = c.read(settingsProvider).navTabs;
    await c.read(absAccountProvider.notifier).signIn(_a);
    expect(c.read(absAccountProvider), isNotNull);
    expect(c.read(settingsProvider).navTabs, tabs);
    await c.read(absAccountProvider.notifier).signOut();
    expect(c.read(settingsProvider).navTabs, tabs);
    expect(c.read(absAccountProvider), isNull);
  });

  test('an Audiobooks tab saved by an older version is dropped', () {
    final old = Settings.fromJson({
      ...const Settings().toJson(),
      'navTabs': ['home', 'discover', 'library', 'audiobooks', 'search'],
    });
    expect(old.navTabs, ['home', 'discover', 'library', 'search']);
    expect(navDestinations.keys, isNot(contains('audiobooks')));
    expect(navDestinations.keys, unorderedEquals(Settings.defaultNavTabs));
  });

  test("after a restart, opening the book again doesn't send your place back to the start", () async {
    final closed = <Object?>[];
    final mock = MockClient((req) async {
      final p = req.url.path;
      if (p.endsWith('/close')) closed.add((jsonDecode(req.body) as Map)['currentTime']);
      final body = switch (p) {
        '/api/items/$_id/play' => {
            'id': 'sess1',
            'currentTime': 4000,
            'audioTracks': [{'startOffset': 0, 'duration': 7200, 'contentUrl': '/api/items/$_id/file/1'}],
          },
        '/api/items/$_id' => _item,
        _ => <String, Object>{},
      };
      return http.Response(jsonEncode(body), 200);
    });
    final was = absClientFor;
    absClientFor = (a) => AbsClient(a, client: mock);
    addTearDown(() => absClientFor = was);
    addTearDown(stopListening);
    FlutterSecureStorage.setMockInitialValues({'absServer': _a.base, 'absToken': _a.token});
    await reopenBooks(['ab-$_id-0']); // the queue the app came back with
    final b = Book.fromItem(_item, _a);
    await listen(_a, b, play: (songs, i, pos) async {}); // tapped on its page before playing the queue
    expect(closed, [null]); // nothing was played in the reopened session: closed without a place, yours stays
  });

  test('after a restart, a downloaded book in the queue plays from its files (no server needed)', () async {
    FlutterSecureStorage.setMockInitialValues({}); // signed out, or Audiobookshelf can't be reached
    await reopenBooks(['ab-kept-0', 'ab-kept-1'], local: {
      'kept': const [BookTrack(0, 600, '/books/kept/000.mp3', 'audio/mpeg'), BookTrack(600, 900, '/books/kept/001.mp3', 'audio/mpeg')],
    });
    expect(audiobookUrl('ab-kept-1'), Uri.file('/books/kept/001.mp3').toString());
    expect(audiobookMime('ab-kept-1'), 'audio/mpeg'); // what a speaker is told it gets, when casting
  });

  group('Audiobookshelf whose tokens end', () {
    test('signing in keeps the token that ends and the one that renews it; an older server has one for good', () async {
      Future<AbsAccount> signIn(Map user) => absSignIn('abs.example', 'me', 'pw', client: MockClient((req) async {
        expect(req.headers['x-return-tokens'], 'true'); // else the renewing one comes only as a cookie
        return http.Response(jsonEncode({'user': user}), 200);
      }));
      final three = await signIn({'username': 'me', 'accessToken': 'jwt', 'refreshToken': 'r'});
      expect((three.token, three.refresh), ('jwt', 'r'));
      final two = await signIn({'token': 'old', 'accessToken': 'jwt', 'refreshToken': 'r'}); // 2.26 to 2.x
      expect((two.token, two.refresh), ('jwt', 'r'));
      final before = await signIn({'token': 'old'});
      expect((before.token, before.refresh), ('old', ''));
      expect(signIn({'username': 'me'}), throwsA("That doesn't look like Audiobookshelf"));
    });

    test('kept over a restart, and gone after signing out', () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      await c.read(absAccountProvider.notifier).signIn(const AbsAccount('https://three.example', 'jwt', user: 'me', refresh: 'r'));
      final again = ProviderContainer();
      addTearDown(again.dispose);
      again.read(absAccountProvider);
      await pumpEventQueue();
      expect(again.read(absAccountProvider)?.refresh, 'r');
      await again.read(absAccountProvider.notifier).signOut();
      expect(await const FlutterSecureStorage().readAll(), isEmpty);
      // back to an older server: nothing of the newer one stays
      await c.read(absAccountProvider.notifier).signIn(const AbsAccount('https://three.example', 'jwt', user: 'me', refresh: 'r'));
      await c.read(absAccountProvider.notifier).signIn(_a);
      expect(await const FlutterSecureStorage().read(key: 'absRefresh'), isNull);
    });

    test('an hour later everything goes on: one new token for all requests, kept for the next start', () async {
      final abs = _Abs3();
      FlutterSecureStorage.setMockInitialValues({'absServer': abs.base, 'absToken': 'jwt1', 'absUser': 'hour', 'absRefresh': 'r1'});
      final c = AbsClient(abs.account('hour'), client: abs.client);
      expect(await c.books(), hasLength(1));
      abs.end();
      final other = AbsClient(abs.account('hour'), client: abs.client); // (made with the first token)
      await Future.wait([c.books(), c.book(_id), other.books(), other.progress()]);
      expect(abs.renewals, ['r1']);
      expect(await const FlutterSecureStorage().read(key: 'absToken'), 'jwt2');
      expect(await const FlutterSecureStorage().read(key: 'absRefresh'), 'r2');
      abs.end();
      await other.books();
      expect(abs.renewals, ['r1', 'r2']);
    });

    test('a token no longer renewed, or one from before version 3: says to sign in again', () async {
      final abs = _Abs3()..renews = false..end();
      await expectLater(AbsClient(abs.account('ended'), client: abs.client).books(), throwsA(isA<AbsSignedOut>()));
      final old = AbsClient(AbsAccount(abs.base, 'from-2.x', user: 'before'), client: abs.client);
      await expectLater(old.books(), throwsA(isA<AbsSignedOut>()));
      expect('${const AbsSignedOut()}', 'Audiobookshelf ended your sign-in: sign in again');
      // away for a moment is not signed out
      abs.down = true;
      await expectLater(AbsClient(abs.account('away'), client: abs.client).books(), throwsA(isA<AbsError>()));
    });

    test('signed out while a new token is on its way: it is not kept', () async {
      final abs = _Abs3();
      final box = ProviderContainer();
      addTearDown(box.dispose);
      await box.read(absAccountProvider.notifier).signIn(abs.account('leaving'));
      abs.end();
      abs.onRenew = () => box.read(absAccountProvider.notifier).signOut();
      await expectLater(AbsClient(abs.account('leaving'), client: abs.client).books(), throwsA(isA<AbsSignedOut>()));
      expect(await const FlutterSecureStorage().readAll(), isEmpty);
    });

    test('a book plays on for longer than a token lasts, and its cover stays the same picture', () async {
      final abs = _Abs3();
      final c = AbsClient(abs.account('long'), client: abs.client);
      final (session, tracks, _) = await c.play(_id);
      expect(tracks.map((t) => t.url), ['${abs.base}/public/session/$session/track/1', '${abs.base}/public/session/$session/track/2']);
      expect((await c.book(_id)).cover, '${abs.base}/api/items/$_id/cover');
      // each device has a session of its own, and so has a download (which gets the files with the token)
      final (_, files, _) = await c.play(_id, download: true);
      expect(files.first.url, '${abs.base}/api/items/$_id/file/1?token=jwt1');
      expect(abs.devices.toSet(), hasLength(2));
      expect(abs.devices.first, isNot('encore-phone'));
    });

    test('Audiobookshelf started again while a book plays: a new session keeps your place and has its files', () async {
      final abs = _Abs3();
      final was = absClientFor;
      absClientFor = (a) => AbsClient(a, client: abs.client);
      var told = 0;
      onBookAddresses = () async => told++;
      addTearDown(() {
        absClientFor = was;
        onBookAddresses = null;
      });
      addTearDown(stopListening);
      await listen(abs.account('restart'), Book.fromItem(_item, _a), play: (songs, i, pos) async {});
      expect(audiobookUrl('ab-$_id-1'), endsWith('/session/s1/track/2'));
      await saveBookPlace('ab-$_id-1', const Duration(seconds: 100));
      expect(abs.places, {'s1': 3700});
      expect(told, 0);

      abs.sessions.clear();
      await saveBookPlace('ab-$_id-1', const Duration(seconds: 115));
      expect(audiobookUrl('ab-$_id-1'), endsWith('/session/s2/track/2'));
      expect(abs.places['s2'], 3715);
      expect(told, 1);
      expect(await bookMoved('ab-$_id-1'), isFalse); // the session is there: a file that won't play is the file's doing

      abs.sessions.clear(); // paused for days, then its next file doesn't play
      expect(await bookMoved('ab-$_id-1'), isTrue);
      expect(audiobookUrl('ab-$_id-1'), endsWith('/session/s3/track/2'));
      expect(abs.places['s3'], 3715);
    });
  });
}

/// Audiobookshelf 3: tokens that end ([end]) and are renewed, and sessions with their files' addresses.
class _Abs3 {
  final base = 'https://three.example';
  int _n = 1;
  bool _ended = false, renews = true, down = false;
  Future<void> Function()? onRenew;
  final renewals = <String?>[], devices = <String>[], sessions = <String>{};
  final places = <String, double>{};
  int _sessions = 0;

  AbsAccount account(String user) => AbsAccount(base, 'jwt1', user: user, refresh: 'r1');
  void end() => _ended = true;

  late final client = MockClient((req) async {
    await Future<void>.delayed(const Duration(milliseconds: 1));
    if (down) return http.Response('', 502);
    http.Response ok(Object? j) => http.Response(jsonEncode(j), 200);
    final p = req.url.path;
    if (p == '/auth/refresh') {
      final r = req.headers['x-refresh-token'];
      renewals.add(r);
      await onRenew?.call();
      if (!renews || r != 'r$_n') return http.Response(jsonEncode({'error': 'Invalid refresh token'}), 401);
      _n++;
      _ended = false;
      return ok({'user': {'username': 'me', 'accessToken': 'jwt$_n', 'refreshToken': 'r$_n'}});
    }
    if (_ended || req.headers['Authorization'] != 'Bearer jwt$_n') return http.Response('Unauthorized', 401);
    if (p == '/api/items/$_id/play') {
      devices.add('${((jsonDecode(req.body) as Map)['deviceInfo'] as Map)['deviceId']}');
      final s = 's${++_sessions}';
      sessions.add(s);
      return ok({
        'id': s,
        'currentTime': 0,
        'audioTracks': [
          for (final i in [1, 2]) {'index': i, 'startOffset': (i - 1) * 3600, 'duration': 3600, 'contentUrl': '/api/items/$_id/file/$i'},
        ],
      });
    }
    if (p.startsWith('/api/session/')) {
      final s = p.split('/')[3];
      if (!sessions.contains(s)) return http.Response('Not Found', 404);
      places[s] = ((jsonDecode(req.body) as Map)['currentTime'] as num).toDouble();
      return http.Response('OK', 200); // (words, not JSON)
    }
    return ok(switch (p) {
      '/api/me' => {'mediaProgress': []},
      '/api/libraries' => {'libraries': [{'id': 'lib1', 'mediaType': 'book'}]},
      '/api/libraries/lib1/items' => {'results': [_item]},
      '/api/items/$_id' => _item,
      _ => <String, Object>{},
    });
  });
}
