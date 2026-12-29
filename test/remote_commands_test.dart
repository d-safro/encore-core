// The remote's presses on the device they're for (data/devices.dart): the real notifier and player on a pretend
// sound system (fake_audio.dart) in pretend time, with a pretend server that keeps commands as Conductor 1.14 did
// (numbered from 1, and never dropped) or as later ones do (numbers from the clock).
import 'dart:convert';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/devices.dart';
import 'package:encore_core/data/events.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_audio.dart';

Duration sec(num s) => Duration(milliseconds: (s * 1000).round());

class _NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

/// A server with devices: commands wait here for the one device there is.
class _Server {
  _Server(this._now);
  final int Function() _now; // its clock
  List<Map<String, dynamic>>? _cmds; // null: it doesn't know the device (it restarted)
  int seq = 0;

  /// Said by the app with each devicePoll.
  final acks = <int>[];

  /// Each state the app sent by itself (deviceState).
  final states = <Map<String, dynamic>>[];

  /// What the app last said it's playing.
  RemoteState said = const RemoteState();

  void restart({int from = 0}) {
    _cmds = null;
    seq = from;
  }

  void press(String type, [Map<String, dynamic> args = const {}]) =>
      _cmds!.add({'type': type, ...args, 'seq': ++seq, 'at': _now()});

  http.Response _ok(Map<String, dynamic> r) =>
      http.Response(jsonEncode({'subsonic-response': {'status': 'ok', ...r}}), 200);
  http.Response _error(int code) => http.Response(
      jsonEncode({'subsonic-response': {'status': 'failed', 'error': {'code': code, 'message': 'No device like that'}}}), 200);

  late final client = MockClient((req) async {
    final q = {...req.url.queryParameters, if (req.method == 'POST') ...req.bodyFields};
    if (q['state'] != null) said = RemoteState.fromJson(jsonDecode(q['state']!));
    switch (req.url.pathSegments.last) {
      case 'deviceHello':
        _cmds ??= [];
        return _ok({'devices': {'device': []}});
      case 'deviceState':
        states.add((jsonDecode(q['state']!) as Map).cast<String, dynamic>());
      case 'devicePoll':
        final ack = int.parse(q['ack']!);
        acks.add(ack);
        for (var i = 0; i < 40; i++) {
          final cmds = _cmds;
          if (cmds == null) return _error(70);
          final news = [for (final c in cmds) if (c['seq'] as int > ack) c];
          if (news.isNotEmpty) return _ok({'devicePoll': {'commands': news, 'now': _now()}});
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
        return _ok({'devicePoll': {'commands': [], 'now': _now()}});
    }
    return _ok({});
  });
}

/// The app with 3-minute songs s1, s2, …, in pretend time (as jam_test).
class _App {
  _App(this.time);
  final FakeAsync time;
  final audio = FakeAudio();
  late final ProviderContainer container;
  late final EncoreAudioHandler player;

  Future<void> open(_Server server) async {
    JustAudioPlatform.instance = audio;
    time.run((_) {
      container = ProviderContainer(overrides: [
        clientProvider.overrideWithValue(SubsonicClient(const Credentials('https://music.test', 'ana', 'pw'), httpClient: server.client)),
        liveEventsProvider.overrideWithValue(null),
        offlineProvider.overrideWithValue(false),
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(_NoDownloads.new),
      ]);
      container.read(settingsProvider.notifier).update({'crossfade': 0, 'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
      audioHandler = player = EncoreAudioHandler(container);
    });
    await wait(0.1);
    time.run((_) => player.playSongs([for (var i = 1; i <= 6; i++) Song(id: 's$i', title: 'Song $i', duration: 180)]));
    await wait(0.5);
    time.run((_) => player.pause());
    await wait(0.1);
    time.run((_) => container.listen(devicesProvider, (_, _) {}));
    await wait(1);
  }

  /// The app's process ends, without a goodbye.
  Future<void> kill() async {
    // (the container itself is left open: the player's late timers still read it)
    await prefs.setBool('connectDevices', false);
    time.run((_) {
      container.invalidate(devicesProvider);
      container.read(devicesProvider);
      player.pause();
    });
    await wait(30);
    await prefs.remove('connectDevices');
  }

  Future<void> _settle() async {
    for (var quiet = 0; quiet < 2;) {
      time.flushMicrotasks();
      await Future<void>.delayed(Duration.zero);
      quiet = time.microtaskCount == 0 ? quiet + 1 : 0;
    }
  }

  Future<void> wait(num seconds) async {
    await _settle();
    for (var left = sec(seconds); left > Duration.zero; left -= sec(0.1)) {
      time.elapse(left < sec(0.1) ? left : sec(0.1));
      await _settle();
    }
  }

  (int, bool) get now => (audio.main.index, audio.main.playing);
}

void main() {
  late FakeAsync time;
  late _Server server;
  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({'deviceId': 'phone-0000000001'});
    prefs = await SharedPreferences.getInstance();
    time = FakeAsync();
    final start = DateTime.now().millisecondsSinceEpoch;
    server = _Server(() => start + time.elapsed.inMilliseconds);
  });

  for (final how in ['play', 'toggle']) {
    test('what is pressed after Play ($how) is done while the music plays', () async {
      final app = _App(time);
      await app.open(server);
      server.press(how);
      await app.wait(2);
      expect(app.now, (0, true));
      server.press('next');
      await app.wait(2);
      expect(app.now, (1, true));
      server.press('pause');
      await app.wait(2);
      expect(app.now, (1, false));
    });
  }

  test('after its connection dropped, a playing device says where it is again', () async {
    // (a server from before keeps the place said with the hello without its time, and the others show it
    // standing still)
    final app = _App(time);
    await app.open(server);
    server.press('play');
    await app.wait(5);
    server.restart(); // it no longer knows the device: the app says hello again
    server.states.clear();
    await app.wait(30);
    expect(server.states, isNotEmpty);
    expect(server.states.last['playing'], isTrue);
  });

  test('a queue of more than 500 songs is told as the 500 around the playing one, for "Play here"', () async {
    final app = _App(time);
    await app.open(server);
    time.run((_) => app.player.playSongs([for (var i = 0; i < 1200; i++) Song(id: 'l$i', title: 'Song $i', duration: 180)], index: 700));
    await app.wait(2);
    expect(server.said.songId, 'l700');
    expect(server.said.queue.length, 500);
    expect(server.said.queue[server.said.index], 'l700');
    expect(server.said.queue.last, 'l1149');
    await app.kill();
  });

  group('opened again, the app does not repeat what it did', () {
    for (final (name, from) in [('numbered from 1', 0), ('numbered from the clock', 1_790_000_000_000)]) {
      test(name, () async {
        server.seq = from;
        var app = _App(time);
        await app.open(server);
        server.press('next');
        server.press('play');
        await app.wait(2);
        expect(app.now, (1, true));
        await app.kill();

        app = _App(time);
        await app.open(server);
        await app.wait(3);
        expect(app.now, (0, false), reason: 'nobody pressed anything');
        server.press('next');
        await app.wait(2);
        expect(app.now, (1, false), reason: 'a new press is done');
      });
    }

    test('what was pressed while it was closed is done', () async {
      var app = _App(time);
      await app.open(server);
      server.press('next');
      await app.wait(2);
      await app.kill();
      server.press('skipTo', {'index': 3});
      app = _App(time);
      await app.open(server);
      await app.wait(2);
      expect(app.now, (3, true));
    });

    test('a server that started again, with lower numbers than before, is still listened to', () async {
      server.seq = 1_790_000_000_000;
      var app = _App(time);
      await app.open(server);
      server.press('next');
      await app.wait(2);
      expect(app.now, (1, false));

      // the app stayed open
      server.restart();
      await app.wait(40);
      server.press('next');
      await app.wait(2);
      expect(app.now, (2, false));
      await app.kill();

      // and one opened later
      server.restart();
      app = _App(time);
      await app.open(server);
      server.press('next');
      await app.wait(2);
      expect(app.now, (1, false));
    });
  });
}
