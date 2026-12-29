// The player in a browser: the real one (playback/handler.dart) on the browser's own <audio>, with songs made here.
// Only runs in a browser (`flutter test` leaves it out), one that plays without being clicked first:
//   CHROME_EXECUTABLE=<a script that runs `chrome --autoplay-policy=no-user-gesture-required "$@"`> \
//     flutter test --platform chrome test/web
@TestOn('browser')
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/local_files.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/episode_places.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:just_audio_web/just_audio_web.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The address of half a minute of silence (a WAV file kept by the page).
String silence() {
  const rate = 8000, bytes = rate * 30;
  final b = ByteData(44 + bytes);
  void text(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      b.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  text(0, 'RIFF');
  b.setUint32(4, 36 + bytes, Endian.little);
  text(8, 'WAVEfmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, 1, Endian.little);
  b.setUint32(24, rate, Endian.little);
  b.setUint32(28, rate, Endian.little);
  b.setUint16(32, 1, Endian.little);
  b.setUint16(34, 8, Endian.little);
  text(36, 'data');
  b.setUint32(40, bytes, Endian.little);
  b.buffer.asUint8List(44).fillRange(0, bytes, 128);
  final blob = (globalContext['Blob'] as JSFunction).callAsConstructor<JSObject>(
    [b.buffer.asUint8List().toJS].toJS,
    {'type': 'audio/wav'}.jsify(),
  );
  return (globalContext['URL'] as JSObject).callMethod<JSString>('createObjectURL'.toJS, blob).toDart;
}

/// A song the page has itself (no server is needed to play it).
Song song(int i) => Song(id: '$localPrefix$i', title: 'Song $i', coverArt: 'al-$i', duration: 30, path: silence());

/// A music server whose episodes are here.
class _Server extends SubsonicClient {
  _Server() : super(const Credentials('http://localhost:9', 'me', 'pw'), httpClient: MockClient((_) async => http.Response(jsonEncode({'subsonic-response': {'status': 'ok'}}), 200)));
  @override
  Uri streamUrl(String id, {int? maxBitRate, String? format, bool hold = false, bool instant = false}) => Uri.parse(silence());
}

Future<void> real(num seconds) => Future<void>.delayed(Duration(milliseconds: (seconds * 1000).round()));

void main() {
  late EncoreAudioHandler player;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.allMessagesHandler =
        (channel, handler, message) async => null;
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = JustAudioPlugin();
    final container = ProviderContainer(overrides: [
      clientProvider.overrideWith((ref) => _Server()),
      offlineProvider.overrideWithValue(false),
      onWifiProvider.overrideWithValue(true),
    ]);
    container.read(settingsProvider.notifier).update({'crossfade': 0, 'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
    player = EncoreAudioHandler(container);
    await real(0.1);
  });
  tearDown(() => player.player.stop());

  group('paused, then the queue changes: Play goes on from there', () {
    for (final (what, change) in <(String, Future<void> Function())>[
      ('nothing changes', () async {}),
      ('Add to queue', () => player.addLast([song(9)])),
      ('Shuffle', () => player.setShuffleKind(ShuffleKind.on)),
    ]) {
      test(what, () async {
        await player.playSongs([for (var i = 1; i <= 4; i++) song(i)]);
        await real(0.3);
        await player.seek(const Duration(seconds: 12));
        await real(0.5);
        await player.pause();
        await real(0.3);
        expect(player.player.position.inSeconds, 12);
        await change();
        await real(0.3);
        expect(player.player.position.inSeconds, 12);
        player.play();
        await real(0.8);
        expect(player.player.position.inSeconds, inInclusiveRange(12, 14));
        expect(player.currentSong!.id, '${localPrefix}1');
      });
    }
  });

  test('an episode in the queue: its turn comes, and it goes on where you stopped', () async {
    episodePlaceSeen('pe-1', 15000);
    await player.playSongs([song(1), const Song(id: 'pe-1', title: 'Episode', duration: 30)]);
    await real(0.3);
    await player.seek(const Duration(seconds: 29));
    await real(3);
    expect(player.currentSong!.id, 'pe-1');
    expect(player.player.position.inSeconds, inInclusiveRange(15, 18));
  });

  // audio_service fetches the picture of every item it's given, and a new address (each has a new login in it) is a
  // new picture to the browser
  test('a like, or another change to the queue, fetches no pictures again', () async {
    final pictures = <Uri>{};
    player.queue.listen((q) => pictures.addAll([for (final i in q) ?i.artUri]));
    player.mediaItem.listen((i) => pictures.addAll([?i?.artUri]));
    await player.playSongs([for (var i = 1; i <= 4; i++) song(i)]);
    await real(0.3);
    expect(pictures.map((u) => u.queryParameters['id']), ['al-1'], reason: 'the playing song\'s');
    player.updateSong(player.currentSong!.copyWith(starred: true));
    await player.addLast([song(5)]);
    await real(0.3);
    expect(player.queue.value.length, 5);
    expect(pictures.length, 1);
    await player.skipToNext();
    await real(0.3);
    expect(pictures.map((u) => u.queryParameters['id']), ['al-1', 'al-5']);
  });

  // Chrome's rule for a page nobody has clicked in yet: another device can send music to it, but it can't be heard
  test('a browser that won\'t make a sound before a click: paused, and that\'s said', () async {
    void js(String code) => globalContext.callMethod<JSAny?>('eval'.toJS, code.toJS);
    js("window.__play = HTMLMediaElement.prototype.play; HTMLMediaElement.prototype.play = function() {"
        "return Promise.reject(new DOMException(\"play() failed because the user didn't interact\", 'NotAllowedError')); }");
    final notices = <String>[];
    final listening = playerNotices.stream.listen(notices.add);
    addTearDown(listening.cancel);
    addTearDown(() => js('HTMLMediaElement.prototype.play = window.__play'));
    await player.playSongs([for (var i = 1; i <= 2; i++) song(i)], position: const Duration(seconds: 5));
    await real(0.5);
    expect(player.playbackState.value.playing, false);
    expect(notices, ['Click Play to hear it: a browser stays silent until you\'ve clicked in the page']);
    player.startPlaying(); // from another device, say
    await real(0.5);
    expect(player.playbackState.value.playing, false);
    js('HTMLMediaElement.prototype.play = window.__play'); // the click
    player.play();
    await real(1);
    expect(player.playbackState.value.playing, true);
    expect(player.player.position.inSeconds, inInclusiveRange(5, 7));
  });
}
