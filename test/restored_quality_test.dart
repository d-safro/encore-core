// The queue from last time streams in the quality chosen for the network you're on. At start-up it isn't known at
// once which one that is, and "not known yet" counts as mobile data. The real player (playback/handler.dart) on a
// pretend sound system and pretend time (as in never_two_songs_test.dart).
import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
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

class _NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

void main() {
  late FakeAudio audio;
  late FakeAsync time;

  setUp(() async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.defaultBinaryMessenger.allMessagesHandler = (channel, handler, message) async => null;
    SharedPreferences.setMockInitialValues({
      'queue': jsonEncode({
        'songs': [for (var i = 1; i <= 3; i++) Song(id: 's$i', title: 'Song $i', duration: 180, suffix: 'flac').toJson()],
        'index': 1,
        'position': 10000,
      }),
    });
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = audio = FakeAudio();
    time = FakeAsync();
  });

  Future<void> wait(int ms) async {
    for (var left = ms; left >= 0; left -= 50) {
      for (var quiet = 0; quiet < 2;) {
        time.flushMicrotasks();
        await Future<void>.delayed(Duration.zero); // a real turn of the event loop
        quiet = time.microtaskCount == 0 ? quiet + 1 : 0;
      }
      time.elapse(const Duration(milliseconds: 50));
    }
  }

  /// The app opens on a network that's told after [after] ms (null: never).
  /// With [signedIn] false it opens on the sign-in page.
  EncoreAudioHandler open(ConnectivityResult network, {int? after = 50, bool signedIn = true}) => time.run((_) {
    final container = ProviderContainer(overrides: [
      clientProvider.overrideWith((ref) => !signedIn ? null : SubsonicClient(
        const Credentials('https://music.test', 'me', 'pw'),
        httpClient: MockClient((_) async => http.Response(jsonEncode({'subsonic-response': {'status': 'ok'}}), 200)),
      )),
      connectivityProvider.overrideWith((ref) async* {
        after == null ? await Completer<void>().future : await Future<void>.delayed(Duration(milliseconds: after));
        yield [network];
        await Completer<void>().future;
      }),
      downloadsProvider.overrideWith(_NoDownloads.new),
    ]);
    addTearDown(container.dispose);
    container.read(settingsProvider.notifier).update({'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
    return EncoreAudioHandler(container);
  });

  /// The formats asked of the server for the queue (null: the original file).
  List<String?> formats() => [for (final u in audio.addresses) u.queryParameters['format']];

  /// The queue kept for the next time: how many songs, the one it's at, and where in it.
  (int, int, int) saved() {
    final j = jsonDecode(prefs.getString('queue')!) as Map;
    return ((j['songs'] as List).length, j['index'] as int, j['position'] as int);
  }

  test('on Wi-Fi: the original files, as chosen for Wi-Fi', () async {
    final h = open(ConnectivityResult.wifi);
    await wait(500);
    expect(h.currentSong!.id, 's2');
    expect(formats(), [null, null, null]);
  });

  test('on mobile data: the smaller ones, as chosen for that', () async {
    open(ConnectivityResult.mobile);
    await wait(500);
    expect(formats(), ['opus', 'opus', 'opus']);
  });

  test('the network never says: the queue comes back all the same, after two seconds', () async {
    final h = open(ConnectivityResult.wifi, after: null);
    await wait(2500);
    expect(h.songs, hasLength(3));
    expect(audio.addresses, hasLength(3));
  });

  test('something else is played before the queue is back: that plays, and the old queue stays away', () async {
    final h = open(ConnectivityResult.wifi, after: 400);
    await wait(100);
    time.run((_) => h.playSongs([for (var i = 1; i <= 2; i++) Song(id: 'n$i', title: 'New $i', duration: 180)]));
    await wait(800);
    expect(h.songs.map((s) => s.id), ['n1', 'n2']);
    expect(audio.heard, 'main:n1');
  });

  test('closed before the network is known: the queue from last time is still there the next time', () async {
    final h = open(ConnectivityResult.wifi, after: null);
    await wait(300);
    time.run((_) => h.saveNow()); // as when quitting, or swiped away
    await wait(100);
    expect(saved(), (3, 1, 10000));
  });

  test("on the sign-in page (a browser that can't keep the sign-in): the queue from last time stays for after it", () async {
    open(ConnectivityResult.wifi, signedIn: false);
    await wait(7000); // while you type
    expect(saved(), (3, 1, 10000));
  });

  test('another account is switched to before the network is known: this one keeps its queue', () async {
    final h = open(ConnectivityResult.wifi, after: 1000);
    await wait(300);
    time.run((_) => h.leaveServer());
    await wait(2000);
    expect(saved(), (3, 1, 10000));
    expect(h.songs, isEmpty);
  });

  test('Play is pressed before the network is known: the queue plays once it is', () async {
    final h = open(ConnectivityResult.wifi, after: 1000);
    await wait(300);
    time.run((_) => h.play());
    await wait(2000);
    expect(audio.heard, 'main:s2');
    expect(audio.main.position.inSeconds, 10);
  });
}
