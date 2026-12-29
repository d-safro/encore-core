// What the player says and does when you use its buttons: the heart, Repeat, Shuffle, the sleep timer, "Clear queue",
// Play with the server away. The real player (playback/handler.dart) on a pretend sound system (fake_audio.dart) and
// pretend time, as in never_two_songs_test.dart; plays are counted on the real clock, so those tests take seconds.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart' show LoopMode;
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_audio.dart';

Duration sec(num s) => Duration(milliseconds: (s * 1000).round());

class _Downloads extends DownloadsNotifier {
  _Downloads(this.ids);
  final List<String> ids;
  @override
  DownloadsState build() => DownloadsState(files: {for (final id in ids) id: '/downloads/$id'});
}

List<Song> songs(int n, {int secs = 180}) =>
    [for (var i = 1; i <= n; i++) Song(id: 's$i', title: 'Song $i', duration: secs)];
const x = Song(id: 'x', title: 'X', duration: 180);

class _App {
  _App._(this.audio);

  /// [serverAway]: from the start. [realReach]: the app finds out itself whether the server is there.
  static Future<_App> start(
    FakeAudio audio, {
    Map<String, dynamic> settings = const {},
    bool serverAway = false,
    bool realReach = false,
    bool offline = false,
    List<String> downloaded = const [],
  }) async {
    final a = _App._(audio)..serverAway = serverAway;
    a._do(() {
      a.container = ProviderContainer(overrides: [
        clientProvider.overrideWith((ref) => SubsonicClient(
          const Credentials('https://music.test', 'me', 'pw'),
          httpClient: MockClient((r) async {
            if (a.serverAway) await Completer<void>().future; // no answer at all
            if (a.answersAfter > 0) await Future<void>.delayed(Duration(seconds: a.answersAfter));
            if (a.refuses) throw http.ClientException('away');
            a.asked.add(r.url);
            return http.Response(jsonEncode({
              'subsonic-response': {
                'status': 'ok',
                if (r.url.path.endsWith('getRandomSongs'))
                  'randomSongs': {'song': [for (var i = 1; i <= 5; i++) {'id': 'auto$i', 'title': 'Auto $i', 'artist': 'A$i'}]},
              },
            }), 200);
          }),
        )),
        if (!realReach) offlineProvider.overrideWithValue(offline),
        connectivityProvider.overrideWith((ref) => Stream.value([ConnectivityResult.wifi])),
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(() => _Downloads(downloaded)),
      ]);
      a.container.read(settingsProvider.notifier).update({
        'crossfade': 0,
        'scrobble': false,
        'autoplay': false,
        'syncPlayQueue': false,
        ...settings,
      });
      a.player = EncoreAudioHandler(a.container);
      playerNotices.stream.listen((m) => a.said.add((a._time.elapsed.inSeconds, m)));
    });
    await a.wait(0.1);
    return a;
  }

  final FakeAudio audio;
  final _time = FakeAsync();
  late final ProviderContainer container;
  late final EncoreAudioHandler player;
  bool serverAway = false, refuses = false;
  int answersAfter = 0; // seconds
  final asked = <Uri>[];
  final said = <(int, String)>[]; // when (seconds), what

  FakePlayer get sound => audio.made.last;
  String get queue => player.songs.map((s) => s.id).join(' ');
  String? get showing => player.mediaItem.value?.id;
  String get heart => player.playbackState.value.controls.firstWhere((c) => c.customAction?.name == 'toggleStar').label;
  AudioServiceRepeatMode get repeat => player.playbackState.value.repeatMode;
  int get plays => asked.where((u) => u.path.endsWith('scrobble') && u.queryParameters['submission'] != 'false').length;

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

  /// Time passes; at no moment are two songs heard.
  Future<void> wait(num seconds, {num step = 0.05}) async {
    await _settle();
    for (var left = sec(seconds); left > Duration.zero; left -= sec(step)) {
      _time.elapse(left < sec(step) ? left : sec(step));
      await _settle();
      expect(audio.heard.split(' ').length, 1, reason: 'one song at a time');
    }
  }

  Future<void> play(List<Song> songs, {int index = 0}) async {
    await now(() => player.playSongs(songs, index: index));
    await wait(0.5);
  }

  /// The song ends and starts again by itself: the same place in the queue, from 0:00, never "ended".
  Future<void> again() async {
    await now(() => sound.at(audio.songLength - sec(0.1)));
    await now(() => sound.at(Duration.zero));
    await wait(0.5);
  }

  Future<void> close() async {
    await wait(30, step: 1);
    container.dispose();
  }
}

/// A queue saved by the app last time, on song [index] at 1:00.
Future<void> saved(List<Song> songs, int index, [Map<String, dynamic> more = const {}]) => prefs.setString(
  'queue',
  jsonEncode({'songs': [for (final s in songs) s.toJson()], 'index': index, 'position': 60000, 'shuffle': 'off', ...more}),
);

void main() {
  late FakeAudio audio;

  // autoplay looks at the liked and the downloaded songs too
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    await databaseFactory.setDatabasesPath((await Directory.systemTemp.createTemp('player')).path);
    libraryDb = await LibraryDb.open(file: 'player.db');
  });

  setUp(() async {
    // no platform underneath: every plugin call is answered "not here" at once
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.defaultBinaryMessenger.allMessagesHandler = (channel, handler, message) async => null;
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = audio = FakeAudio();
  });

  group('the same song again after', () {
    test('"Clear queue": it is shown', () async {
      final a = await _App.start(audio);
      await a.play(songs(3));
      await a.now(() => a.player.clearQueue());
      await a.wait(1);
      expect(a.showing, isNull);
      await a.play(songs(3));
      expect((audio.heard, a.showing), ('main:s1', 's1'));
      await a.close();
    });

    test('a radio station: it is shown, not the station', () async {
      final a = await _App.start(audio);
      await a.play(songs(3));
      await a.now(() => a.player.playRadio(const InternetRadio('r', 'FM', 'http://fm.test/live', '')));
      await a.wait(1);
      expect(a.showing, 'radio-r');
      await a.play(songs(3));
      expect((audio.heard, a.showing), ('main:s1', 's1'));
      await a.close();
    });
  });

  group('the notification\'s heart', () {
    test('changes as you like the song there, and a second tap takes it back', () async {
      final a = await _App.start(audio);
      await a.play(songs(3));
      expect(a.heart, 'Like');
      await a.now(() => a.player.customAction('toggleStar'));
      expect(a.heart, 'Unlike');
      await a.now(() => a.player.customAction('toggleStar'));
      expect((a.heart, a.player.currentSong!.starred), ('Like', false));
      await a.close();
    });

    test('changes as you like the song in the app', () async {
      final a = await _App.start(audio);
      await a.play(songs(3));
      await a.now(() => a.player.updateSong(a.player.currentSong!.copyWith(starred: true)));
      expect(a.heart, 'Unlike');
      await a.close();
    });

    test('and the skip buttons are the next item\'s as soon as it starts', () async {
      final a = await _App.start(audio, settings: {'skipButtons': 'spoken'});
      List<String> buttons() => [for (final c in a.player.playbackState.value.controls) c.label];
      await a.play([songs(1).first, const Song(id: 'pe-1', title: 'Episode', duration: 180)]);
      await a.now(() => a.sound.next());
      final now = buttons();
      await a.now(() => a.sound.at(sec(10))); // the player says something: they're right by then
      expect(now, buttons());
      await a.close();
    });
  });

  group('Repeat', () {
    // as the player screen works out what the next press does
    Future<void> press(_App a) => a.now(() => a.player.setRepeatMode(switch (a.repeat) {
      AudioServiceRepeatMode.none => AudioServiceRepeatMode.all,
      AudioServiceRepeatMode.all => AudioServiceRepeatMode.one,
      _ => AudioServiceRepeatMode.none,
    }));

    test('changes at the first press, and the second one gets to "repeat one"', () async {
      final a = await _App.start(audio);
      await a.play(songs(3));
      await press(a);
      expect(a.repeat, AudioServiceRepeatMode.all);
      await press(a);
      expect((a.repeat, a.player.player.loopMode), (AudioServiceRepeatMode.one, LoopMode.one));
      await press(a);
      expect((a.repeat, a.player.player.loopMode), (AudioServiceRepeatMode.none, LoopMode.off));
      await a.close();
    });
  });

  group('Shuffle off again, with songs you added', () {
    Future<void> shuffle(_App a, ShuffleKind kind) => a.now(() => a.player.setShuffleKind(kind));

    test('while one of them plays: the album goes on after it', () async {
      final a = await _App.start(audio);
      await a.play(songs(8), index: 2);
      await shuffle(a, ShuffleKind.on);
      await a.now(() => a.player.playNext([x]));
      await a.now(() => a.player.playNext([x])); // asked for twice: it's there once
      await a.now(() => a.sound.next());
      expect(a.showing, 'x');
      await shuffle(a, ShuffleKind.off);
      expect(a.queue, 's1 s2 s3 x s4 s5 s6 s7 s8');
      expect((a.sound.songs.join(' '), a.sound.song), (a.queue, 'x'));
      await a.close();
    });

    test('played already: they stay where they were, not at the end again', () async {
      final a = await _App.start(audio);
      await a.play(songs(8), index: 2);
      await shuffle(a, ShuffleKind.on);
      await a.now(() => a.player.playNext([x]));
      await a.now(() => a.sound.next());
      await a.now(() => a.sound.next());
      final on = a.showing;
      await shuffle(a, ShuffleKind.off);
      expect((a.queue, a.showing), ('s1 s2 s3 x s4 s5 s6 s7 s8', on));
      await a.close();
    });

    test('carried over into a shuffled album: it goes on after them too', () async {
      final a = await _App.start(audio);
      await a.play([const Song(id: 'z', title: 'Z', duration: 180)]);
      await a.now(() => a.player.addLast([x]));
      await a.now(() => a.player.playSongs(songs(8), shuffle: true));
      await a.wait(0.5);
      final first = a.showing!;
      await a.now(() => a.sound.next());
      expect(a.showing, 'x');
      await shuffle(a, ShuffleKind.off);
      expect(a.queue, songs(8).map((s) => s.id == first ? '$first x' : s.id).join(' '));
      await a.close();
    });
  });

  group('a queue that couldn\'t load at the start (the server away), held at s3, 1:00', () {
    for (final to in [ShuffleKind.on, ShuffleKind.smart, ShuffleKind.off]) {
      test('shuffle ${to.name}: still that song, and Play goes on with it', () async {
        final list = songs(40);
        // (switched off: a shuffled queue)
        await saved(list, 2, to == ShuffleKind.off
            ? {'shuffle': 'on', 'original': [for (final s in list.reversed) s.id]}
            : const {});
        audio.loadsFailAfter = Duration.zero;
        final a = await _App.start(audio, serverAway: true);
        await a.wait(8);
        await a.now(() => a.player.setShuffleKind(to));
        await a.wait(1);
        expect((a.player.currentSong!.id, a.player.shuffleKind), ('s3', to));
        expect(a.queue, isNot(list.map((s) => s.id).join(' ')), reason: 'the rest is in another order');
        expect(a.queue.split(' ').toSet().length, 40);
        // the server is back
        a.serverAway = false;
        audio.loadsFailAfter = null;
        await a.now(() => a.player.play());
        await a.wait(1);
        expect((audio.heard, a.showing, audio.main.song), ('main:s3', 's3', 's3'));
        expect(audio.main.position, const Duration(minutes: 1));
        expect(audio.main.songs.join(' '), a.queue);
        await a.close();
      });
    }

    test('known to be offline: shuffle really shuffles', () async {
      await saved(songs(40), 2);
      final a = await _App.start(audio, offline: true);
      await a.wait(1);
      await a.now(() => a.player.setShuffleKind(ShuffleKind.on));
      expect(a.player.currentSong!.id, 's3');
      expect(a.queue, isNot(songs(40).map((s) => s.id).join(' ')));
      await a.close();
    });

    test('smart shuffle back to plain: its picks go, the song stays', () async {
      await saved(songs(6), 2, {'shuffle': 'smart', 'suggested': ['s2', 's5'], 'original': ['s6', 's4', 's3', 's1']});
      final a = await _App.start(audio, offline: true);
      await a.wait(1);
      await a.now(() => a.player.setShuffleKind(ShuffleKind.on));
      expect((a.queue, a.player.currentSong!.id), ('s1 s3 s4 s6', 's3'));
      await a.close();
    });

    test('shuffle on while it still loads: what plays is what is shown', () async {
      await saved(songs(40), 2);
      audio.stall('load');
      final a = await _App.start(audio);
      await a.wait(3);
      await a.now(() => a.player.setShuffleKind(ShuffleKind.on));
      await a.now(() => a.player.playNext([x]));
      await a.now(audio.answer);
      await a.wait(1);
      await a.now(() => a.player.play());
      await a.wait(1);
      expect((audio.heard, a.showing), ('main:s3', 's3'));
      expect(audio.main.position, const Duration(minutes: 1));
      expect(audio.main.songs.join(' '), a.queue);
      expect(a.queue, isNot(songs(40).map((s) => s.id).join(' ')));
      await a.close();
    });
  });

  group('"End of this song"', () {
    Future<void> asleep(_App a) async {
      expect((audio.heard, a.player.player.playing), ('', false));
      expect(a.player.currentExtras.sleepAfterTrack, isFalse);
      await a.close();
    }

    test('with Repeat one: the music stops as the song would start again', () async {
      final a = await _App.start(audio);
      await a.play(songs(3));
      await a.now(() => a.player.setRepeatMode(AudioServiceRepeatMode.one));
      await a.again();
      expect(audio.heard, 'main:s1', reason: 'only repeating so far');
      a.player.setSleepTimer(null, afterTrack: true);
      await a.now(() => a.sound.at(sec(100)));
      await a.now(() => a.player.seek(Duration.zero));
      await a.wait(1);
      expect(audio.heard, 'main:s1', reason: 'you went back to its start yourself');
      await a.again();
      await asleep(a);
    });

    test('with Repeat all and one song', () async {
      final a = await _App.start(audio);
      await a.play(songs(1));
      await a.now(() => a.player.setRepeatMode(AudioServiceRepeatMode.all));
      a.player.setSleepTimer(null, afterTrack: true);
      await a.again();
      await asleep(a);
    });

    test('with Repeat all, on the last song', () async {
      final a = await _App.start(audio);
      await a.play(songs(3), index: 2);
      await a.now(() => a.player.setRepeatMode(AudioServiceRepeatMode.all));
      a.player.setSleepTimer(null, afterTrack: true);
      await a.now(() {
        a.sound.index = 0;
        a.sound.at(Duration.zero);
      });
      await a.wait(0.5);
      expect(a.showing, 's1');
      await asleep(a);
    });

    // autoplay's songs couldn't be got when the last song started; [comesBack]: they can be at its end, or only later
    for (final late in [false, true]) {
      test('on the last song: autoplay doesn\'t start the music again${late ? ' when its songs come late' : ''}', () async {
        final a = await _App.start(audio, settings: {'autoplay': true});
        late ? a.answersAfter = 5 : a.refuses = true;
        await a.play(songs(1));
        await a.wait(2);
        a.player.setSleepTimer(null, afterTrack: true);
        a.refuses = false;
        await a.now(() => a.sound.ended());
        await a.wait(20);
        expect(a.queue, late ? startsWith('s1 auto') : 's1');
        expect((audio.heard, a.player.player.playing), ('', false));
        // in the morning Play plays, and autoplay is there again
        await a.now(() => a.player.play());
        await a.wait(20);
        expect(a.sound.heard, isTrue);
        expect(a.sound.song, late ? startsWith('auto') : 's1');
        expect(a.queue, startsWith('s1 auto'));
        await a.close();
      });
    }

    test('not chosen: autoplay goes on after the last song', () async {
      final a = await _App.start(audio, settings: {'autoplay': true});
      a.refuses = true;
      await a.play(songs(1));
      await a.wait(2);
      a.refuses = false;
      await a.now(() => a.sound.ended());
      await a.wait(5);
      expect(a.sound.heard, isTrue);
      expect(a.sound.song, startsWith('auto'));
      await a.close();
    });

    test('when the queue has the same song twice in a row', () async {
      final a = await _App.start(audio);
      await a.play([songs(1).first, ...songs(2)]);
      a.player.setSleepTimer(null, afterTrack: true);
      await a.now(() => a.sound.at(sec(179)));
      await a.now(() => a.sound.next());
      await a.wait(0.5);
      await asleep(a);
    });
  });

  // (2-second songs: a play counts after half of one)
  group('plays are counted', () {
    Future<_App> start() {
      audio.songLength = sec(2);
      return _App.start(audio, settings: {'scrobble': true});
    }

    /// The playing song is heard for over a second (of the real clock, which the listening time is taken from).
    Future<void> hear(_App a) async {
      await a.wait(0.2);
      await Future<void>.delayed(sec(1.1));
      await a.wait(0.2);
    }

    test('each time round with Repeat one', () async {
      final a = await start();
      await a.play(songs(2, secs: 2));
      await a.now(() => a.player.setRepeatMode(AudioServiceRepeatMode.one));
      for (var n = 1; n <= 3; n++) {
        await hear(a);
        expect(a.plays, n);
        await hear(a);
        expect(a.plays, n, reason: 'once each time');
        await a.again();
      }
      expect(jsonDecode(prefs.getString('skipStats')!), containsPair('s1', isNotNull));
      await a.close();
    });

    test('when you play the same song again from its list', () async {
      final a = await start();
      await a.play(songs(2, secs: 2));
      await hear(a);
      await a.play(songs(2, secs: 2));
      await hear(a);
      expect(a.plays, 2);
      await a.close();
    });
  });

  group('the server stops answering, and the app hasn\'t noticed yet', () {
    Future<_App> gone({List<String> downloaded = const []}) async {
      final a = await _App.start(audio, realReach: true, downloaded: downloaded);
      await a.wait(5);
      await a.play(songs(2));
      expect(audio.heard, 'main:s1');
      a.serverAway = true;
      return a;
    }

    Future<void> tap(_App a) => a.now(() => a.player.playSongs([for (var i = 1; i <= 12; i++) Song(id: 'n$i', title: 'New $i')]));
    int loads() => audio.made.expand((p) => p.asked).where((e) => e.startsWith('load n1 ')).length;
    const away = "Can't reach your server, and none of these songs are downloaded";

    test('a queue you start says so within half a minute, however long a song takes to fail', () async {
      final a = await gone();
      audio.loadsFailAfter = sec(35); // as the phone's player: four tries of 8 s
      final from = a._time.elapsed.inSeconds;
      await tap(a);
      await a.wait(30, step: 0.25);
      expect(a.said.map((e) => e.$2), [away]);
      expect(a.said.single.$1 - from, lessThan(25));
      expect((audio.heard, a.player.player.playing), ('', false), reason: 'nothing claims to be playing');
      await a.wait(60, step: 0.25);
      expect((loads(), a.said.length), (1, 1), reason: 'the other songs aren\'t tried one after another');
      // back again: Play plays the song you picked
      a.serverAway = false;
      audio.loadsFailAfter = null;
      await a.wait(30, step: 0.25);
      await a.now(() => a.player.play());
      await a.wait(1);
      expect((audio.heard, a.showing), ('main:n1', 'n1'));
      await a.close();
    });

    test('a downloaded song further on plays instead', () async {
      final a = await gone(downloaded: ['n4']);
      audio.loadsFailAfter = sec(35);
      await tap(a);
      await a.wait(30, step: 0.25);
      expect((audio.heard, a.showing), ('main:n4', 'n4'));
      expect(a.said.map((e) => e.$2), ['Couldn\'t play "New 1", skipped it']);
      await a.wait(60, step: 0.25); // the load given up on fails by now
      expect((audio.heard, a.showing), ('main:n4', 'n4'));
      await a.close();
    });

    test('and at once when each fails at once', () async {
      final a = await gone();
      audio.loadsFailAfter = sec(3);
      await tap(a);
      await a.wait(12, step: 0.25);
      expect(a.said.map((e) => e.$2), [away]);
      expect(loads(), 1);
      await a.close();
    });

    test('something else picked meanwhile plays, and the first one says no more', () async {
      final a = await gone();
      audio.loadsFailAfter = sec(3);
      await tap(a);
      await a.wait(4, step: 0.25); // it failed, and the server is being asked
      a.serverAway = false;
      audio.loadsFailAfter = null;
      await a.play(songs(3));
      await a.wait(20, step: 0.25);
      expect((audio.heard, a.showing), ('main:s1', 's1'));
      expect(a.said, isEmpty);
      await a.close();
    });

    test('the server is there and the songs are broken: the first one that plays does', () async {
      final a = await _App.start(audio, realReach: true);
      audio.broken.addAll(['s1', 's2']);
      await a.play(songs(4));
      expect((audio.heard, a.showing), ('main:s3', 's3'));
      expect(a.said.map((e) => e.$2), ['Couldn\'t play "Song 1", skipped it']);
      await a.close();
    });
  });

  group('the server is there, but its songs don\'t come (its music drive hangs)', () {
    test('a queue you start says so after two of them, none asked for once more as MP3', () async {
      final a = await _App.start(audio, realReach: true);
      audio.loadsFailAfter = sec(30);
      final from = a._time.elapsed.inSeconds;
      await a.now(() => a.player.playSongs(songs(12)));
      await a.wait(200, step: 0.5);
      expect(a.said.map((e) => e.$2), ["Couldn't play these songs right now"]);
      expect(a.said.single.$1 - from, lessThan(70));
      expect(audio.addresses.where((u) => u.queryParameters.containsKey('format')), isEmpty);
      await a.close();
    });

    test('and so does the queue that\'s playing', () async {
      final a = await _App.start(audio, realReach: true);
      await a.play(songs(12));
      audio.loadsFailAfter = sec(30);
      await a.now(() => audio.main.next());
      await a.now(() => audio.main.buffering(true));
      await a.wait(30, step: 0.5);
      expect(a.showing, 's2');
      await a.now(() => audio.main.fail());
      await a.wait(35, step: 0.5);
      expect(a.said.map((e) => e.$2), ['Couldn\'t play "Song 2", skipped it', "Couldn't play these songs right now"]);
      expect(a.player.player.playing, isFalse);
      expect(audio.addresses.where((u) => u.queryParameters.containsKey('format')), isEmpty);
      await a.close();
    });
  });

  group('an episode is opened at your place', () {
    const episode = PodcastEpisode(id: 'pe-1', title: 'Episode', duration: 3600, position: 600000);
    setUp(() => audio.songLength = const Duration(hours: 1));

    test('also while something else plays: never from its start first', () async {
      final a = await _App.start(audio);
      await a.play(songs(2));
      a.sound.asked.clear();
      await a.now(() => a.player.playEpisode(episode));
      await a.wait(0.5);
      expect((a.sound.heard, a.sound.song), (true, 'pe-1'));
      expect(a.sound.position, const Duration(minutes: 10));
      expect(a.sound.asked.where((e) => e.startsWith('seek')), isEmpty, reason: 'no jump: it was loaded there');
      await a.close();
    });

    test('and it\'s kept when it can\'t be loaded, for the next Play', () async {
      final a = await _App.start(audio);
      audio.loadsFailAfter = sec(1);
      await a.now(() => a.player.playEpisode(episode));
      await a.wait(3);
      audio.loadsFailAfter = null;
      await a.now(() => a.player.play());
      await a.wait(0.5);
      expect((a.sound.heard, a.sound.position), (true, const Duration(minutes: 10)));
      await a.close();
    });

    test('a place is only for the song it belongs to', () async {
      final a = await _App.start(audio, settings: {'autoGetSongs': false});
      const lookup = Song(id: 'ml-1', title: 'Not here', duration: 180, lookup: LookupState.available);
      await a.now(() => a.player.playSongs([lookup, ...songs(2)], position: const Duration(minutes: 1)));
      await a.wait(0.5);
      expect((audio.heard, a.sound.position), ('main:s1', Duration.zero));
      await a.close();
    });
  });

  group('after a restart', () {
    test('Repeat is as you left it', () async {
      final a = await _App.start(audio);
      await a.play(songs(3));
      for (final (mode, loop) in [
        (AudioServiceRepeatMode.all, LoopMode.all),
        (AudioServiceRepeatMode.one, LoopMode.one),
        (AudioServiceRepeatMode.none, LoopMode.off),
      ]) {
        await a.now(() => a.player.setRepeatMode(mode));
        await a.wait(6); // saved by itself
        final b = await _App.start(audio);
        await b.wait(1);
        expect((b.repeat, b.player.player.loopMode, b.queue), (mode, loop, 's1 s2 s3'));
        await b.close();
      }
      await a.close();
    });

    test('a queue saved by an older version comes back, with Repeat off', () async {
      await saved(songs(3), 1);
      final a = await _App.start(audio);
      await a.wait(1);
      expect((a.queue, a.player.currentSong!.id, a.repeat), ('s1 s2 s3', 's2', AudioServiceRepeatMode.none));
      await a.close();
    });
  });

  test('Autoplay switched off takes its songs out of the queue, and switched on brings some', () async {
    final a = await _App.start(audio, settings: {'autoplay': true})..answersAfter = 1;
    await a.play(songs(1));
    await a.wait(5);
    expect(a.queue, startsWith('s1 auto'));
    await a.now(() => a.container.read(settingsProvider.notifier).update({'autoplay': false}));
    await a.wait(1);
    expect(a.queue, 's1');
    expect(a.sound.songs, ['s1']);
    await a.now(() => a.container.read(settingsProvider.notifier).update({'autoplay': true}));
    await a.wait(15);
    expect(a.queue, startsWith('s1 auto'));
    expect(a.sound.heard, isTrue);
    await a.close();
  });

  for (final secs in [0, 2]) {
    test('autoplay\'s songs come while the first song is loading${secs > 0 ? ', and it has to be loaded again' : ''}', () async {
      final a = await _App.start(audio, settings: {'autoplay': true});
      if (secs > 0) audio.loadsFailAfter = sec(secs); // the first try: then it's asked for as MP3
      await a.now(() => a.player.playSongs(songs(1)));
      await a.wait(1);
      audio.loadsFailAfter = null;
      await a.wait(10);
      expect(a.queue.split(' '), hasLength(6));
      expect(a.sound.songs.join(' '), a.queue, reason: 'the player holds what the queue shows');
      expect(a.sound.heard, isTrue);
      await a.close();
    });
  }

  group('a song in a format this device can\'t play', () {
    test('picked: it plays, converted by the server', () async {
      final a = await _App.start(audio);
      audio.needConverting.add('s2');
      await a.play(songs(3), index: 1);
      await a.wait(1);
      expect((audio.heard, a.showing), ('main:s2', 's2'));
      expect(audio.addresses[1].queryParameters, allOf(containsPair('format', 'mp3'), containsPair('maxBitRate', '320')));
      expect(audio.addresses[0].queryParameters, isNot(contains('format')), reason: 'the others as they are');
      expect(a.said, isEmpty);
      await a.close();
    });

    test('reached by the queue: the same', () async {
      final a = await _App.start(audio);
      audio.needConverting.addAll(['s2', 's3']);
      await a.play(songs(4));
      for (final id in ['s2', 's3', 's4']) {
        await a.now(() => audio.main.next());
        await a.wait(1);
        expect((audio.heard, a.showing), ('main:$id', id));
      }
      expect(a.said, isEmpty);
      await a.close();
    });

    test('that can\'t be played converted either: skipped, and it\'s said', () async {
      final a = await _App.start(audio);
      audio.needConverting.add('s2');
      audio.broken.add('s2');
      await a.play(songs(4));
      await a.now(() => audio.main.next());
      await a.wait(1);
      expect((audio.heard, a.showing), ('main:s3', 's3'));
      expect(a.said.map((e) => e.$2), ['Couldn\'t play "Song 2", skipped it']);
      await a.close();
    });
  });
}
