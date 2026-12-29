// The server is there but can't do it, or a proxy in front of it says it isn't there: what the app makes of it.
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/saved_lyrics.dart';
import 'package:encore_core/data/song_lyrics.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/ui/state.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Db implements LibraryDb {
  @override
  Future<List<Artist>> artists() async => [Artist.fromJson({'id': 'a', 'name': 'On the device'})];
  @override
  dynamic noSuchMethod(Invocation i) => throw UnimplementedError('$i');
}

const _creds = Credentials('https://music.test', 'me', 'pw');
SubsonicClient _client(Future<http.Response> Function(http.Request) answer) =>
    SubsonicClient(_creds, httpClient: MockClient(answer));

http.Response _failed(int status, String message, {int code = 0}) => http.Response(
  jsonEncode({'subsonic-response': {'status': 'failed', 'error': {'code': code, 'message': message}}}),
  status,
);

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  test('the server stopped behind a proxy (502): the copy on the device at once, and the app knows it is away', () {
    fakeAsync((t) {
      var up = true;
      final c = ProviderContainer(overrides: [
        clientProvider.overrideWithValue(_client((req) async {
          if (!up) return http.Response('', 502);
          return http.Response(
            jsonEncode({'subsonic-response': {'status': 'ok', 'artists': {'index': [{'artist': [{'id': 'b', 'name': 'From the server'}]}]}}}),
            200,
          );
        })),
        dbProvider.overrideWithValue(_Db()),
        connectivityProvider.overrideWith((ref) => Stream.value([ConnectivityResult.wifi])),
      ]);
      c.listen(offlineProvider, (_, _) {});
      t.elapse(const Duration(seconds: 10));
      up = false;
      c.listen(artistsProvider, (_, _) {});
      t.elapse(const Duration(seconds: 1));
      expect(c.read(artistsProvider).value?.first.name, 'On the device');
      t.elapse(const Duration(seconds: 5));
      expect(c.read(offlineProvider), isTrue, reason: 'looked at now, not at the next ping');
      up = true;
      t.elapse(const Duration(seconds: 21));
      expect(c.read(artistsProvider).value?.first.name, 'From the server');
      c.dispose();
    });
  });

  test("the server's own reason comes through, whatever the HTTP status", () async {
    final off = _client((_) async => _failed(503, "The music drive isn't connected right now"));
    final sent = throwsA(isA<SubsonicException>()
        .having((e) => e.message, 'message', contains('music drive'))
        .having((e) => e is ServerAway, 'away', isFalse));
    await expectLater(off.call('getLyricsBySongId'), sent);
    await expectLater(off.callUpload('setAvatar', const {}, [1]), sent);
    // what tells "this server doesn't have that call" stays as it was
    final old = _client((req) async => req.url.path.endsWith('text') ? http.Response('nope', 404) : _failed(404, 'Unknown method: x'));
    for (final m in ['x', 'text']) {
      await expectLater(old.call(m), throwsA(predicate((e) => '$e' == 'Server answered 404')));
    }
    await expectLater(_client((_) async => _failed(403, 'no', code: 40)).call('x'), throwsA(isNot(isA<LoginRefused>())));
  });

  group('lyrics of a downloaded song', () {
    const song = Song(id: 's1', title: 'Lola', artist: 'The Kinks');
    late Directory tmp;
    late SavedLyrics store;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('trouble');
      store = await SavedLyrics.open(Directory('${tmp.path}/lyrics'));
    });
    tearDown(() => tmp.delete(recursive: true));
    Future<bool?> keep(SubsonicClient c) =>
        keepLyrics(song, LyricsAsk(server: _creds.base, client: c, online: true, keep: true, store: store));

    test('the music drive is off: not kept as "none"', () async {
      final off = _client((_) async => _failed(503, "The music drive isn't connected right now"));
      expect(await keep(off), isNull);
      expect(await store.read(_creds.base, song.id), isNull);
    });

    test("a server without the newer call: its older one's answer counts", () async {
      http.Response ok(Map b) => http.Response(jsonEncode({'subsonic-response': {'status': 'ok', ...b}}), 200);
      var text = '';
      final old = _client((req) async => req.url.path.endsWith('getLyricsBySongId')
          ? _failed(404, 'Unknown method')
          : ok({'lyrics': {'value': text}}));
      text = 'I met her in a club';
      expect((await old.lyrics(song, strict: true)).isEmpty, isFalse);
      text = '';
      expect(await keep(old), isTrue);
      expect((await store.read(_creds.base, song.id))!.none, isTrue);
    });
  });
}
