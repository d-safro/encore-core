// Lyrics from the internet: what counts as "none" when a source has trouble.
import 'dart:convert';
import 'dart:io';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/online_lyrics.dart';
import 'package:encore_core/data/saved_lyrics.dart';
import 'package:encore_core/data/song_lyrics.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _js(Object o, [int status = 200]) => http.Response.bytes(utf8.encode(jsonEncode(o)), status);

/// The internet's lyrics services. What isn't given has nothing.
http.Client _net({http.Response Function()? lrclib, String? ovh}) =>
    MockClient((r) async {
      if (r.url.host == 'lrclib.net') return lrclib?.call() ?? _js({'code': 404}, 404);
      if (r.url.path == '/api/search/get') return _js({'result': {}});
      return ovh == null ? _js({'error': 'No lyrics found'}, 404) : _js({'lyrics': ovh});
    });

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  group('a source that has trouble just now', () {
    const server = 'http://server';
    const s = Song(id: 'x1', title: 'Some Song', artist: 'Some Band', duration: 200);
    late Directory tmp;
    late LyricsAsk ask;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('lyrics');
      ask = LyricsAsk(
        server: server,
        client: SubsonicClient(
          const Credentials(server, 'me', 'pw'),
          httpClient: MockClient((_) async => _js({'subsonic-response': {'status': 'ok', 'lyricsList': {}, 'lyrics': {}}})),
        ),
        online: true,
        sources: defaultLyricsSources,
        keep: true,
        store: await SavedLyrics.open(tmp),
      );
    });
    tearDown(() => tmp.delete(recursive: true));
    http.Response there() => _js({'syncedLyrics': '[00:01.00]right words'});

    for (final (what, trouble) in <(String, http.Response Function())>[
      ('is overloaded', () => http.Response('busy', 503)),
      ('is asked too much', () => http.Response('busy', 429)),
      ("can't be reached", () => throw http.ClientException('refused')),
    ]) {
      for (final ovh in [null, 'plain words']) {
        test('LRCLIB $what: looked up again a day later (meanwhile ${ovh ?? 'none'})', () async {
          expect(await http.runWithClient(() => keepLyrics(s, ask), () => _net(lrclib: trouble, ovh: ovh)), isTrue);
          final saved = (await ask.store!.read(server, s.id))!;
          expect(saved.lyrics.lines.map((l) => l.text), [?ovh]);
          final now = DateTime.now();
          expect(saved.staleAt(now), isFalse); // not on every play
          expect(saved.staleAt(now.add(const Duration(hours: 25))), isTrue);
          await http.runWithClient(
            () => keepLyrics(s, ask, now: now.add(const Duration(hours: 25))),
            () => _net(lrclib: there, ovh: ovh),
          );
          expect((await ask.store!.read(server, s.id))!.lyrics.lines.map((l) => l.text), ['right words']);
        });
      }
    }

    test("one that's never there doesn't have every song looked up every day", () async {
      final now = DateTime.now().add(const Duration(hours: 25));
      await http.runWithClient(() async {
        await keepLyrics(s, ask);
        await keepLyrics(s, ask, now: now);
      }, () => _net(lrclib: () => http.Response('', 503)));
      expect((await ask.store!.read(server, s.id))!.staleAt(now.add(const Duration(days: 13))), isFalse);
    });

    test('timed lyrics found before are not replaced by untimed ones', () async {
      await http.runWithClient(() => keepLyrics(s, ask), () => _net(lrclib: there));
      await http.runWithClient(
        () => keepLyrics(s, ask, now: DateTime.now().add(const Duration(days: 61))),
        () => _net(lrclib: () => http.Response('', 503), ovh: 'plain words'),
      );
      expect((await ask.store!.read(server, s.id))!.lyrics.synced, isTrue);
    });
  });
}
