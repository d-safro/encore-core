// A song liked on a page that was loaded before the like: the page's own list still says "not liked", so the hearts
// changed since are put on songs as they come into the queue. Otherwise the player and the notification show an empty
// heart for a liked song, and pressing it takes the like off. The real player on a pretend sound system.
import 'dart:convert';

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

Song song(String id, {bool starred = false}) => Song(id: id, title: 'Song $id', duration: 180, starred: starred);

void main() {
  late ProviderContainer box;
  late EncoreAudioHandler player;
  final asked = <String>[];

  setUp(() async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.defaultBinaryMessenger.allMessagesHandler = (channel, handler, message) async => null;
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = FakeAudio();
    asked.clear();
    box = ProviderContainer(overrides: [
      clientProvider.overrideWith((ref) => SubsonicClient(
        const Credentials('https://music.test', 'me', 'pw'),
        httpClient: MockClient((req) async {
          final what = req.url.pathSegments.last;
          if (what.contains('star')) asked.add('$what ${req.url.queryParameters['id']}');
          return http.Response(jsonEncode({'subsonic-response': {'status': 'ok'}}), 200);
        }),
      )),
      offlineProvider.overrideWithValue(false),
      onWifiProvider.overrideWithValue(true),
      downloadsProvider.overrideWith(_NoDownloads.new),
    ]);
    box.read(settingsProvider.notifier).update({'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
    player = EncoreAudioHandler(box);
  });
  tearDown(() async {
    await player.player.stop();
    box.dispose();
  });

  final page = [song('a'), song('b'), song('c', starred: true)]; // as the page has them
  Map<String, bool> hearts() => {for (final s in player.songs) s.id: s.starred};

  test('play from the page: liked and un-liked since show as they are now', () async {
    box.read(heartsProvider.notifier)
      ..set('a', true)
      ..set('c', false);
    await player.playSongs(page);
    expect(hearts(), {'a': true, 'b': false, 'c': false});
    expect(player.mediaItem.value?.rating?.hasHeart(), isTrue, reason: 'the notification and the lock screen');
    await player.customAction('toggleStar'); // its heart does what it shows
    expect(asked, ['unstar a']);
  });

  test('Play next and Add to queue too', () async {
    await player.playSongs([song('x')]);
    box.read(heartsProvider.notifier)
      ..set('a', true)
      ..set('b', true);
    await player.playNext([page[0]]);
    await player.addLast([page[1]]);
    expect(hearts(), {'x': false, 'a': true, 'b': true});
  });

  test('rated on the page: the heart stays as it is, and the notification takes it off when pressed', () async {
    await player.playSongs(page);
    await player.customAction('toggleStar'); // liked there: the page's own list doesn't know
    expect(hearts()['a'], isTrue);
    player.updateSong(page[0].copyWith(userRating: 5)); // as rateSong does with the page's song
    expect((player.currentSong?.starred, player.currentSong?.userRating), (true, 5));
    expect(player.mediaItem.value?.rating?.hasHeart(), isTrue);
    await player.customAction('toggleStar');
    expect(asked, ['star a', 'unstar a']);
    expect(hearts()['a'], isFalse);
  });

  test('liked while shuffled: still liked in the old order, when shuffle is switched off', () async {
    await player.playSongs(page);
    await player.setShuffleKind(ShuffleKind.on);
    box.read(heartsProvider.notifier).set('b', true); // as a heart in the queue does
    player.updateSong(page[1].copyWith(starred: true));
    await player.setShuffleKind(ShuffleKind.off);
    expect(hearts()['b'], isTrue);
  });
}
