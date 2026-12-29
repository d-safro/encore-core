// Lyrics from the internet: what counts as "none" when a source has trouble, and which song's words are taken.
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
http.Client _net({http.Response Function()? lrclib, List<Map> hits = const [], String lrc = '', String? ovh}) =>
    MockClient((r) async {
      if (r.url.host == 'lrclib.net') return lrclib?.call() ?? _js({'code': 404}, 404);
      if (r.url.path == '/api/search/get') return _js({'result': {'songs': hits}});
      if (r.url.path == '/api/song/lyric') return _js({'lrc': {'lyric': lrc}});
      return ovh == null ? _js({'error': 'No lyrics found'}, 404) : _js({'lyrics': ovh});
    });

Map _hit(String title, String artist, int seconds) =>
    {'id': 5, 'name': title, 'artists': [{'name': artist}], 'duration': seconds * 1000};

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

  group('NetEase', () {
    const s = Song(id: 'h', title: 'Home', artist: 'The Lantern Hours', duration: 200);
    Future<List<String>> found(Song s, Map hit, {String lrc = '[00:01.00]timed words', Map? lrclib}) async {
      final l = await http.runWithClient(
        () => onlineLyrics(s, defaultLyricsSources),
        () => _net(lrclib: () => _js(lrclib ?? {'plainLyrics': 'plain words'}), hits: [hit], lrc: lrc),
      );
      return [for (final x in l.lines) x.text];
    }

    test("another band's song isn't taken", () async {
      expect(await found(s, _hit('Home Is Far Away', 'The Other Lot', 206)), ['plain words']);
      expect(await found(s, _hit('Home Is Far Away', 'The Lantern Hours', 206)), ['plain words']);
      expect(await found(s, _hit('Home', 'The Other Lot', 206)), ['plain words']);
      expect(await found(s, _hit('Home', 'The Lantern Hours', 230)), ['plain words']);
    });

    test('the same song under another edition or spelling of the name is', () async {
      for (final (title, artist, hit) in [
        ('Home', 'The Lantern Hours', _hit('Home', 'Lantern Hours', 206)),
        ('Home - Remastered 2011', 'The Lantern Hours', _hit('Home (Live)', 'The Lantern Hours', 200)),
        ('Home', 'The Lantern Hours', _hit('Home - Live at Night', 'The Lantern Hours', 200)),
        ('Home', 'The Lantern Hours', _hit('Home Remastered 2011', 'The Lantern Hours', 200)),
        ('Home', 'The Lantern Hours feat. Someone', _hit('Home', 'Someone, The Lantern Hours', 200)),
        ('晴天', 'Jay Chou', _hit('晴天', '周杰伦 (Jay Chou)', 200)),
        ('晴天', '周杰伦', _hit('晴天', '周杰伦 Jay Chou', 200)),
        ('Live', 'The Lantern Hours', _hit('Live', 'The Lantern Hours', 200)),
      ]) {
        expect(await found(Song(id: 'h', title: title, artist: artist, duration: 200), hit), ['timed words'], reason: '$title / $hit');
      }
    });

    test("its line for a song without words isn't shown as lyrics", () async {
      const notice = '[00:00.000] 作曲 : Someone\n[00:01.000]纯音乐，请欣赏\n';
      expect(await found(s, _hit('Home', 'The Lantern Hours', 200), lrc: notice, lrclib: {}), isEmpty);
      // LRCLIB knows it's an instrumental: nobody else is believed
      expect(await found(s, _hit('Home', 'The Lantern Hours', 200), lrclib: {'instrumental': true}), isEmpty);
    });

    test('nor when an older Encore kept it', () async {
      final tmp = await Directory.systemTemp.createTemp('lyrics');
      addTearDown(() => tmp.delete(recursive: true));
      final store = await SavedLyrics.open(tmp);
      await store.write('http://server', 'h', SavedLyric(lyrics: parseLrc('[00:00.00]纯音乐，请欣赏'), at: DateTime.now()));
      final l = await songLyrics(s, LyricsAsk(server: 'http://server', keep: true, store: store));
      expect(l.isEmpty, isTrue);
    });
  });
}
