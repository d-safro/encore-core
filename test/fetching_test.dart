import 'dart:math';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/autoplay.dart';
import 'package:encore_core/playback/fetching.dart';
import 'package:flutter_test/flutter_test.dart';

/// A pretend music-lookup: answers with whatever [status] says for each song, and remembers what it was asked.
class FakeServer {
  final Map<String, (String, String?)> status = {};
  final List<List<String>> asked = [];
  Object? fail;

  /// It plays songs you don't have at once while it downloads them, and how that's going for each song.
  bool instant = false;
  final Map<String, String> playing = {};

  Future<LookupReport> call(List<String> ids) async {
    asked.add(ids);
    if (fail != null) throw fail!;
    return LookupReport.fromJson({
      'song': [
        for (final id in ids)
          {
            'id': id,
            'status': status[id]?.$1 ?? 'searching',
            'songId': status[id]?.$2,
            'temporary': true,
            if (playing[id] != null) 'instant': playing[id],
          },
      ],
      'trialHours': 12,
      'perDay': 20,
      'instant': instant,
    });
  }
}

void main() {
  group('songs you don\'t have, got automatically', () {
    late FakeServer server;
    late SongFetcher f;
    late DateTime now;
    final changes = <FetchInfo>[];
    var unreachable = 0;

    setUp(() {
      server = FakeServer();
      now = DateTime(2026, 11, 21, 12);
      changes.clear();
      unreachable = 0;
      f = SongFetcher(ask: server.call, clock: () => now)
        ..onChange = changes.add
        ..onUnreachable = () => unreachable++;
    });
    tearDown(() => f.reset());

    test('each song is asked for once; other ids are left alone', () async {
      await f.want(['dz-t-1', 'dz-t-1', 'song-9', 'dz-a-2']);
      await f.want(['dz-t-1']);
      expect(server.asked, [
        ['dz-t-1'],
      ]);
      expect(f['dz-t-1']?.status, FetchStatus.searching);
      expect(f.rules?.trialHours, 12);
    });

    test('tells each change once, and stops checking a song once it is there', () async {
      await f.want(['dz-t-1', 'dz-t-2']);
      server.status['dz-t-1'] = ('downloading', null);
      await f.check();
      server.status['dz-t-1'] = ('ready', 'nd-1');
      server.status['dz-t-2'] = ('notfound', null);
      await f.check();
      await f.check(); // nothing changed, nothing left to check
      expect(
        [for (final c in changes) '${c.id} ${c.status.name}'],
        ['dz-t-1 searching', 'dz-t-2 searching', 'dz-t-1 downloading', 'dz-t-1 ready', 'dz-t-2 notFound'],
      );
      expect(f['dz-t-1']?.songId, 'nd-1');
      expect(f['dz-t-1']?.temporary, isTrue);
      expect(f.watching, isEmpty);
      expect(server.asked.length, 3);
    });

    test('a song that takes too long is no longer checked (the server carries on)', () async {
      await f.want(['dz-t-1']);
      now = now.add(const Duration(minutes: 11));
      expect(f.watching, isEmpty);
    });

    test('asked again only when what is known of it is old', () async {
      server.status['dz-t-2'] = ('limit', null);
      await f.want(['dz-t-1', 'dz-t-2']);
      await f.again(['dz-t-1', 'dz-t-2']); // one is still being got, the other was just refused
      expect(server.asked.length, 1);
      now = now.add(const Duration(minutes: 11));
      changes.clear();
      await f.again(['dz-t-1', 'dz-t-2']);
      expect(server.asked.last, ['dz-t-1', 'dz-t-2']);
      expect([for (final c in changes) '${c.id} ${c.status.name}'], ['dz-t-1 searching', 'dz-t-2 limit'],
          reason: 'said, though the answer is the same');
    });

    test('more than 100 songs are asked about in groups (servers answer for the first 100)', () async {
      final many = [for (var i = 0; i < 230; i++) 'dz-t-$i'];
      await f.want(many);
      expect([for (final a in server.asked) a.length], [100, 100, 30]);
      expect(changes.length, 230);
    });

    test('the server extra missing says so once', () async {
      server.fail = SubsonicException(0, 'Server answered 404');
      await f.want(['dz-t-1']);
      await f.check();
      expect(unreachable, 1);
      expect(f.unreachable, isTrue);
      server.fail = null;
      await f.check();
      expect(f.unreachable, isFalse);
    });

    test('a server that keeps not answering counts as unreachable after three tries', () async {
      server.fail = Exception('timeout');
      await f.want(['dz-t-1']);
      await f.check();
      expect(unreachable, 0);
      await f.check();
      expect(unreachable, 1);
    });

    test('statuses from the server', () {
      final r = LookupReport.fromJson({
        'song': [
          {'id': 'dz-t-1', 'status': 'limit'},
          {'id': 'dz-t-2', 'status': 'ready', 'songId': 'x', 'temporary': true},
          {'id': 'dz-t-3', 'status': 'none'},
        ],
      });
      expect(r.songs.map((s) => s.status), [FetchStatus.limit, FetchStatus.ready, FetchStatus.none]);
      expect(r.songs[0].failed, isTrue);
      expect(r.songs[2].pending, isTrue);
      expect(r.trialHours, 24);
      expect(r.perDay, 40);
    });

    test('a server that plays songs at once: nothing is waited for, unless it says it couldn\'t', () async {
      final cant = <String>[];
      f.onCantPlayAtOnce = cant.add;
      expect(f.playsAtOnce('dz-t-1'), isFalse, reason: 'the server hasn\'t said yet');
      server.instant = true;
      await f.want(['dz-t-1', 'dz-t-2']);
      expect(f.playsAtOnce('dz-t-1'), isTrue);
      expect(f.playsAtOnce('dz-t-3'), isTrue, reason: 'a song it wasn\'t asked about yet plays at once too');
      // how it's going is a change like any other
      server.playing['dz-t-1'] = 'finding';
      await f.check();
      server.playing['dz-t-1'] = 'playing';
      server.playing['dz-t-2'] = 'failed';
      await f.check();
      await f.check();
      expect(
        [for (final c in changes) '${c.id} ${c.instant.name}'],
        ['dz-t-1 none', 'dz-t-2 none', 'dz-t-1 finding', 'dz-t-1 playing', 'dz-t-2 failed'],
      );
      expect(cant, ['dz-t-2'], reason: 'said once');
      expect(f.playsAtOnce('dz-t-1'), isTrue);
      expect(f.playsAtOnce('dz-t-2'), isFalse);
      // it stays waited for (what was loaded for it is the silence) while the server says nothing else about it
      final now = <String>[];
      f.onPlaysNow = now.add;
      server.playing.remove('dz-t-2');
      await f.check();
      expect(f.playsAtOnce('dz-t-2'), isFalse);
      expect(cant, ['dz-t-2']);
      // its download began, and the server plays it as it arrives: said once, and it isn't waited for any more
      server.playing['dz-t-2'] = 'playing';
      await f.check();
      await f.check();
      expect(now, ['dz-t-2']);
      expect(f.playsAtOnce('dz-t-2'), isTrue);
      // a server that stops playing at once (its VPN went down): songs are waited for again
      server.instant = false;
      await f.check();
      expect(f.playsAtOnce('dz-t-1'), isFalse);
      f.reset();
      expect(f.playsAtOnce('dz-t-2'), isFalse, reason: 'another server: nothing is known');
    });

    test('the next song is got ready ahead, once, where the server plays songs at once', () async {
      final readied = <String>[];
      final g = SongFetcher(ask: server.call, getReady: (id) async => readied.add(id), clock: () => now);
      addTearDown(g.reset);
      server.instant = true;
      await g.loadRules();
      g.ahead('dz-t-1');
      g.ahead('dz-t-1');
      g.ahead('42'); // one of your own songs: nothing to get ready
      expect(readied, ['dz-t-1']);
      // one the server said it can't play at once, or that's here already: not asked
      server.playing['dz-t-2'] = 'failed';
      server.status['dz-t-3'] = ('ready', 's3');
      await g.want(['dz-t-2', 'dz-t-3']);
      g.ahead('dz-t-2');
      g.ahead('dz-t-3');
      expect(readied, ['dz-t-1']);
      // a server that doesn't play songs at once: nothing is got ready
      final h = SongFetcher(ask: server.call, getReady: (id) async => readied.add(id), clock: () => now);
      addTearDown(h.reset);
      server.instant = false;
      await h.loadRules();
      h.ahead('dz-t-4');
      expect(readied, ['dz-t-1']);
      // forgotten with the server: asked again
      g.reset();
      server.instant = true;
      await g.loadRules();
      g.ahead('dz-t-1');
      expect(readied, ['dz-t-1', 'dz-t-1']);
    });

    test('a server that doesn\'t say (music-lookup, an older Conductor) plays nothing at once', () {
      final r = LookupReport.fromJson({
        'song': [
          {'id': 'dz-t-1', 'status': 'searching'},
          {'id': 'dz-t-2', 'status': 'searching', 'instant': 'something new'},
        ],
      });
      expect(r.instant, isFalse);
      expect(r.songs.map((s) => s.instant), [InstantState.none, InstantState.none]);
    });

    test('the stream of a song you don\'t have asks for it at once, else for silence', () {
      final c = SubsonicClient(const Credentials('https://music.test', 'me', 'pw'));
      final q = c.streamUrl('dz-t-1', hold: true, instant: true).queryParametersAll;
      expect(q['id'], ['dz-t-1']);
      expect(q['hold'], ['true']);
      expect(q['instant'], ['true']);
      expect(c.streamUrl('s1').queryParameters.containsKey('instant'), isFalse);
    });

    test('the rules in plain words', () {
      expect(trialRules(null), contains('deleted a day after they arrive'));
      expect(trialRules(null), contains('Up to 40 new songs a day'));
      expect(trialRules(const LookupReport(trialHours: 48, perDay: 10)), contains('deleted 48 hours after'));
      expect(trialRules(const LookupReport(trialHours: 1.5)), contains('1.5 hours'));
    });

    test('the setting is on unless switched off', () {
      expect(const Settings().autoGetSongs, isTrue);
      expect(Settings.fromJson({'autoGetSongs': false}).autoGetSongs, isFalse);
      expect(Settings.fromJson(const Settings().copyWith({'autoGetSongs': false}).toJson()).autoGetSongs, isFalse);
    });

    test('a song you don\'t have can show it\'s on its way', () {
      const s = Song(id: 'dz-t-1', title: 'X', lookup: LookupState.available);
      expect(s.copyWith(lookup: LookupState.downloading).lookup, LookupState.downloading);
      expect(s.copyWith(starred: true).lookup, LookupState.available);
    });

    test('autoplay may pick songs you don\'t have only when they\'re got automatically', () {
      final cands = [
        AutoCandidate(
          const Song(id: 'dz-t-1', title: 'New', artist: 'A', lookup: LookupState.available),
          AutoSource.soundAlike,
          0,
        ),
        AutoCandidate(const Song(id: 'b', title: 'Mine', artist: 'B'), AutoSource.soundAlike, 1),
      ];
      final off = pickAutoplay(candidates: cands, n: 5, rng: Random(1)).map((c) => c.song.id);
      final on = pickAutoplay(candidates: cands, n: 5, rng: Random(1), allowLookup: true).map((c) => c.song.id);
      expect(off, ['b']);
      expect(on.toSet(), {'dz-t-1', 'b'});
    });
  });
}
