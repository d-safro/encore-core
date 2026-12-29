// The position bar's length (ui/state.dart), with the real player on a pretend sound system (fake_audio.dart).
import 'dart:convert';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/state.dart';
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
  test('a song that\'s still being converted has its own length, and a radio station none', () async {
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.allMessagesHandler = (_, _, _) async => null;
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    final audio = FakeAudio();
    JustAudioPlatform.instance = audio;
    final container = ProviderContainer(overrides: [
      clientProvider.overrideWithValue(SubsonicClient(const Credentials('http://music.test', 'me', 'pw'),
          httpClient: MockClient((_) async => http.Response(jsonEncode({'subsonic-response': {'status': 'ok'}}), 200)))),
      offlineProvider.overrideWithValue(false),
      onWifiProvider.overrideWithValue(true),
      downloadsProvider.overrideWith(_NoDownloads.new),
    ]);
    container.read(settingsProvider.notifier).update({'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
    audioHandler = EncoreAudioHandler(container);
    container.listen(positionProvider, (_, _) {});
    Future<Duration?> length() async {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      return container.read(positionProvider).value?.duration;
    }

    const songs = [Song(id: 's1', title: 'One', duration: 200), Song(id: 's2', title: 'Two', duration: 100)];
    await audioHandler.playSongs(songs);
    expect(await length(), const Duration(minutes: 3), reason: 'what the player says comes first');
    audio.lengthKnown = false;
    await audioHandler.playSongs(songs);
    expect(await length(), const Duration(seconds: 200));
    audio.main.next();
    expect(await length(), const Duration(seconds: 100));
    await audioHandler.playRadio(const InternetRadio('r1', 'FIP', 'http://radio.test/fip.mp3', ''));
    expect(await length(), Duration.zero);
    await audioHandler.player.stop();
  });
}
