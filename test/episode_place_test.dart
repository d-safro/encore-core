// Your place in a podcast episode: tapped again on a page that stayed open, it goes on where you stopped.
// The real player (playback/handler.dart) on a pretend sound system and pretend time, with a pretend
// server that keeps the places.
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

void main() {
  late FakeAudio audio;
  late FakeAsync time;
  late ProviderContainer container;
  late EncoreAudioHandler player;
  late Map<String, (int ms, bool played)> server;
  late List<String> asked; // what the player asked of it
  late bool knowsEpisodes; // it has getPodcastEpisode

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

  http.Response answer(http.Request r) {
    final q = r.url.queryParameters, id = q['id'];
    asked.add(r.url.path.split('/').last.replaceFirst('.view', ''));
    Map<String, Object> ok([Map<String, Object> more = const {}]) => {'status': 'ok', ...more};
    var body = ok();
    if (r.url.path.contains('setPodcastProgress')) {
      // as Conductor does it: played puts the place back to 0
      server[id!] = q['played'] == 'true' ? (0, true) : (int.parse(q['position']!), server[id]!.$2);
    } else if (r.url.path.contains('getPodcastEpisode')) {
      final e = server[id];
      body = !knowsEpisodes || e == null
          ? {'status': 'failed', 'error': {'code': 70, 'message': 'not here'}}
          : ok({'podcastEpisode': {'id': id!, 'title': id, 'duration': 3600, 'position': e.$1, 'played': e.$2}});
    }
    return http.Response(jsonEncode({'subsonic-response': body}), 200);
  }

  setUp(() async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.defaultBinaryMessenger.allMessagesHandler = (channel, handler, message) async => null;
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = audio = FakeAudio()..songLength = const Duration(hours: 1);
    server = {'pe-1': (0, false), 'pe-2': (0, false)};
    asked = [];
    knowsEpisodes = true;
    time = FakeAsync();
    time.run((_) {
      container = ProviderContainer(overrides: [
        clientProvider.overrideWith((ref) => SubsonicClient(
          const Credentials('https://music.test', 'me', 'pw'),
          httpClient: MockClient((r) async =>
              container.read(_away) ? throw http.ClientException('no answer') : answer(r)),
        )),
        offlineProvider.overrideWith((ref) => ref.watch(_away)),
        onWifiProvider.overrideWithValue(true),
        downloadsProvider.overrideWith(_Downloads.new),
      ]);
      container.read(settingsProvider.notifier).update({'scrobble': false, 'autoplay': false, 'syncPlayQueue': false});
      player = EncoreAudioHandler(container);
    });
    await wait();
  });

  tearDown(() async {
    await wait(20);
    container.dispose();
  });

  /// The episode as a page that loaded some time ago has it.
  PodcastEpisode listed(String id, {Duration at = Duration.zero}) =>
      PodcastEpisode(id: id, title: id, duration: 3600, position: at.inMilliseconds);

  /// Listens to [id], tapped on such a page, up to [to], then pauses.
  Future<void> hear(String id, Duration to) async {
    await now(() => player.playEpisode(listed(id)));
    await now(() => main().at(to));
    await wait(16);
    await now(() => player.pause());
  }

  group('tapped again on a page that stayed open', () {
    test('it goes on where you stopped', () async {
      await hear('pe-1', _min * 20);
      asked.clear();
      await now(() => player.playEpisode(listed('pe-1')));
      expect(main().position.inMinutes, 20);
      expect(audio.heard, 'blend:pe-1'); // (a player holding one song)
      await wait(20);
      expect(server['pe-1']!.$1, greaterThanOrEqualTo(1200000));
    });

    test('while it plays: it goes on from there, not from the last save', () async {
      await now(() => player.playEpisode(listed('pe-1')));
      await wait(16);
      await now(() => main().at(_min * 20));
      await now(() => player.playEpisode(listed('pe-1')));
      expect(main().position.inMinutes, 20);
    });

    test('further on another device meanwhile: from there', () async {
      await hear('pe-1', _min * 20);
      server['pe-1'] = (2400000, false);
      await now(() => player.playEpisode(listed('pe-1')));
      expect(main().position.inMinutes, 40);
    });

    test('marked as played meanwhile: from the start', () async {
      await hear('pe-1', _min * 20);
      server['pe-1'] = (0, true);
      await now(() => player.playEpisode(listed('pe-1')));
      expect(main().position.inMinutes, 0);
    });

    test('an older server that can\'t be asked about one episode: where you stopped here', () async {
      knowsEpisodes = false;
      await hear('pe-1', _min * 20);
      await now(() => player.playEpisode(listed('pe-1')));
      expect(main().position.inMinutes, 20);
    });

    test('an episode not heard here: the page\'s place, and nothing is asked first', () async {
      await now(() => player.playEpisode(listed('pe-1', at: _min * 10)));
      expect(main().position.inMinutes, 10);
      expect(asked, isNot(contains('getPodcastEpisode')));
    });
  });
}
