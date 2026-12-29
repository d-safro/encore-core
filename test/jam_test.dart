// An Ensemble whose friends listen on their own devices (data/jam.dart, data/server_clock.dart). The clock and
// the playhead are tried by themselves; then the real player (playback/handler.dart) runs on a pretend sound
// system (fake_audio.dart) in pretend time, with a pretend server that keeps what it was told, and the tests read
// what the friends' page would be sent: where the song is and when, at once after a pause or a seek.
import 'dart:convert';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/devices.dart' show deviceId;
import 'package:encore_core/data/events.dart';
import 'package:encore_core/data/jam.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/server_clock.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/jam.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_audio.dart';

Duration sec(num s) => Duration(milliseconds: (s * 1000).round());

class _NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

/// How far the pretend server's clock is from this computer's.
const _ahead = 7300;

int _serverNow() => DateTime.now().millisecondsSinceEpoch + _ahead;

/// A server with Ensembles: it keeps every call, answers with its own time, and says who is here.
class _Server {
  /// A server from before listening along: no `listen` in its answers, no jamTime.
  bool old = false;

  /// It doesn't answer (it's restarting).
  bool down = false;

  /// The Ensemble went on on another device: what this one says about it is refused.
  bool elsewhere = false;
  List<Map<String, dynamic>> people = [];
  int peopleRev = 0;

  /// The calls, in order: (name, what was sent).
  final calls = <(String, Map<String, String>)>[];

  /// Every queue sent (jamState's `state`), oldest first.
  List<Map<String, dynamic>> get states => [
    for (final (name, q) in calls)
      if (name == 'jamState') (jsonDecode(q['state']!) as Map).cast<String, dynamic>(),
  ];

  /// The playheads sent, oldest first.
  List<Map<String, dynamic>> get heads => [
    for (final s in states)
      if (s['play'] is Map) (s['play'] as Map).cast<String, dynamic>(),
  ];

  Iterable<Map<String, String>> asked(String name) => calls.where((c) => c.$1 == name).map((c) => c.$2);

  http.Response _ok(Map<String, dynamic> jam) =>
      http.Response(jsonEncode({'subsonic-response': {'status': 'ok', 'jam': jam}}), 200);

  late final client = MockClient((req) async {
    final name = req.url.pathSegments.last.replaceAll('.view', '');
    final q = {...req.url.queryParameters, if (req.method == 'POST') ...req.bodyFields};
    if (down) throw http.ClientException('Connection refused');
    calls.add((name, q));
    if (elsewhere && (name != 'jamStart' || q['token'] != null)) {
      return http.Response(jsonEncode({'subsonic-response': {'status': 'failed', 'error': {'code': 70, 'message': 'This Jam has ended'}}}), 200);
    }
    switch (name) {
      case 'jamStart':
        return _ok({'token': 'tok', 'url': 'https://music.test/jam/tok', if (!old) 'listen': q['listen'] == 'true', if (!old) 'now': _serverNow()});
      case 'jamTime':
        if (old) return http.Response(jsonEncode({'subsonic-response': {'status': 'failed', 'error': {'code': 0, 'message': 'no'}}}), 200);
        return _ok({'now': _serverNow()});
      case 'jamState':
        return _ok({if (!old) 'now': _serverNow()});
      case 'jamPoll':
        // (it holds the question until something happens, as the real one does)
        final rev = peopleRev;
        for (var i = 0; i < 40 && rev == peopleRev && '${q['people'] ?? peopleRev}' == '$peopleRev'; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          if (down) throw http.ClientException('Connection closed');
        }
        return _ok({'guests': people.length, 'commands': [], if (!old) 'people': people, if (!old) 'peopleRev': peopleRev});
    }
    return _ok({});
  });
}

/// The app playing 3-minute songs s1, s2, … with a 6-second crossfade, in pretend time (as never_two_songs_test).
class _App {
  _App._(this.audio, this.server);

  static Future<_App> start(FakeAudio audio, _Server server) async {
    final a = _App._(audio, server);
    a._do(() {
      a.container = ProviderContainer(overrides: [
        clientProvider.overrideWithValue(SubsonicClient(const Credentials('https://music.test', 'ana', 'pw'), httpClient: server.client)),
        liveEventsProvider.overrideWithValue(null),
        offlineProvider.overrideWithValue(false),
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(_NoDownloads.new),
      ]);
      a.container.read(settingsProvider.notifier).update({'crossfade': 6, 'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
      audioHandler = a.player = EncoreAudioHandler(a.container);
    });
    await a.wait(0.1);
    return a;
  }

  final FakeAudio audio;
  final _Server server;
  final _time = FakeAsync();
  late final ProviderContainer container;
  late final EncoreAudioHandler player;

  JamNotifier get jam => container.read(jamProvider.notifier);
  JamState get state => container.read(jamProvider);

  void _do(void Function() what) => _time.run((_) => what());

  Future<void> _settle() async {
    for (var quiet = 0; quiet < 2;) {
      _time.flushMicrotasks();
      await Future<void>.delayed(Duration.zero);
      quiet = _time.microtaskCount == 0 ? quiet + 1 : 0;
    }
  }

  Future<void> now(void Function() what) async {
    _do(what);
    await _settle();
  }

  Future<void> wait(num seconds) async {
    await _settle();
    for (var left = sec(seconds); left > Duration.zero; left -= sec(0.05)) {
      _time.elapse(left < sec(0.05) ? left : sec(0.05));
      await _settle();
    }
  }

  Future<void> play([int count = 4]) async {
    await now(() => player.playSongs([for (var i = 1; i <= count; i++) Song(id: 's$i', title: 'Song $i', duration: 180)]));
    await wait(0.5);
    expect(audio.heard, 'main:s1');
  }

  /// A friend opens the link and listens along.
  Future<void> friendListens() async {
    server
      ..people = [
        {'name': 'Bo', 'state': 'playing', 'id': 's1', 'positionMs': 1000, 'at': _serverNow(), 'diffMs': 12},
      ]
      ..peopleRev += 1;
    await wait(1);
  }

  Future<void> close() async {
    await now(() => jam.end());
    await wait(30);
    container.dispose();
  }
}

void main() {
  group('the server\'s clock', () {
    test('an answer puts the server\'s time in the middle of the wait for it', () {
      var t = 1000;
      final c = ServerClock(local: () => t);
      expect(c.known, isFalse);
      expect(c.now(), 1000, reason: "before any answer: this device's own time");
      c.add(1000, 1080, 51040); // asked at 1000, heard at 1080: it was 51040 there at about 1040
      t = 1200;
      expect(c.known, isTrue);
      expect(c.now(), 51200);
      expect(c.roundTrip, 80);
    });

    test('the answer that came back fastest is kept', () {
      var t = 0;
      final c = ServerClock(local: () => t);
      c.add(0, 400, 10_000 + 350); // slow, and lopsided: 150 ms out
      expect(c.now() - t, 10_150);
      c.add(500, 520, 10_000 + 510); // fast
      expect(c.now() - t, 10_000);
      c.add(600, 900, 10_000 + 610); // slow again: not believed over the fast one
      expect(c.now() - t, 10_000);
      expect(c.roundTrip, 20);
    });

    test('a kept answer gives way to a newer one of about the same speed as it ages', () {
      var t = 0;
      final c = ServerClock(local: () => t);
      c.add(0, 20, 5010);
      c.add(60_000, 60_024, 65_112); // a minute on, 4 ms slower: within the 5 ms a minute it has aged
      expect(c.now() - t, 5100, reason: 'this device drifted 100 ms in that minute, and the clock followed');
      c.add(60_100, 60_160, 65_130); // much slower: not that one
      expect(c.now() - t, 5100);
    });

    test('an answer heard before it was asked is ignored', () {
      final c = ServerClock(local: () => 0)..add(100, 90, 9999);
      expect(c.known, isFalse);
    });
  });

  group('a playhead', () {
    const head = Playhead(id: 's1', positionMs: 30_000, at: 100_000, playing: true, durationMs: 180_000);

    test('says where the song is at any later time', () {
      expect(head.positionAt(100_000), 30_000);
      expect(head.positionAt(102_500), 32_500);
      expect(const Playhead(id: 's1', positionMs: 30_000, at: 100_000, playing: false).positionAt(160_000), 30_000);
      expect(const Playhead(id: 's1', positionMs: 30_000, at: 100_000, playing: true, speed: 1.25).positionAt(104_000), 35_000);
    });

    test('is said again after a seek, a stall, a pause or another song, and not while the song just plays', () {
      bool moved({String id = 's1', required int pos, bool playing = true, int now = 105_000}) =>
          head.movedFrom(id: id, positionMs: pos, playing: playing, serverNow: now);
      expect(moved(pos: 35_000), isFalse);
      expect(moved(pos: 35_120), isFalse, reason: 'within the slack');
      expect(moved(pos: 34_800), isTrue, reason: 'it stalled for a fifth of a second');
      expect(moved(pos: 90_000), isTrue, reason: 'a seek');
      expect(moved(pos: 35_000, playing: false), isTrue);
      expect(moved(id: 's2', pos: 35_000), isTrue);
    });

    test('goes to the server with its number', () {
      expect(head.toJson(7), {'id': 's1', 'positionMs': 30_000, 'at': 100_000, 'playing': true, 'durationMs': 180_000, 'speed': 1.0, 'n': 7});
      expect(const Playhead(id: 's1', positionMs: 1, at: 2, playing: false).toJson(1).containsKey('durationMs'), isFalse);
    });
  });

  group('a friend\'s line', () {
    JamPerson person(Map<String, dynamic> j) => JamPerson.fromJson(j);
    String says(Map<String, dynamic> j, {int now = 100_000, String? playing = 's1'}) =>
        jamPersonStatus(person(j), serverNow: now, playingId: playing);

    test('reads what the server says about them', () {
      final p = person({'name': ' Bo ', 'state': 'playing', 'id': 's1', 'positionMs': 61_000, 'at': 99_000, 'diffMs': -30});
      expect((p.name, p.state, p.songId, p.positionMs, p.diffMs), ('Bo', 'playing', 's1', 61_000, -30));
      expect(p.listening, isTrue);
      expect(p.inSync, isTrue);
      expect(p.positionAt(101_000), 63_000);
      expect(person({'name': ''}).name, 'A guest');
      expect(person({'name': 'Cy'}).listening, isFalse);
      expect(person({'name': 'Cy', 'state': 'something new'}).state, 'here');
      expect(p, person({'name': 'Bo', 'state': 'playing', 'id': 's1', 'positionMs': 61_000, 'at': 99_000, 'diffMs': -30}));
    });

    test('says whether they listen and how close they are', () {
      expect(says({'name': 'Cy'}), 'Not listening');
      expect(says({'name': 'Bo', 'state': 'playing', 'id': 's1', 'positionMs': 61_000, 'at': 99_000, 'diffMs': 20}), 'In sync · 1:02');
      expect(says({'name': 'Bo', 'state': 'playing', 'id': 's1', 'positionMs': 61_000, 'at': 99_000, 'diffMs': -900}), 'Catching up · 1:02');
      expect(says({'name': 'Bo', 'state': 'buffering', 'id': 's1', 'positionMs': 61_000, 'at': 99_000}), 'Buffering · 1:01');
      expect(says({'name': 'Bo', 'state': 'paused', 'id': 's1', 'positionMs': 61_000, 'at': 99_000}), 'Paused · 1:01');
      expect(says({'name': 'Bo', 'state': 'playing', 'id': 's0', 'positionMs': 61_000, 'at': 99_000}), 'On another song');
    });
  });

  group('an Ensemble friends can listen to', () {
    late FakeAudio audio;
    late _Server server;

    setUp(() async {
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      binding.defaultBinaryMessenger.allMessagesHandler = (channel, handler, message) async => null;
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      JustAudioPlatform.instance = audio = FakeAudio();
      server = _Server();
      friendsListening = false;
    });

    test('starts with listening on, learns the server\'s clock and says where the song is by it', () async {
      final a = await _App.start(audio, server);
      await a.play();
      await a.now(() => audio.main.at(sec(20)));
      await a.now(() => a.jam.start());
      await a.wait(3);

      expect(server.asked('jamStart').first['listen'], 'true');
      expect(server.asked('jamTime').length, greaterThanOrEqualTo(3), reason: 'a few answers to choose the fastest from');
      expect(a.state.shared, isTrue);
      expect(a.jam.clock.known, isTrue);
      expect(a.jam.clock.now() - DateTime.now().millisecondsSinceEpoch, closeTo(_ahead, 60));

      final head = server.heads.last;
      expect(head['id'], 's1');
      expect(head['playing'], isTrue);
      expect(head['durationMs'], 180_000);
      expect(head['speed'], 1.0);
      expect((head['at'] as int) - _serverNow(), inInclusiveRange(-4000, 60), reason: "in the server's time, not this device's");
      // where that puts the song now is where the player is
      final said = Playhead(id: 's1', positionMs: head['positionMs'] as int, at: head['at'] as int, playing: true);
      expect(said.positionAt(a.jam.clock.now()), closeTo(a.player.player.position.inMilliseconds, 150));
      expect(server.states.last['listen'], isTrue);
      await a.close();
    });

    test('a pause and a seek are said at once', () async {
      final a = await _App.start(audio, server);
      await a.play();
      await a.now(() => a.jam.start());
      await a.wait(3);
      await a.friendListens();

      var n = server.heads.length;
      await a.now(() => a.player.pause());
      await a.wait(0.2);
      expect(server.heads.length, greaterThan(n), reason: 'within a fifth of a second');
      expect(server.heads.last['playing'], isFalse);

      await a.now(() => a.player.play());
      await a.wait(0.2);
      expect(server.heads.last['playing'], isTrue);

      n = server.heads.length;
      await a.now(() => a.player.seek(sec(95)));
      await a.wait(1.2); // (the look at the player once a second catches what no event says)
      expect(server.heads.length, greaterThan(n));
      expect(server.heads.last['positionMs'], closeTo(95_000, 1500));
      expect((server.heads.last['n'] as int), greaterThan(server.heads.first['n'] as int), reason: 'each one numbered after the last');
      await a.close();
    });

    test('the stream stalling is said: friends wait with you', () async {
      final a = await _App.start(audio, server);
      await a.play();
      await a.now(() => a.jam.start());
      await a.wait(3);
      await a.friendListens();
      await a.now(() => audio.main.buffering(true));
      await a.wait(0.2);
      expect(server.heads.last['playing'], isFalse, reason: 'not moving while it waits for data');
      await a.now(() => audio.main.buffering(false));
      await a.wait(0.2);
      expect(server.heads.last['playing'], isTrue);
      await a.close();
    });

    test('a server that restarted is told what plays as soon as it answers', () async {
      final a = await _App.start(audio, server);
      await a.play();
      await a.now(() => a.jam.start());
      await a.wait(16);
      server.down = true;
      await a.wait(5);
      server.down = false;
      final n = server.states.length;
      await a.wait(5); // (nothing changes here meanwhile, and the next one was due only 30 s after the start)
      expect(server.states.length, greaterThan(n));
      expect(server.heads.last['playing'], isTrue);
      await a.close();
    });

    test('says which device it is on, and is over here once it goes on on another', () async {
      final a = await _App.start(audio, server);
      await a.play();
      await a.now(() => a.jam.start());
      await a.wait(3);
      for (final call in ['jamStart', 'jamState', 'jamPoll']) {
        expect(server.asked(call).map((q) => q['id']).toSet(), {deviceId()}, reason: call);
      }
      expect(server.asked('jamStart').single['token'], isNull, reason: 'a start takes it over');
      server.elsewhere = true;
      // the switch, before it has heard: this asks about its own Ensemble, and must not take it back
      await a.now(() => a.jam.setListen(false));
      await a.wait(1);
      expect(server.asked('jamStart').last['token'], 'tok');
      expect((a.state.active, a.state.url), (false, null));
      expect(prefs.getString('jamToken'), isNull);
      await a.close();
    });

    test('one saved by another tab of this browser is that tab\'s: left alone here', () async {
      await prefs.setString('jamToken', 'tok');
      await prefs.setString('jamUrl', 'https://music.test/jam/tok');
      await prefs.setString('jamDevice', 'another-tab');
      server.elsewhere = true; // (what the server says to a device the Ensemble isn't on)
      final a = await _App.start(audio, server);
      await a.now(() => a.state);
      await a.wait(1);
      expect(a.state.active, isFalse);
      expect(server.calls.where((c) => c.$1.startsWith('jam')), isEmpty);
      expect(prefs.getString('jamToken'), 'tok', reason: 'the tab it is on needs it when it is loaded again');
      server.elsewhere = false;
      await a.now(() => a.jam.start()); // (started here, it goes on here)
      await a.wait(1);
      expect((a.state.active, prefs.getString('jamDevice')), (true, deviceId()));
      await a.close();
      expect(prefs.getString('jamDevice'), isNull);
    });

    test('the next song is said when it starts, and songs change without a crossfade meanwhile', () async {
      final a = await _App.start(audio, server);
      await a.play();
      await a.now(() => a.jam.start());
      await a.wait(3);
      expect(friendsListening, isTrue);
      await a.now(() => audio.main.at(sec(170)));
      await a.wait(0.5);
      await a.now(() => audio.main.at(sec(175)));
      await a.wait(2);
      expect(audio.blend, isNull, reason: 'no second player: one playhead has to be true for everyone');
      expect(audio.heard, 'main:s1');
      await a.now(() => audio.main.next());
      await a.wait(0.3);
      expect(server.heads.last['id'], 's2');
      expect(server.heads.last['positionMs'], lessThan(1500));
      await a.close();
      expect(friendsListening, isFalse, reason: 'the Ensemble ended: crossfades are back');
    });

    test('who is here comes with where they are', () async {
      final a = await _App.start(audio, server);
      await a.play();
      await a.now(() => a.jam.start());
      await a.wait(2);
      expect(a.state.people, isEmpty);
      await a.friendListens();
      expect(a.state.guests, 1);
      expect(a.state.people.single.name, 'Bo');
      expect(a.state.people.single.inSync, isTrue);
      expect(server.asked('jamPoll').last['people'], '1', reason: 'it asks from the last word it heard about them');
      await a.close();
    });

    test('switching listening off tells the server, stops the playheads and brings crossfades back', () async {
      final a = await _App.start(audio, server);
      await a.play();
      await a.now(() => a.jam.start());
      await a.wait(2);
      await a.friendListens();
      await a.now(() => a.jam.setListen(false));
      await a.wait(1);
      expect(server.asked('jamStart').last['listen'], 'false');
      expect(server.states.last['listen'], isFalse);
      expect(server.states.last.containsKey('play'), isFalse);
      expect(a.state.shared, isFalse);
      expect(a.state.people.single.listening, isFalse);
      expect(friendsListening, isFalse);
      expect(prefs.getBool('jamListen'), isFalse, reason: 'kept for the next Ensemble');
      await a.now(() => a.jam.setListen(true));
      await a.wait(1);
      expect(server.states.last['play'], isA<Map>());
      expect(friendsListening, isTrue);
      await a.now(() => a.jam.end());
      expect(a.state.active, isFalse);
      expect(a.state.listen, isTrue, reason: 'the choice outlives the Ensemble');
      await a.close();
    });

    test('a server from before listening along: an Ensemble as it was', () async {
      server.old = true;
      final a = await _App.start(audio, server);
      await a.play();
      await a.now(() => a.jam.start());
      await a.wait(3);
      expect(a.state.active, isTrue);
      expect(a.state.canListen, isFalse);
      expect(a.state.shared, isFalse);
      expect(server.heads, isEmpty);
      expect(server.states.last.containsKey('listen'), isFalse);
      expect(server.states.last['now'], isA<Map>(), reason: 'the queue still goes');
      expect(server.asked('jamPoll').last.containsKey('people'), isFalse);
      expect(friendsListening, isFalse);
      await a.close();
    });

    testWidgets('the sheet: the switch before starting, and its word when the server is too old', (t) async {
      Widget sheet(JamState s) => ProviderScope(
        overrides: [
          jamProvider.overrideWith(() => _Fixed(s)),
          repoProvider.overrideWithValue(Repo(SubsonicClient(const Credentials('https://music.test', 'ana', 'pw'), httpClient: server.client), _NoDb(), false, const Settings())),
        ],
        child: MaterialApp(home: Scaffold(body: Builder(builder: (c) => TextButton(onPressed: () => showJamSheet(c), child: const Text('go'))))),
      );
      await t.pumpWidget(sheet(const JamState()));
      await t.tap(find.text('go'));
      await t.pumpAndSettle();
      expect(find.text('Friends can listen on their own devices'), findsOneWidget);
      expect(t.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isTrue);
      expect(t.takeException(), isNull);

      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(sheet(const JamState(active: true, url: 'https://music.test/jam/tok', guests: 2)));
      await t.tap(find.text('go'));
      await t.pumpAndSettle();
      expect(find.text('Your server needs Conductor 1.14 or newer for this'), findsOneWidget);
      expect(t.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged, isNull);
      expect(find.textContaining('listen along'), findsNothing);
      expect(t.takeException(), isNull);
    });

    testWidgets('the sheet: who is here, and how close each friend who listens is', (t) async {
      final jam = JamState(
        active: true,
        url: 'https://music.test/jam/tok',
        guests: 3,
        canListen: true,
        people: [
          JamPerson(name: 'Bo', state: 'playing', songId: 's1', positionMs: 61_000, at: DateTime.now().millisecondsSinceEpoch, diffMs: 15),
          const JamPerson(name: 'Di', state: 'buffering', songId: 's1', positionMs: 30_000),
          const JamPerson(name: 'Cy'),
        ],
      );
      await t.pumpWidget(ProviderScope(
        overrides: [
          jamProvider.overrideWith(() => _Fixed(jam)),
          repoProvider.overrideWithValue(Repo(SubsonicClient(const Credentials('https://music.test', 'ana', 'pw'), httpClient: server.client), _NoDb(), false, const Settings())),
        ],
        child: MaterialApp(home: Scaffold(body: Builder(builder: (c) => TextButton(onPressed: () => showJamSheet(c), child: const Text('go'))))),
      ));
      await t.tap(find.text('go'));
      await t.pumpAndSettle();
      expect(find.textContaining('listen along'), findsOneWidget);
      expect(find.text('Here now'), findsOneWidget);
      expect(find.text('3 guests'), findsOneWidget);
      expect(find.textContaining('In sync · 1:0'), findsOneWidget);
      expect(find.text('Buffering · 0:30'), findsOneWidget);
      expect(find.text('Not listening'), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox()); // (the list's once-a-second tick ends with it)
    });
  });
}

class _NoDb implements LibraryDb {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Fixed extends JamNotifier {
  _Fixed(this._s);
  final JamState _s;
  @override
  JamState build() => _s;
  @override
  String get playingId => 's1';
}
