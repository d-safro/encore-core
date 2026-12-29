// Gone on with an episode or a book on another device: this one goes on from there too, and never puts you back to
// where it stopped itself. The real player (playback/handler.dart) on a pretend sound system and pretend time, with a
// pretend music server and a pretend Audiobookshelf that keep the places (as the real ones do: the last one sent wins).
import 'dart:async';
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

class _Away extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;
}

final _away = NotifierProvider<_Away, bool>(_Away.new);

class _Downloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState(files: {'pe-1': '/dl/pe-1', 'pe-2': '/dl/pe-2', 's1': '/dl/s1', 's2': '/dl/s2'});
}

const _min = Duration(minutes: 1);
const _bookLength = 14400.0;

void main() {
  late FakeAudio audio;
  late FakeAsync time;
  late ProviderContainer container;
  late EncoreAudioHandler player;
  late Map<String, (int ms, bool played)> server;
  late double bookAt; // s
  late bool bookFinished, absHangs;
  late List<String> told; // the places sent

  Future<void> wait([num seconds = 0.5]) async {
    for (var left = (seconds * 1000).round(); left >= 0; left -= 50) {
      for (var quiet = 0; quiet < 2;) {
        time.flushMicrotasks();
        await Future<void>.delayed(Duration.zero); // a real turn of the event loop
        quiet = time.microtaskCount == 0 ? quiet + 1 : 0;
      }
      time.elapse(const Duration(milliseconds: 50));
    }
  }

  Future<void> now(void Function() what) async {
    time.run((_) => what());
    await wait();
  }

  FakePlayer main() => audio.made.lastWhere((p) => !p.gone && p.songs.isNotEmpty);

  http.Response music(http.Request r) {
    final q = r.url.queryParameters, id = q['id'];
    var body = <String, Object>{'status': 'ok'};
    if (r.url.path.contains('setPodcastProgress')) {
      server[id!] = q['played'] == 'true' ? (0, true) : (int.parse(q['position']!), false);
      told.add(id);
    } else if (r.url.path.contains('getPodcastEpisode')) {
      final e = server[id]!;
      body = {...body, 'podcastEpisode': {'id': id!, 'title': id, 'duration': 7200, 'position': e.$1, 'played': e.$2}};
    }
    return http.Response(jsonEncode({'subsonic-response': body}), 200);
  }

  Future<http.Response> abs(http.Request r) async {
    if (absHangs) return Completer<http.Response>().future;
    final p = r.url.path;
    if (p.endsWith('/sync') || p.endsWith('/close')) {
      final to = (jsonDecode(r.body) as Map)['currentTime'] as num?;
      if (to != null) {
        // as Audiobookshelf's MediaProgress.applyProgressUpdate does it
        if (to != bookAt) bookFinished = to > _bookLength - 10;
        bookAt = to.toDouble();
        told.add('book');
      }
      return http.Response('OK', 200);
    }
    return http.Response(jsonEncode(p.endsWith('/play')
        ? {
            'id': 'ses',
            'currentTime': bookFinished ? 0 : bookAt,
            'audioTracks': [
              for (final i in [1, 2]) {'index': i, 'startOffset': (i - 1) * 7200, 'duration': 7200, 'contentUrl': '/f/${p.split('/')[3]}-$i'},
            ],
          }
        : {
            'id': p.split('/').last,
            'media': {'duration': _bookLength, 'metadata': {'title': 'Dune'}},
            'userMediaProgress': {'currentTime': bookAt, 'isFinished': bookFinished},
          }), 200);
  }

  Song song(String id) => Song(id: id, title: id, duration: 7200);

  /// The app opens, with this queue from last time.
  Future<void> open({List<String> queue = const [], int index = 0, Duration at = Duration.zero}) async {
    if (queue.isNotEmpty) {
      await prefs.setString('queue', jsonEncode({
        'songs': [for (final id in queue) song(id).toJson()], 'index': index, 'position': at.inMilliseconds, 'shuffle': 'off',
      }));
    }
    time.run((_) {
      container = ProviderContainer(overrides: [
        clientProvider.overrideWith((ref) => SubsonicClient(
          const Credentials('https://music.test', 'me', 'pw'),
          httpClient: MockClient((r) async => container.read(_away) ? throw http.ClientException('no answer') : music(r)),
        )),
        offlineProvider.overrideWith((ref) => ref.watch(_away)),
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(_Downloads.new),
      ]);
      container.read(settingsProvider.notifier).update({'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
      player = EncoreAudioHandler(container);
    });
    await wait(1);
  }

  setUp(() async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.defaultBinaryMessenger.allMessagesHandler = (channel, handler, message) async => null;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({'absServer': 'https://abs.test', 'absToken': 'tok'});
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = audio = FakeAudio()..songLength = const Duration(hours: 2);
    server = {'pe-1': (0, false), 'pe-2': (0, false)};
    bookAt = 0;
    bookFinished = absHangs = false;
    told = [];
    time = FakeAsync();
    final was = absClientFor;
    absClientFor = (a) => AbsClient(a, client: MockClient(abs));
    addTearDown(() => absClientFor = was);
  });

  tearDown(() async {
    absHangs = false;
    await wait(20);
    await stopListening();
    container.dispose();
  });

  test('a finished book left in the player stays finished when another one is opened', () async {
    bookAt = _bookLength;
    bookFinished = true;
    await open(queue: ['ab-b1-0', 'ab-b1-1'], index: 1, at: _min * 119);
    await stopListening();
    expect((bookFinished, bookAt), (true, _bookLength));
  });

  test('music started while Audiobookshelf doesn\'t answer about the book of last time plays on', () async {
    absHangs = true;
    await open(queue: ['ab-b9-0', 'ab-b9-1'], at: _min);
    await now(() => player.playSongs([song('s1'), song('s2')]));
    expect(audio.heard, 'main:s1');
    await wait(45);
    expect(audio.heard, 'main:s1');
    expect(player.songs.map((s) => s.id), ['s1', 's2']);
  });

  test('a book opened while Audiobookshelf is slow about the one of last time: its place is the one that\'s kept', () async {
    absHangs = true;
    final slow = Completer<http.Response>();
    absClientFor = (a) => AbsClient(a, client: MockClient((r) => r.url.path == '/api/items/b1/play' ? slow.future : abs(r)));
    await open(queue: ['ab-b1-0', 'ab-b1-1'], at: _min);
    absHangs = false;
    await now(() => listen(const AbsAccount('https://abs.test', 'tok'), const Book(id: 'b2', title: 'Two', duration: _bookLength),
        play: (songs, i, at) => player.playSongs(songs, index: i, position: at)));
    slow.complete(await abs(http.Request('POST', Uri.parse('https://abs.test/api/items/b1/play'))));
    await wait(1);
    expect(player.songs.map((s) => s.id), ['ab-b2-0', 'ab-b2-1']);
    await now(() => main().at(_min * 30));
    await now(() => player.pause());
    expect(bookAt ~/ 60, 30);
  });
}
