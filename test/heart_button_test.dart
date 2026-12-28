// The player's heart button in the media session (notification, lock screen, car). The phone app tells a paired
// watch whether the song is liked by this button's picture (WearRemoteService.kt there), so it can't just change.
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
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
  for (final liked in [true, false]) {
    test('a song you ${liked ? 'like: a full heart' : "haven't liked: a hollow heart"}', () async {
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.allMessagesHandler = (c, h, m) async => null;
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      JustAudioPlatform.instance = FakeAudio();
      final c = ProviderContainer(overrides: [
        clientProvider.overrideWithValue(SubsonicClient(
          const Credentials('https://music.test', 'me', 'pw'),
          httpClient: MockClient((_) async => http.Response('{"subsonic-response": {"status": "ok"}}', 200)),
        )),
        offlineProvider.overrideWithValue(false),
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(_NoDownloads.new),
      ]);
      c.read(settingsProvider.notifier).update({'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
      final p = EncoreAudioHandler(c);
      p.playSongs([Song(id: 's1', title: 'One', duration: 180, starred: liked)]);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(p.currentSong?.id, 's1');
      final heart = p.playbackState.value.controls.firstWhere((b) => b.customAction?.name == 'toggleStar');
      expect(heart.androidIcon, liked ? 'drawable/ic_heart_filled' : 'drawable/ic_heart');
    });
  }
}
