// Never two songs at once. The crossfade plays the next song on a second player; these tests run the real
// player (playback/handler.dart) on a pretend sound system (fake_audio.dart) and pretend time, and listen to
// what comes out: outside a blend it's one song, from the main player, whatever goes wrong meanwhile (a stream
// that stops answering after the server's address changed, a skip in the middle of a blend, a new queue).
import 'dart:async';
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

/// At [s] seconds or just after. (Where a player is put comes from just_audio's reading of the real clock.)
Matcher around(num s) => allOf(greaterThanOrEqualTo(sec(s)), lessThan(sec(s + 2)));

/// The server's address (it changes when a USB cable to its computer is plugged in or out).
class _Address extends Notifier<String> {
  @override
  String build() => 'https://music.test';
  void changeTo(String address) => state = address;
}

final _address = NotifierProvider<_Address, String>(_Address.new);

class _NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

/// The app playing a queue of 3-minute songs s1, s2, … with a 6-second crossfade, on pretend time.
///
/// The time is fake_async's, but not inside its usual `fakeAsync(() {…})`: just_audio waits on futures that
/// only real turns of the event loop complete (a cancelled stream's), which never come in there. So the
/// player lives in the pretend-time zone, and [wait] moves its time on a little at a time from a normal
/// async test, letting the real event loop turn in between.
class _App {
  _App._(this.audio);

  static Future<_App> start(FakeAudio audio, {Map<String, dynamic> settings = const {}}) async {
    final a = _App._(audio);
    a._do(() {
      a.container = ProviderContainer(overrides: [
        clientProvider.overrideWith((ref) => SubsonicClient(
          Credentials(ref.watch(_address), 'me', 'pw'),
          httpClient: MockClient((_) async => http.Response(jsonEncode({'subsonic-response': {'status': 'ok'}}), 200)),
        )),
        offlineProvider.overrideWithValue(false),
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(_NoDownloads.new),
      ]);
      // nothing but the player talks to the server: no scrobbles, no queue kept there, no autoplay songs
      a.container.read(settingsProvider.notifier).update({
        'crossfade': 6,
        'scrobble': false,
        'autoplay': false,
        'syncPlayQueue': false,
        ...settings,
      });
      a.player = EncoreAudioHandler(a.container);
    });
    await a.wait(0.1);
    return a;
  }

  final FakeAudio audio;
  final _time = FakeAsync();
  late final ProviderContainer container;
  late final EncoreAudioHandler player;

  FakePlayer get main => audio.main;
  FakePlayer? get blend => audio.blend;

  /// The song shown as playing.
  String? get showing => player.mediaItem.value?.id;

  /// Everything done to the player is done in pretend time (its timers and time limits are then pretend too).
  void _do(void Function() what) => _time.run((_) => what());

  /// What's under way gets as far as it can without time passing.
  Future<void> _settle() async {
    for (var quiet = 0; quiet < 2;) {
      _time.flushMicrotasks();
      await Future<void>.delayed(Duration.zero); // a real turn of the event loop
      quiet = _time.microtaskCount == 0 ? quiet + 1 : 0;
    }
  }

  /// Something happens (a button, the song moving on), and the player reacts to it.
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

  static List<Song> songs(int n, {String prefix = 's'}) =>
      [for (var i = 1; i <= n; i++) Song(id: '$prefix$i', title: 'Song $i', duration: 180)];

  Future<void> play([int count = 4]) async {
    await now(() => player.playSongs(songs(count)));
    await wait(0.5);
    expect(audio.heard, 'main:s1');
  }

  /// The playing song gets to [seconds] (of its 3 minutes).
  Future<void> songAt(num seconds) => now(() => main.at(sec(seconds)));

  /// The playing song ends and the next one starts by itself.
  Future<void> songEnds() => now(() => main.next());

  /// Plays the song on up to the middle of its crossfade into the next one: both are heard.
  Future<void> blendHalfWay() async {
    final on = main.song, i = main.index;
    await songAt(170); // 10 s left: the next song is loaded on the second player
    await wait(0.5);
    await songAt(174); // 6 s left: the blend starts
    await wait(3);
    await songAt(177);
    expect(audio.heard, 'main:$on blend:${main.songs[i + 1]}', reason: 'half-way through the blend');
  }

  /// From half-way to the end of the crossfade: only the next song is heard, from the second player.
  Future<void> restOfBlend() async {
    await wait(3);
    await now(() {
      main.at(sec(180));
      blend!.at(sec(6));
    });
    expect(audio.heard, 'blend:${blend!.song}', reason: 'the blend is over: the playing song has faded out');
  }

  Future<void> close() async {
    await wait(30); // what's still under way ends
    container.dispose();
  }
}

void main() {
  late FakeAudio audio;

  setUp(() async {
    // no platform underneath: every plugin call is answered "not here" at once
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.defaultBinaryMessenger.allMessagesHandler = (channel, handler, message) async => null;
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = audio = FakeAudio();
  });

  // The way to the server is found out at start-up (home or away, a USB cable), while the queue of last time is
  // still being loaded.
  for (final playerIsThere in [false, true]) {
    test('the queue of last time keeps its place when the address changes as it loads '
        '(${playerIsThere ? 'the player is loading it' : 'the player is still starting'})', () async {
      await prefs.setString('queue', jsonEncode({
        'songs': [for (final s in _App.songs(3)) s.toJson()],
        'index': 1,
        'position': 42000,
      }));
      final starting = audio.starting = Completer<void>();
      audio.stall('load');
      final a = await _App.start(audio);
      if (playerIsThere) await a.now(starting.complete);
      await a.now(() => a.container.read(_address.notifier).changeTo('http://home.test'));
      await a.wait(0.5);
      if (!playerIsThere) await a.now(starting.complete);
      await a.now(audio.answer);
      await a.wait(0.5);
      expect(a.showing, 's2');
      expect(a.player.player.position, around(42));
      await a.now(a.player.play);
      expect(audio.heard, 'main:s2');
      expect(a.main.position, around(42));
      await a.close();
    });
  }

  group('a crossfade', () {
    test('blends the two songs, then the main player carries the next one on alone', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      expect(a.main.volume, closeTo(0.71, 0.03)); // equal-power: both at about 71% half-way
      expect(a.blend!.volume, closeTo(0.71, 0.03));
      await a.restOfBlend();
      await a.songEnds();
      await a.wait(1);
      expect(audio.heard, 'main:s2');
      expect(a.showing, 's2');
      expect(a.main.volume, 1);
      expect(a.main.position, around(6), reason: "from where the second player was, not from the song's start");
      expect(a.blend, isNull, reason: 'the second player is stopped');
      await a.close();
    });

    test('the server\'s address changes in the middle of a blend: one song, played the new way', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      await a.now(() => a.container.read(_address.notifier).changeTo('http://127.0.0.1:4533'));
      await a.wait(1);
      expect(audio.heard, 'main:s1', reason: 'the blend ended: the song carries on by itself');
      expect(a.main.volume, 1);
      expect(a.main.position, around(177), reason: 'from where it was');
      expect(a.blend, isNull);
      await a.close();
    });
  });

  group('a stream that stops answering (the server\'s address changed under it)', () {
    test('at the hand-over: the second player is stopped all the same, the next song plays alone', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      await a.restOfBlend();
      audio.stall('seek'); // the main player's stream no longer answers
      await a.songEnds();
      await a.wait(12);
      expect(a.blend, isNull, reason: 'the second player is stopped');
      expect(audio.heard, 'main:s2');
      expect(a.main.volume, 1);
      // and it stays that way: the song after it plays alone too
      audio.answer();
      await a.songEnds();
      await a.wait(1);
      expect(audio.heard, 'main:s3');
      await a.close();
    });

    test('pausing while the hand-over waits stops the second player too', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      await a.restOfBlend();
      audio.stall('seek');
      await a.songEnds();
      await a.wait(1); // the hand-over is waiting for the main player
      expect(audio.heard, 'blend:s2');
      await a.now(() => a.player.pause());
      await a.wait(0.5);
      expect(audio.heard, '', reason: 'paused means silence');
      expect(a.blend?.playing ?? false, isFalse);
      await a.close();
    });

    test('the next song never loads on the second player: no blend, a plain change, nothing left over', () async {
      final a = await _App.start(audio);
      await a.play();
      audio.stall('load', blend: true);
      await a.songAt(170);
      await a.wait(4);
      await a.songAt(174);
      await a.wait(6);
      expect(audio.heard, 'main:s1', reason: 'no blend without the next song');
      expect(a.main.volume, 1);
      await a.songEnds();
      await a.wait(3);
      expect(audio.heard, 'main:s2');
      expect(a.blend, isNull, reason: 'the second player is let go of');
      // the one after it blends again
      audio.answer();
      await a.blendHalfWay();
      await a.close();
    });

    test('the second player doesn\'t answer "pause": it\'s muted first and stopped anyway', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      audio.stall('pause', blend: true);
      final second = a.blend!;
      await a.now(() => a.player.pause());
      await a.wait(0.1);
      expect(second.volume, 0, reason: 'silent at once');
      await a.wait(5);
      expect(second.gone, isTrue);
      await a.close();
    });
  });

  group('in the middle of a blend', () {
    test('Next: the next song carries on from where the second player was, alone', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      await a.now(() => a.blend!.at(sec(3)));
      await a.now(() => a.player.skipToNext());
      await a.wait(1);
      expect(audio.heard, 'main:s2');
      expect(a.showing, 's2');
      expect(a.main.position, around(3));
      expect(a.blend, isNull);
      await a.close();
    });

    test('Next twice, the main player slow to answer: the song after next plays alone, from its start', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      audio.stall('volume'); // the hand-over waits for the main player
      await a.now(() => a.player.skipToNext());
      await a.wait(0.2);
      await a.now(() => a.player.skipToNext());
      await a.wait(0.1);
      expect(a.showing, 's3');
      expect(a.blend?.heard ?? false, isFalse, reason: 's2 is no longer heard under s3');
      audio.answer();
      await a.wait(1);
      expect(audio.heard, 'main:s3');
      expect(a.main.volume, 1);
      expect(a.main.position, lessThan(sec(1)), reason: "not put where the second player was in s2");
      await a.close();
    });

    test('while the main player is still taking over, the next blend is not set up on the second player', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      await a.restOfBlend();
      audio.stall('seek'); // the hand-over waits
      await a.songEnds();
      await a.wait(0.5);
      await a.songAt(170); // (a very short song: already near its end)
      await a.wait(0.5);
      expect(a.blend!.song, 's2', reason: 'still playing the song being handed over');
      expect(audio.made.expand((p) => p.asked), isNot(contains('load s3')));
      await a.wait(8); // the hand-over gave up waiting; now the next blend is set up
      await a.songAt(170.5);
      await a.wait(0.5);
      expect(audio.made.expand((p) => p.asked), contains('load s3'));
      expect(audio.heard, 'main:s2');
      await a.close();
    });

    test('Previous starts the song again: it plays on by itself', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      await a.now(() => a.player.skipToPrevious());
      await a.wait(0.5);
      expect(audio.heard, 'main:s1');
      expect(a.main.position, lessThan(sec(1)));
      expect(a.main.volume, 1);
      await a.wait(8); // and no blend goes on fading it out
      expect(audio.heard, 'main:s1');
      expect(a.main.volume, 1);
      await a.close();
    });

    test('the playing song is picked again in the queue: the same', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      await a.now(() => a.player.skipToQueueItem(0));
      await a.wait(0.5);
      expect(audio.heard, 'main:s1');
      expect(a.main.position, lessThan(sec(1)));
      expect(a.main.volume, 1);
      await a.wait(8);
      expect(audio.heard, 'main:s1');
      expect(a.main.volume, 1);
      await a.close();
    });

    test('another queue is played: its song plays alone, from its start', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      // its second song: one place on from the song that was fading out, like the song the blend was into
      await a.now(() => a.player.playSongs(_App.songs(3, prefix: 'n'), index: 1));
      await a.wait(1);
      expect(audio.heard, 'main:n2');
      expect(a.showing, 'n2');
      expect(a.main.volume, 1);
      expect(a.main.position, lessThan(sec(1)));
      expect(a.blend, isNull);
      await a.close();
    });

    test('the playing song is played again from its list (a new queue, the same song): it plays on by itself', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      await a.now(() => a.player.playSongs(_App.songs(4)));
      await a.wait(1);
      expect(audio.heard, 'main:s1');
      expect(a.main.position, lessThan(sec(1)));
      expect(a.main.volume, 1);
      await a.wait(8);
      expect(audio.heard, 'main:s1');
      expect(a.main.volume, 1);
      await a.close();
    });

    test('the next song is taken out of the queue: the blend into it ends, the one after it starts plainly', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.blendHalfWay();
      await a.now(() => a.player.removeQueueItemAt(1));
      await a.wait(0.5);
      expect(audio.heard, 'main:s1');
      expect(a.main.volume, 1);
      await a.songEnds();
      await a.wait(1);
      expect(audio.heard, 'main:s3');
      expect(a.main.position, lessThan(sec(1)));
      await a.close();
    });

    test('an earlier load of the second player that fails late leaves the blend alone', () async {
      final a = await _App.start(audio);
      await a.play();
      audio.stall('load', blend: true); // the next song's stream doesn't answer
      await a.songAt(170);
      await a.wait(0.5);
      await a.now(() => a.player.seek(sec(169))); // ends that blend; the next one is set up afresh
      audio.unstall();
      await a.wait(3);
      await a.songAt(170);
      await a.wait(0.5);
      await a.songAt(174);
      await a.wait(3);
      await a.songAt(177);
      expect(audio.heard, 'main:s1 blend:s2');
      audio.answer(); // the first load gives up only now
      await a.wait(0.5);
      await a.songAt(177.5);
      expect(audio.heard, 'main:s1 blend:s2', reason: 'the blend carries on');
      await a.wait(2.5);
      await a.songEnds();
      await a.wait(1);
      expect(audio.heard, 'main:s2');
      await a.close();
    });
  });

  group('the server\'s address changes', () {
    test('and the queue set up again never answers: the player still follows what plays', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.songAt(100);
      audio.stall('seek');
      await a.now(() => a.container.read(_address.notifier).changeTo('http://127.0.0.1:4533'));
      await a.wait(16);
      expect(a.showing, a.main.song, reason: 'what is shown is what plays');
      audio.answer();
      await a.songEnds();
      await a.wait(1);
      expect(a.showing, a.main.song);
      expect(audio.heard, 'main:${a.main.song}');
      await a.close();
    });

    test('no blend is started while the queue is being set up again', () async {
      final a = await _App.start(audio);
      await a.play();
      await a.songAt(100);
      audio.stall('insert');
      await a.now(() => a.container.read(_address.notifier).changeTo('http://127.0.0.1:4533'));
      await a.wait(1);
      await a.songAt(170);
      await a.wait(1);
      await a.songAt(174);
      await a.wait(3);
      expect(a.blend, isNull);
      expect(audio.heard, startsWith('main:'));
      expect(audio.heard, isNot(contains('blend')));
      await a.close();
    });
  });
}
