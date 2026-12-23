// Next in queue: the songs you add yourself (Add to queue, Play next) wait right after the playing song, ahead of
// the rest of the album or playlist, like Spotify's queue. Each new one goes after the ones you added before it;
// Play next goes to the top of them. These tests run the real player (playback/handler.dart) on a pretend sound
// system (fake_audio.dart) and check the order the songs will play in, in the app and in the player itself.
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

Song song(String id) => Song(id: id, title: 'Song $id', duration: 180);
List<Song> album(String prefix, int n) => [for (var i = 1; i <= n; i++) song('$prefix$i')];

/// The app with its player, on pretend time (as in never_two_songs_test.dart).
class _App {
  _App._(this.audio);

  static Future<_App> start(FakeAudio audio) async {
    final a = _App._(audio);
    a._do(() {
      a.container = ProviderContainer(overrides: [
        clientProvider.overrideWith((ref) => SubsonicClient(
          const Credentials('https://music.test', 'me', 'pw'),
          httpClient: MockClient((_) async => http.Response(jsonEncode({'subsonic-response': {'status': 'ok'}}), 200)),
        )),
        offlineProvider.overrideWithValue(false),
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(_NoDownloads.new),
      ]);
      a.container.read(settingsProvider.notifier).update({
        'crossfade': 0,
        'scrobble': false,
        'autoplay': false,
        'syncPlayQueue': false,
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

  /// The queue's songs, in the app and in the player (they must agree).
  List<String> get order {
    final ids = player.songs.map((s) => s.id).toList();
    expect(audio.main.songs, ids, reason: "the player's own list is the app's");
    return ids;
  }

  /// The ones under Next in queue, top to bottom.
  List<String> get nextInQueue {
    final ids = player.songs.map((s) => s.id).toList();
    final at = player.player.currentIndex ?? 0;
    return [for (var k = at + 1; k < ids.length && player.isQueued(ids[k]); k++) ids[k]];
  }

  String? get playing => player.currentSong?.id;

  Future<void> play(List<Song> songs, {int index = 0}) async {
    await now(() => player.playSongs(songs, index: index));
    await wait(0.5);
  }

  Future<void> add(String id) async {
    await now(() => player.addLast([song(id)]));
    await wait(0.2);
  }

  Future<void> next(String id) async {
    await now(() => player.playNext([song(id)]));
    await wait(0.2);
  }

  /// The playing song ends and the next one starts by itself.
  Future<void> songEnds() async {
    await now(() => audio.main.next());
    await wait(0.2);
  }

  Future<void> close() async {
    await wait(30);
    container.dispose();
  }
}

void main() {
  late FakeAudio audio;

  setUp(() async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.defaultBinaryMessenger.allMessagesHandler = (channel, handler, message) async => null;
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = audio = FakeAudio();
  });

  test('Add to queue: right after the playing song, ahead of the rest of the album', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 4));
    await a.add('x');
    expect(a.order, ['a1', 'x', 'a2', 'a3', 'a4']);
    expect(a.nextInQueue, ['x']);
    await a.close();
  });

  test('each song added goes after the ones added before it, still ahead of the album', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 4));
    await a.add('x');
    await a.add('y');
    await a.add('z');
    expect(a.order, ['a1', 'x', 'y', 'z', 'a2', 'a3', 'a4']);
    expect(a.nextInQueue, ['x', 'y', 'z']);
    await a.close();
  });

  test('Play next goes to the top of Next in queue', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 3));
    await a.add('x');
    await a.next('y');
    expect(a.order, ['a1', 'y', 'x', 'a2', 'a3']);
    expect(a.nextInQueue, ['y', 'x']);
    await a.close();
  });

  test('a song you added leaves Next in queue once it plays; the next one added goes after it', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 3));
    await a.add('x');
    await a.add('y');
    await a.songEnds();
    expect(a.playing, 'x');
    expect(a.nextInQueue, ['y']);
    await a.add('z');
    expect(a.order, ['a1', 'x', 'y', 'z', 'a2', 'a3']);
    await a.songEnds();
    await a.songEnds();
    expect(a.playing, 'z');
    expect(a.nextInQueue, isEmpty);
    await a.songEnds();
    expect(a.playing, 'a2', reason: 'then the album goes on where it was');
    await a.close();
  });

  test('a song added again moves to the end of Next in queue (not there twice)', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 3));
    await a.add('x');
    await a.add('y');
    await a.add('x');
    expect(a.order, ['a1', 'y', 'x', 'a2', 'a3']);
    await a.close();
  });

  test('Clear queue takes out only the songs you added', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 3));
    await a.add('x');
    await a.add('y');
    await a.now(() => a.player.clearQueued());
    await a.wait(0.2);
    expect(a.order, ['a1', 'a2', 'a3']);
    expect(a.playing, 'a1');
    await a.close();
  });

  test('a song further down picked: the songs you added still play next, after it', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 4));
    await a.add('x');
    await a.add('y');
    // a1 x y a2 a3 a4: a3 picked
    await a.now(() => a.player.skipToQueueItem(4));
    await a.wait(0.5);
    expect(a.playing, 'a3');
    expect(a.order, ['a1', 'a2', 'a3', 'x', 'y', 'a4']);
    expect(a.nextInQueue, ['x', 'y']);
    await a.close();
  });

  test('one of them picked: it plays, and the ones you added after it are still next', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 3));
    await a.add('x');
    await a.add('y');
    await a.now(() => a.player.skipToQueueItem(1));
    await a.wait(0.5);
    expect(a.playing, 'x');
    expect(a.nextInQueue, ['y']);
    await a.close();
  });

  test('shuffle on and off: Next in queue stays at the top, in your order', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 8));
    await a.add('x');
    await a.add('y');
    await a.now(() => a.player.setShuffleKind(ShuffleKind.on));
    await a.wait(0.5);
    expect(a.playing, 'a1');
    expect(a.order.sublist(0, 3), ['a1', 'x', 'y']);
    expect(a.order.toSet(), {'a1', 'x', 'y', for (var i = 2; i <= 8; i++) 'a$i'});
    expect(a.nextInQueue, ['x', 'y']);
    await a.now(() => a.player.setShuffleKind(ShuffleKind.off));
    await a.wait(0.5);
    expect(a.order, ['a1', 'x', 'y', 'a2', 'a3', 'a4', 'a5', 'a6', 'a7', 'a8']);
    expect(a.nextInQueue, ['x', 'y']);
    await a.close();
  });

  test('playing something else keeps Next in queue: it comes after that first song', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 3));
    await a.add('x');
    await a.add('y');
    await a.play(album('b', 3), index: 1);
    expect(a.playing, 'b2');
    expect(a.order, ['b1', 'b2', 'x', 'y', 'b3']);
    expect(a.nextInQueue, ['x', 'y']);
    await a.close();
  });

  test('dragged out of Next in queue it becomes part of the rest; dragged in, one of them', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 4));
    await a.add('x');
    await a.add('y');
    // a1 x y a2 a3 a4: y to the end
    await a.now(() => a.player.moveQueueItem(2, 5));
    await a.wait(0.2);
    expect(a.order, ['a1', 'x', 'a2', 'a3', 'a4', 'y']);
    expect(a.nextInQueue, ['x']);
    expect(a.player.isQueued('y'), isFalse);
    // a3 dragged up, right under x
    await a.now(() => a.player.moveQueueItem(3, 2));
    await a.wait(0.2);
    expect(a.order, ['a1', 'x', 'a3', 'a2', 'a4', 'y']);
    expect(a.nextInQueue, ['x', 'a3']);
    await a.close();
  });

  test('removing one of them takes it out of Next in queue', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 3));
    await a.add('x');
    await a.add('y');
    await a.now(() => a.player.removeQueueItemAt(1));
    await a.wait(0.2);
    expect(a.order, ['a1', 'y', 'a2', 'a3']);
    expect(a.nextInQueue, ['y']);
    await a.close();
  });

  test('kept with the saved queue', () async {
    final a = await _App.start(audio);
    await a.play(album('a', 3));
    await a.add('x');
    await a.now(() => a.player.saveNow());
    final saved = jsonDecode(prefs.getString('queue')!) as Map<String, dynamic>;
    expect(saved['queued'], ['x']);
    await a.close();
  });
}
