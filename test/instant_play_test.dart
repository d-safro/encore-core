// A song you don't have plays at once on a server that plays it while it downloads it (Conductor's instant play):
// the real player (playback/handler.dart) on the pretend sound system (fake_audio.dart) and pretend time, with a
// pretend server that says how getting each song is going. Nothing is paused to wait for such a song, it isn't
// started again when your copy arrives in the middle of it, and where the server can't play it at once (or doesn't
// play songs at once at all) it's waited for as before.
import 'dart:convert';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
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

/// The server, as far as songs you don't have go: whether it plays them at once, and for each song how its
/// download is going (status, your copy's id) and how playing it at once is.
class _Server {
  bool instant = true;
  num delay = 0; // how long it takes to answer, in seconds
  final status = <String, (String, String?)>{};
  final playing = <String, String>{};
  final asked = <String>[];
  final ahead = <String>[]; // the songs it was asked to get ready before their turn

  http.Response answer(http.Request req) {
    final method = req.url.pathSegments.last;
    final q = req.method == 'POST' ? Uri(query: req.body).queryParametersAll : req.url.queryParametersAll;
    asked.add(method);
    if (method == 'lookupSongs') ahead.addAll(q['ahead'] ?? const []);
    final body = switch (method) {
      'lookupSongs' => {
        'lookupSongs': {
          'song': [
            for (final id in q['id'] ?? const <String>[])
              {
                'id': id,
                'status': status[id]?.$1 ?? 'searching',
                if (status[id]?.$2 != null) 'songId': status[id]!.$2,
                'temporary': true,
                if (playing[id] != null) 'instant': playing[id],
              },
          ],
          'trialHours': 24,
          'perDay': 40,
          'instant': instant,
        },
      },
      'getSong' => {
        'song': {'id': q['id']!.first, 'title': 'Yours', 'artist': 'A', 'duration': 180},
      },
      _ => <String, dynamic>{},
    };
    return http.Response(jsonEncode({'subsonic-response': {'status': 'ok', ...body}}), 200);
  }
}

/// The app with a queue, on pretend time (as in never_two_songs_test.dart: the player lives in the pretend-time
/// zone, and [wait] moves its time on a little at a time, letting the real event loop turn in between).
class _App {
  _App._(this.audio, this.server);

  static Future<_App> start(FakeAudio audio, _Server server) async {
    final a = _App._(audio, server);
    a._do(() {
      a.container = ProviderContainer(overrides: [
        clientProvider.overrideWith((ref) => SubsonicClient(
          const Credentials('https://music.test', 'me', 'pw'),
          httpClient: MockClient((req) async {
            if (server.delay > 0) await Future<void>.delayed(sec(server.delay));
            return server.answer(req);
          }),
        )),
        offlineProvider.overrideWithValue(false),
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(_NoDownloads.new),
      ]);
      a.container.read(settingsProvider.notifier).update({'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
      a.player = EncoreAudioHandler(a.container);
    });
    await a.wait(0.1);
    return a;
  }

  final FakeAudio audio;
  final _Server server;
  final _time = FakeAsync();
  late final ProviderContainer container;
  late final EncoreAudioHandler player;

  FakePlayer get main => audio.main;
  String? get showing => player.mediaItem.value?.id;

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

  /// Two songs you don't have, then one of yours.
  static final queue = [
    const Song(id: 'dz-t-1', title: 'New one', duration: 180, lookup: LookupState.available),
    const Song(id: 'dz-t-2', title: 'New two', duration: 180, lookup: LookupState.available),
    const Song(id: 's3', title: 'Yours already', duration: 180),
  ];

  Future<void> play() async {
    await now(() => player.playSongs(queue));
    await wait(0.5);
  }

  Future<void> close() async {
    await wait(700); // the songs still being got are checked on for ten minutes at most
    container.dispose();
  }
}

void main() {
  late FakeAudio audio;
  late _Server server;
  final notices = <String>[];

  setUp(() async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.defaultBinaryMessenger.allMessagesHandler = (channel, handler, message) async => null;
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = audio = FakeAudio();
    server = _Server();
    notices.clear();
  });

  final listening = playerNotices.stream.listen(notices.add);
  tearDownAll(listening.cancel);

  test('a song you don\'t have plays at once: nothing waits, and nothing says it\'s being got', () async {
    final a = await _App.start(audio, server);
    await a.play();
    expect(audio.heard, 'main:dz-t-1');
    expect(a.player.waitingFor, isNull);
    expect(server.asked, contains('lookupSongs'), reason: 'your copy is still asked for');
    expect(notices.where((n) => n.startsWith('Getting')), isEmpty);
    // on to the next one, with the server's word known from the start: it's never paused
    final before = a.main.asked.length;
    await a.now(() => a.main.next());
    await a.wait(0.5);
    expect(audio.heard, 'main:dz-t-2');
    expect(a.main.asked.sublist(before), isNot(contains('pause')));
    expect(a.player.waitingFor, isNull);
    await a.close();
  });

  test('the very first song you don\'t have isn\'t held either: the server\'s word is known before it', () async {
    server.delay = 0.4; // a server some way off
    final a = await _App.start(audio, server);
    await a.wait(2); // the app is open a moment before a song is played
    await a.play();
    expect(audio.heard, 'main:dz-t-1');
    expect(a.main.asked, isNot(contains('pause')));
    await a.close();
  });

  test('the next song you don\'t have is got ready before its turn, once', () async {
    final a = await _App.start(audio, server);
    await a.play();
    expect(server.ahead, ['dz-t-2'], reason: 'the next one, while the first plays');
    await a.now(() => a.main.next());
    await a.wait(0.5);
    expect(audio.heard, 'main:dz-t-2');
    expect(server.ahead, ['dz-t-2'], reason: 'the one after it is yours: nothing to get ready');
    await a.close();
  });

  test('your copy arrives in the middle of the song: it goes on, and is your song from then on', () async {
    final a = await _App.start(audio, server);
    await a.play();
    server.playing['dz-t-1'] = 'playing';
    await a.now(() => a.main.at(sec(60)));
    final before = a.main.asked.length;
    server.status['dz-t-1'] = ('ready', 'mine-1');
    await a.wait(6); // the next look at how it's going
    expect(a.player.currentSong?.id, 'mine-1');
    expect(a.showing, 'mine-1');
    expect(audio.heard, 'main:dz-t-1', reason: 'what plays is still what the server began to send');
    expect(a.main.position, sec(60));
    expect(a.main.asked.sublist(before), isEmpty, reason: 'not loaded again, not taken back to its start');
    expect(a.player.isOnTrial('mine-1'), isTrue);
    await a.close();
  });

  test('a song the server couldn\'t play at once is waited for, and plays from your copy when it\'s there', () async {
    final a = await _App.start(audio, server);
    await a.play();
    expect(audio.heard, 'main:dz-t-1');
    server.playing['dz-t-1'] = 'failed'; // (it sent silence in the song's place)
    await a.wait(6);
    expect(a.player.waitingFor, 'dz-t-1');
    expect(audio.heard, '', reason: 'paused: only silence would play');
    expect(notices.where((n) => n.startsWith('Getting "New one"')), hasLength(1));
    server.status['dz-t-1'] = ('ready', 'mine-1');
    await a.wait(6);
    expect(a.player.waitingFor, isNull);
    expect(audio.heard, 'main:mine-1', reason: 'your copy, from its start');
    expect(a.main.position, Duration.zero);
    await a.close();
  });

  test('a song waited for plays the moment the server has it to play: loaded again, from its start', () async {
    final a = await _App.start(audio, server);
    await a.play();
    server.playing['dz-t-1'] = 'failed'; // (silence was sent: its Soulseek download hadn't begun)
    await a.wait(6);
    expect(a.player.waitingFor, 'dz-t-1');
    expect(audio.heard, '');
    final before = a.main.asked.length;
    server.playing['dz-t-1'] = 'playing'; // it has begun, and is played as it arrives
    await a.wait(6);
    expect(a.main.asked.sublist(before), allOf(contains('play'), isNot(contains('pause'))));
    expect(a.player.waitingFor, isNull);
    expect(audio.heard, 'main:dz-t-1');
    expect(a.main.position, Duration.zero);
    expect(a.player.currentSong?.id, 'dz-t-1');
    // your copy arrives while it plays: it goes on from where it is
    await a.now(() => a.main.at(sec(30)));
    server.status['dz-t-1'] = ('ready', 'mine-1');
    await a.wait(6);
    expect(a.player.currentSong?.id, 'mine-1');
    expect(audio.heard, 'main:dz-t-1');
    expect(a.main.position, sec(30));
    await a.close();
  });

  test('its download finds no copy while it plays at once: it plays on, and isn\'t skipped', () async {
    final a = await _App.start(audio, server);
    await a.play();
    server.playing['dz-t-1'] = 'playing';
    server.status['dz-t-1'] = ('notfound', null);
    await a.wait(6);
    expect(audio.heard, 'main:dz-t-1');
    expect(notices.where((n) => n.startsWith('Skipped')), isEmpty);
    await a.close();
  });

  test('a server that doesn\'t play songs at once: waited for, as before', () async {
    server.instant = false;
    final a = await _App.start(audio, server);
    await a.play();
    expect(a.player.waitingFor, 'dz-t-1');
    expect(audio.heard, '');
    expect(notices.where((n) => n.startsWith('Getting "New one"')), hasLength(1));
    // no copy of it anywhere: skipped, on to the next
    server.status['dz-t-1'] = ('notfound', null);
    await a.wait(6);
    expect(notices.where((n) => n.startsWith('Skipped "New one"')), hasLength(1));
    expect(a.main.song, 'dz-t-2');
    await a.close();
  });

  test('a song that took long to come, or that nobody had at first, is asked about again when it\'s its turn', () async {
    server.instant = false;
    server.delay = 0.1;
    server.status['dz-t-2'] = ('limit', null); // today's songs were used up
    final a = await _App.start(audio, server);
    await a.now(() => a.player.playSongs([_App.queue[2], _App.queue[0], const Song(id: 's4', title: 'Yours too', duration: 180), _App.queue[1]]));
    await a.wait(660); // eleven minutes: neither is checked on any more
    server.status['dz-t-1'] = ('ready', 'mine-1');
    server.status['dz-t-2'] = ('ready', 'mine-2');
    for (final mine in ['mine-1', 'mine-2']) {
      await a.now(() => a.main.next());
      await a.wait(0.5);
      expect(audio.heard, 'main:$mine');
      if (mine == 'mine-1') await a.now(() => a.main.next()); // yours, between them
      await a.wait(0.5);
    }
    expect(notices.where((n) => n.startsWith('Skipped')), isEmpty);
    await a.close();
  });

  test('one that still can\'t be had is skipped right after asking', () async {
    server.instant = false;
    server.delay = 0.1;
    server.status.addAll({'dz-t-1': ('limit', null), 'dz-t-2': ('notfound', null)});
    final a = await _App.start(audio, server);
    await a.now(() => a.player.playSongs([_App.queue[2], _App.queue[0], _App.queue[1], const Song(id: 's4', title: 'Yours too', duration: 180)]));
    await a.wait(660);
    await a.now(() => a.main.next());
    await a.wait(0.5);
    expect(audio.heard, 'main:s4');
    expect(notices.where((n) => n.startsWith('Skipped')), hasLength(1), reason: 'the other one too, without a word each');
    await a.close();
  });
}
