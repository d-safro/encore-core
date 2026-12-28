// A downloaded audiobook plays with the music server away: tapped, and from the queue of last time. The real
// player (playback/handler.dart) on a pretend sound system.
import 'dart:convert';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/audiobooks.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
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

const _book = Book(id: 'b1', title: 'Dune', author: 'FH', duration: 1500);

List<BookTrack> _files(String where) => [
  BookTrack(0, 600, '$where/000.mp3', 'audio/mpeg'),
  BookTrack(600, 900, '$where/001.mp3', 'audio/mpeg'),
];

void main() {
  late FakeAudio audio;
  late FakeAsync time;
  late EncoreAudioHandler player;
  late List<String> notices;

  Future<void> wait([num seconds = 1]) async {
    for (var left = (seconds * 1000).round(); left >= 0; left -= 50) {
      for (var quiet = 0; quiet < 2;) {
        time.flushMicrotasks();
        await Future<void>.delayed(Duration.zero); // a real turn of the event loop
        quiet = time.microtaskCount == 0 ? quiet + 1 : 0;
      }
      time.elapse(const Duration(milliseconds: 50));
    }
  }

  /// The app opens with the music server away.
  Future<void> open([Map<String, Object> kept = const {}]) async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.defaultBinaryMessenger.allMessagesHandler = (channel, handler, message) async => null;
    SharedPreferences.setMockInitialValues(kept);
    FlutterSecureStorage.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = audio = FakeAudio();
    notices = [];
    time = FakeAsync();
    time.run((_) {
      final container = ProviderContainer(overrides: [
        clientProvider.overrideWith((ref) => SubsonicClient(
          const Credentials('https://music.test', 'me', 'pw'),
          httpClient: MockClient((_) async => throw http.ClientException('no answer')),
        )),
        offlineProvider.overrideWithValue(true),
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(_NoDownloads.new),
      ]);
      addTearDown(container.dispose);
      container.read(settingsProvider.notifier).update({'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
      player = EncoreAudioHandler(container);
      playerNotices.stream.listen(notices.add);
    });
    await wait();
  }

  /// Listen to the book, as its page does.
  Future<void> tap({required List<BookTrack> local}) async {
    time.run((_) => listen(null, _book, local: local, play: (songs, index, _) => player.playSongs(songs, index: index)));
    await wait();
  }

  test('tapped: it plays from its files here', () async {
    await open();
    await tap(local: _files('/books/b1'));
    expect(notices, isEmpty);
    expect(audio.heard, 'main:000.mp3');
    expect(audio.addresses.first, Uri.parse('file:///books/b1/000.mp3'));
  });

  test('from the queue of last time: Play goes on with it', () async {
    final files = _files('/books/b1');
    await open({
      'queue': jsonEncode({
        'songs': [for (final s in bookSongs(_book, files)) s.toJson()],
        'index': 1,
        'position': 5000,
      }),
      'bookDownloads': jsonEncode([
        {
          'id': 'b1',
          'title': 'Dune',
          'duration': 1500,
          'tracks': [for (final t in files) {'start': t.start, 'duration': t.duration, 'file': t.url, 'mime': t.mime}],
        },
      ]),
    });
    time.run((_) => player.play());
    await wait();
    expect(notices, isEmpty);
    expect(audio.heard, 'main:001.mp3');
    expect(audio.main.position.inSeconds, 5);
  });

  test('a book that isn\'t downloaded still can\'t', () async {
    await open();
    expect(player.canPlay(const Song(id: 'ab-other-0', title: 'Not downloaded')), isFalse);
  });
}
