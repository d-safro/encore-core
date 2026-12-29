// A song that can't be played (its file is gone, the server or the network is away): the player says so and goes
// on with the next one, on the phone and in the browser as on the computer, but never through the whole queue,
// and never with two songs at once. The real player (playback/handler.dart) on a pretend sound system and
// pretend time, as in never_two_songs_test.dart. test/phone runs these as the phone too.
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/audiobooks.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart' show UriAudioSource;
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_audio.dart';

class _Downloads extends DownloadsNotifier {
  _Downloads(this.ids);
  final List<String> ids;
  @override
  DownloadsState build() => DownloadsState(files: {for (final id in ids) id: '/downloads/$id'});
  void add(String id) => state = DownloadsState(files: {...state.files, id: '/downloads/$id'});
}

class _App {
  _App(this.audio, {List<String> downloaded = const [], int crossfade = 0}) {
    _do(() {
      container = ProviderContainer(overrides: [
        clientProvider.overrideWith((ref) => SubsonicClient(
          const Credentials('https://music.test', 'me', 'pw'),
          httpClient: MockClient((r) async {
            await Future<void>.delayed(Duration(seconds: answersAfter));
            if (serverAway) throw http.ClientException('no answer');
            return http.Response(jsonEncode({'subsonic-response': {'status': 'ok'}}), 200);
          }),
        )),
        offlineProvider.overrideWithValue(false), // the app hasn't noticed yet
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(() => _Downloads(downloaded)),
      ]);
      container.read(settingsProvider.notifier).update({
        'crossfade': crossfade,
        'scrobble': false,
        'autoplay': false,
        'syncPlayQueue': false,
      });
      player = EncoreAudioHandler(container);
      playerNotices.stream.listen(notices.add);
      player.playbackState.listen((s) => states.add((s.playing, s.processingState)));
    });
  }

  final FakeAudio audio;
  final _time = FakeAsync();
  late final ProviderContainer container;
  late final EncoreAudioHandler player;
  final notices = <String>[];
  final states = <(bool, AudioProcessingState)>[];
  bool serverAway = false;
  int answersAfter = 0; // seconds

  String? get showing => player.mediaItem.value?.id;
  bool get playing => player.playbackState.value.playing;

  void _do(void Function() what) => _time.run((_) => what());

  Future<void> _settle() async {
    for (var quiet = 0; quiet < 2;) {
      _time.flushMicrotasks();
      await Future<void>.delayed(Duration.zero); // a real turn of the event loop
      quiet = _time.microtaskCount == 0 ? quiet + 1 : 0;
    }
  }

  Future<void> now(void Function() what) async {
    _do(what);
    await _settle();
  }

  /// Time passes; at no moment are two songs heard.
  Future<void> wait(int seconds) async {
    await _settle();
    for (var i = 0; i < seconds * 20; i++) {
      _time.elapse(const Duration(milliseconds: 50));
      await _settle();
      expect(audio.heard.split(' ').length, 1, reason: 'one song at a time');
    }
  }

  /// A queue of [count] 3-minute songs s1, s2, … playing its second one.
  Future<void> playSecond({int count = 8}) async {
    await now(() => player.playSongs([for (var i = 1; i <= count; i++) Song(id: 's$i', title: 'Song $i', duration: 180)]));
    await wait(1);
    await now(() => audio.main.next());
    await wait(1);
    expect(audio.heard, 'main:s2');
    states.clear();
  }

  Future<void> close() async {
    await wait(30);
    container.dispose();
  }
}

/// Audiobookshelf 3 with a book of three 3-minute files: they're at addresses in the listening session.
class _Books {
  final sessions = <String>{};
  int opened = 0, answersAfter = 0; // seconds
  late final client = MockClient((r) async {
    await Future<void>.delayed(Duration(seconds: answersAfter));
    final p = r.url.pathSegments;
    if (p.last == 'play') {
      sessions.add('s${++opened}');
      return http.Response(jsonEncode({
        'id': 's$opened',
        'currentTime': 230,
        'audioTracks': [
          for (var i = 1; i <= 3; i++) {'index': i, 'startOffset': (i - 1) * 180, 'duration': 180, 'contentUrl': '/api/items/b1/file/$i'},
        ],
      }), 200);
    }
    return http.Response('', sessions.contains(p[2]) ? 200 : 404); // /api/session/<id>/sync or close
  });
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

  test('a song in the queue fails: the next one plays, and the message says which was skipped', () async {
    final a = _App(audio);
    await a.playSecond();
    audio.broken.add('s2'); // (nor when it's asked for converted)
    await a.now(() => audio.main.fail());
    await a.wait(2);
    expect(audio.heard, 'main:s3');
    expect(a.showing, 's3');
    expect(a.notices, ['Couldn\'t play "Song 2", skipped it']);
    // Android ends the notification and the background playback at "idle": it never hears of it meanwhile
    expect(a.states, isNot(contains((true, AudioProcessingState.idle))));
    await a.close();
  });

  test('two bad songs after each other: both are skipped', () async {
    final a = _App(audio);
    audio.broken.addAll(['s3', 's4']);
    await a.playSecond();
    await a.now(() => audio.main.next());
    await a.wait(3);
    expect(audio.heard, 'main:s5');
    expect(a.notices, ['Couldn\'t play "Song 3", skipped it', 'Couldn\'t play "Song 4", skipped it']);
    await a.close();
  });

  test('the last song fails: it stops there, and nothing claims to be playing', () async {
    final a = _App(audio);
    await a.playSecond(count: 2);
    audio.broken.add('s2'); // (nor when it's asked for converted)
    await a.now(() => audio.main.fail());
    await a.wait(2);
    expect(audio.heard, '');
    expect(a.playing, isFalse);
    expect(a.notices, ['Couldn\'t play "Song 2", skipped it']);
    await a.close();
  });

  test('the server went away: it stops at that song and place, and Play goes on from there', () async {
    final a = _App(audio);
    await a.playSecond();
    await a.now(() => audio.main.at(const Duration(seconds: 90)));
    a.serverAway = true;
    audio.broken.addAll([for (var i = 1; i <= 8; i++) 's$i']);
    await a.now(() => audio.main.fail());
    await a.wait(20);
    expect(audio.heard, '');
    expect(a.showing, 's2', reason: 'not through the queue');
    expect(a.playing, isFalse);
    expect(a.notices, ["Can't reach your server, and nothing else in the queue is downloaded"]);
    // still away: Play tries that song again and says the same
    await a.now(() => a.player.play());
    await a.wait(20);
    expect(a.showing, 's2');
    expect(a.playing, isFalse);
    // back again
    a.serverAway = false;
    audio.broken.clear();
    await a.now(() => a.player.play());
    await a.wait(2);
    expect(audio.heard, 'main:s2');
    expect(audio.main.position.inSeconds, inInclusiveRange(89, 95));
    await a.close();
  });

  test('the connection is lost for a moment: the song goes on where it was', () async {
    final a = _App(audio);
    await a.playSecond();
    await a.now(() => audio.main.at(const Duration(seconds: 90)));
    a.serverAway = true;
    await a.now(() => audio.main.fail());
    await a.wait(1);
    a.serverAway = false;
    await a.wait(4);
    expect(audio.heard, 'main:s2');
    expect(audio.main.position.inSeconds, inInclusiveRange(89, 95));
    expect(a.notices, isEmpty);
    await a.close();
  });

  test('the server went away: the next downloaded song plays', () async {
    final a = _App(audio, downloaded: ['s5']);
    await a.playSecond();
    a.serverAway = true;
    audio.broken.addAll(['s2', 's3', 's4', 's6', 's7', 's8']);
    await a.now(() => audio.main.fail());
    await a.wait(20);
    expect(audio.heard, 'main:s5');
    expect(a.notices, isEmpty);
    await a.close();
  });

  test('the server answers but no song plays (its music drive is gone): it gives up after a few', () async {
    final a = _App(audio);
    await a.playSecond(count: 40);
    audio.broken.addAll([for (var i = 1; i <= 40; i++) 's$i']);
    await a.now(() => audio.main.fail());
    await a.wait(20);
    expect(audio.heard, '');
    expect(a.playing, isFalse);
    expect(a.player.currentSong!.id, 's7');
    expect(a.notices.last, "Couldn't play these songs right now");
    expect(a.notices, hasLength(6));
    await a.close();
  });

  test('paused when it fails: it stays at that song', () async {
    final a = _App(audio);
    await a.playSecond();
    await a.now(() => a.player.pause());
    await a.now(() => audio.main.fail());
    await a.wait(5);
    expect(a.showing, 's2');
    expect(audio.heard, '');
    expect(a.notices, isEmpty);
    await a.close();
  });

  test('another song is picked while the server is being asked: that one plays on', () async {
    final a = _App(audio);
    await a.playSecond();
    a.answersAfter = 2;
    await a.now(() => audio.main.fail());
    await a.wait(1);
    await a.now(() => a.player.skipToQueueItem(5));
    await a.wait(4);
    expect(audio.heard, 'main:s6');
    expect(a.showing, 's6');
    await a.close();
  });

  test('a file of an audiobook fails: the book stops there instead of skipping a chapter', () async {
    final a = _App(audio);
    await a.now(() => a.player.playSongs([
      for (var i = 0; i < 3; i++) Song(id: 'ab-b1-$i', title: 'Dune (${i + 1}/3)', duration: 180),
    ]));
    await a.wait(1);
    await a.now(() => audio.main.fail());
    await a.wait(3);
    expect(a.showing, 'ab-b1-0');
    expect(a.playing, isFalse);
    expect(a.notices, ['Couldn\'t play "Dune (1/3)"']);
    await a.close();
  });

  group('a file of an audiobook fails because Audiobookshelf no longer has its session:', () {
    late _Books books;
    late _App a;
    setUp(() async {
      books = _Books();
      final was = absClientFor;
      absClientFor = (x) => AbsClient(x, client: books.client);
      addTearDown(() => absClientFor = was);
      a = _App(audio);
      // its second file of three, at 0:50
      await a.now(() => listen(
        const AbsAccount('https://books.test', 'jwt', user: 'me', refresh: 'r'),
        const Book(id: 'b1', title: 'Dune', duration: 540, position: 230),
        play: (songs, i, at) async {
          await a.player.playSongs(songs, index: i);
          await a.player.seek(at);
        },
      ));
      await a.wait(2);
      expect(a.showing, 'ab-b1-1');
      expect(audio.heard, 'main:2');
      expect(audio.addresses[1].path, '/public/session/s1/track/2');
      a.states.clear();
      books.sessions.clear();
    });
    tearDown(() async {
      a._do(stopListening);
      await a.close();
    });

    test('it goes on from a new session, where it was', () async {
      await a.now(() => audio.main.at(const Duration(seconds: 90)));
      await a.now(() => audio.main.fail());
      await a.wait(5);
      expect(audio.heard, 'main:2');
      expect(a.showing, 'ab-b1-1');
      expect(audio.main.songs, ['1', '2', '3']);
      expect(
        [for (final s in a.player.player.audioSources) (s as UriAudioSource).uri.path],
        [for (var i = 1; i <= 3; i++) '/public/session/s2/track/$i'],
      );
      expect(audio.main.position.inSeconds, inInclusiveRange(89, 96));
      expect(a.notices, isEmpty);
      expect(a.states, isNot(contains((true, AudioProcessingState.idle))));
    });

    test('and when the file is what is wrong, it stops there and says so', () async {
      audio.broken.add('2');
      await a.now(() => audio.main.fail());
      await a.wait(5);
      expect(a.showing, 'ab-b1-1');
      expect(a.playing, isFalse);
      expect(a.notices, ['Couldn\'t play "Dune (2/3)"']);
      expect(books.opened, 2);
    });

    test('paused while Audiobookshelf is being asked: it stays paused, and Play goes on in the new session', () async {
      books.answersAfter = 2;
      await a.now(() => audio.main.at(const Duration(seconds: 90)));
      await a.now(() => audio.main.fail());
      await a.wait(1);
      await a.now(() => a.player.pause());
      await a.wait(10);
      expect(audio.heard, '');
      expect(a.playing, isFalse);
      expect(a.notices, isEmpty);
      await a.now(() => a.player.play());
      await a.wait(2);
      expect(audio.heard, 'main:2');
      expect(audio.addresses[1].path, '/public/session/s2/track/2');
      expect(audio.main.position.inSeconds, inInclusiveRange(89, 95));
    });

    test('music is played while Audiobookshelf is being asked: that plays on, undisturbed', () async {
      books.answersAfter = 2;
      await a.now(() => audio.main.fail());
      await a.wait(1);
      await a.playSecond();
      final asked = audio.main.asked.length;
      await a.wait(12);
      expect(audio.heard, 'main:s2');
      expect(a.showing, 's2');
      expect(a.notices, isEmpty);
      expect(audio.main.asked.skip(asked), isEmpty);
    });
  });

  test('songs before it are taken out of the queue while the server is being asked: the right one plays next', () async {
    final a = _App(audio);
    await a.playSecond();
    a.answersAfter = 2;
    audio.broken.add('s2'); // (nor when it's asked for converted)
    await a.now(() => audio.main.fail());
    await a.wait(1);
    await a.now(() => a.player.removeQueueItemAt(0));
    await a.wait(4);
    expect(audio.heard, 'main:s3');
    expect(a.showing, 's3');
    await a.close();
  });

  test('the failing song is taken out of the queue meanwhile: the one after it plays', () async {
    final a = _App(audio);
    await a.playSecond();
    a.answersAfter = 2;
    await a.now(() => audio.main.fail());
    await a.wait(1);
    await a.now(() => a.player.removeQueueItemAt(1));
    await a.wait(4);
    expect(audio.heard, 'main:s3');
    expect(a.showing, 's3');
    await a.close();
  });

  test('its download was finished meanwhile: it plays from there', () async {
    final a = _App(audio);
    await a.playSecond();
    a.serverAway = true;
    await a.now(() => (a.container.read(downloadsProvider.notifier) as _Downloads).add('s2'));
    await a.now(() => audio.main.fail());
    await a.wait(2);
    expect(audio.heard, 'main:s2');
    expect(audio.addresses[1], Uri.parse('file:///downloads/s2'));
    expect(a.notices, isEmpty);
    await a.close();
  });

  test('an internet radio station stops answering: it says so and stops', () async {
    final a = _App(audio);
    await a.now(() => a.player.playRadio(const InternetRadio('r1', 'Jazz', 'https://radio.test/jazz', '')));
    await a.wait(1);
    expect(audio.heard, 'blend:jazz'); // (a player holding one song)
    await a.now(() => audio.blend!.fail());
    await a.wait(3);
    expect(a.playing, isFalse);
    expect(a.notices, ["Jazz isn't answering right now"]);
    await a.close();
  });

  test('a song fails in the middle of its crossfade: the next one carries on alone', () async {
    final a = _App(audio, crossfade: 6);
    await a.playSecond();
    await a.now(() => audio.main.at(const Duration(seconds: 170)));
    await a.wait(1);
    await a.now(() => audio.main.at(const Duration(seconds: 174)));
    for (var i = 0; i < 60; i++) {
      await a.now(() => a._time.elapse(const Duration(milliseconds: 50)));
    }
    expect(audio.heard, 'main:s2 blend:s3');
    await a.now(() => audio.main.fail());
    await a.wait(12);
    expect(audio.heard, 'main:s3');
    expect(audio.blend, isNull);
    expect(audio.main.volume, 1);
    await a.close();
  });
}
