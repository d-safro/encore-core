// Files on this computer (or phone) play with no server: "On this computer" while the server is away. These
// run the real player (playback/handler.dart) on the pretend sound system (fake_audio.dart), offline and with
// nothing downloaded.
import 'dart:convert';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/local_files.dart';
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

/// A file in a folder on this device, as "On this computer" lists it.
Song _file(String name) => LocalTrack(uri: '/music/$name.opus', title: name, duration: 180).toSong();

/// A song in the server's library that isn't downloaded.
Song _served(String id) => Song(id: id, title: id, duration: 180);

void main() {
  late FakeAudio audio;
  late ProviderContainer container;
  late EncoreAudioHandler player;
  late List<String> notices;
  late FakeAsync time; // each test's own: the player before it stays in its own stopped time

  /// As never_two_songs_test.dart has it: the player lives in pretend time, the event loop turns for real.
  Future<void> settle([Duration elapse = const Duration(milliseconds: 500)]) async {
    for (var left = elapse; left >= Duration.zero; left -= const Duration(milliseconds: 50)) {
      for (var quiet = 0; quiet < 2;) {
        time.flushMicrotasks();
        await Future<void>.delayed(Duration.zero);
        quiet = time.microtaskCount == 0 ? quiet + 1 : 0;
      }
      time.elapse(const Duration(milliseconds: 50));
    }
  }

  setUp(() async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.defaultBinaryMessenger.allMessagesHandler = (channel, handler, message) async => null;
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = audio = FakeAudio();
    notices = [];
    time = FakeAsync();
    time.run((_) {
      container = ProviderContainer(overrides: [
        clientProvider.overrideWith((ref) => SubsonicClient(
          const Credentials('https://music.test', 'me', 'pw'),
          httpClient: MockClient((_) async => http.Response(jsonEncode({'subsonic-response': {'status': 'ok'}}), 200)),
        )),
        offlineProvider.overrideWithValue(true), // the server can't be reached
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(_NoDownloads.new),
      ]);
      container.read(settingsProvider.notifier).update({'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
      player = EncoreAudioHandler(container);
      playerNotices.stream.listen(notices.add);
    });
    await settle();
  });

  tearDown(() async {
    await settle(const Duration(seconds: 30));
    container.dispose();
  });

  test('with the server away, files on this device play', () async {
    final songs = [_file('one'), _file('two'), _file('three')];
    time.run((_) => player.playSongs(songs, index: 1));
    await settle();
    expect(notices, isEmpty);
    expect(audio.main.songs, ['one.opus', 'two.opus', 'three.opus']);
    expect(audio.heard, 'main:two.opus', reason: 'the one that was clicked');
  });

  test('with the server away, a queue starts at its first file on this device', () async {
    // a server song that isn't downloaded can't play; the file after it can
    time.run((_) => player.playSongs([_served('s1'), _file('one'), _file('two')]));
    await settle();
    expect(audio.heard, 'main:one.opus');
    expect(notices, isNot(contains(contains('none of these songs are downloaded'))));
  });

  test("with the server away, songs that are only on the server still say they can't play", () async {
    time.run((_) => player.playSongs([_served('s1'), _served('s2')]));
    await settle();
    expect(audio.heard, '');
    expect(notices, ["You're offline and none of these songs are downloaded"]);
  });
}
