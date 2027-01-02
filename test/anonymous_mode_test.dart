// Anonymous mode: nothing done in it is saved or told to anyone, what was downloaded in it is deleted when it ends, and
// everything is then as it was before. With the real player and downloads, and a small music server on this computer
// that notes what it's asked.
import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:background_downloader/background_downloader.dart';
import 'package:encore_core/core/anonymous.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/anonymous_mode.dart';
import 'package:encore_core/data/devices.dart';
import 'package:encore_core/data/jam.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/library_pins.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/playback/quiet_handler.dart';
import 'package:encore_core/ui/screens/search.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_audio.dart';
import 'support/download_rig.dart';

void main() {
  late DownloadRig rig;
  late FakeAudio audio;
  final told = <String>[]; // what the server was asked to do, without what it's only asked for
  final reported = <String>[]; // the states of reportPlayback

  setUp(() async {
    rig = await DownloadRig.start();
    JustAudioPlatform.instance = audio = FakeAudio();
    told.clear();
    reported.clear();
    rig.answer = (r) {
      final m = r.uri.path.split('/').last;
      if (m.startsWith('stream') || m.startsWith('download')) return DownloadRig.song(r);
      if (m.startsWith('reportPlayback')) reported.add(r.uri.queryParameters['state'] ?? '');
      if (!SubsonicClient.onlyAsks(m.replaceAll('.view', ''), r.uri.queryParameters)) told.add(m);
      r.response.write('{"subsonic-response":{"status":"ok","version":"1.16.1"}}');
      r.response.close().ignore();
    };
  });
  tearDown(() async {
    endAnonymous();
    await rig.stop();
  });
  const until = DownloadRig.until;
  Future<void> moment([int ms = 900]) => Future<void>.delayed(Duration(milliseconds: ms));

  /// A test whose timers (the player's saves and reports) end with it: none goes on into the next one.
  void playing(String name, Future<void> Function() body) => test(name, () async {
    final timers = <Timer>[];
    Timer noted(Timer t) {
      timers.add(t);
      return t;
    }

    await runZoned(
      () async {
        try {
          await body();
        } finally {
          final over = Zone.root.run(() => moment(300));
          unawaited(audioHandler.player.dispose().catchError((_) {}));
          await over;
          for (final t in timers) {
            t.cancel();
          }
        }
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, d, f) => noted(parent.createTimer(zone, d, f)),
        createPeriodicTimer: (self, parent, zone, d, f) => noted(parent.createPeriodicTimer(zone, d, f)),
      ),
    );
  });

  Future<(ProviderContainer, AnonymousNotifier)> app() async {
    await prefs.setBool('connectDevices', false);
    final c = await rig.app();
    c.read(settingsProvider.notifier).update({'autoplay': false});
    audioHandler = EncoreAudioHandler(c);
    return (c, c.read(anonymousProvider.notifier));
  }

  Map<String, Object?> disk() {
    final p = keptPrefs;
    // (the note that there's a folder to delete, and an empty list of songs to download, say nothing)
    return {for (final k in p.getKeys()) if (k != 'anonymousLeftovers' && p.get(k) != '[]') k: p.get(k)};
  }

  List<String> files() => [
    for (final f in rig.tmp.listSync(recursive: true)) if (f is File && !f.path.contains('.db')) f.path,
  ];

  playing('what is done in it is forgotten, its downloads are deleted, and the queue from before is back', () async {
    final (c, mode) = await app();
    final n = c.read(downloadsProvider.notifier);
    final before = DownloadRig.songs(3, id: 'b'), during = DownloadRig.songs(3, id: 'd');
    await n.download([before.first]);
    expect(await until(() => n.has('b0')), isTrue);
    addRecent(RecentItem('query', 'query', 'an old search'));
    await audioHandler.playSongs(before);
    expect(await until(() => reported.contains('playing')), isTrue);

    await mode.start();
    expect((anonymous, c.read(anonymousProvider)), (true, true));
    await moment();
    expect(reported.last, 'stopped'); // the server doesn't show the song any more
    final was = disk();
    told.clear();
    reported.clear();

    addRecent(RecentItem('query', 'query', 'a secret'));
    c.read(settingsProvider.notifier).update({'volume': 0.3, 'accentColor': 1234});
    c.read(libraryPinsProvider.notifier).toggle(const LibraryPin('album', 'al1', 'Secret'));
    await audioHandler.playSongs(during);
    audio.main.at(const Duration(minutes: 2)); // far enough to count as played
    await moment();
    audio.main.next();
    await n.download(during);
    expect(await until(() => during.every((s) => n.has(s.id))), isTrue);
    final own = [for (final s in during) c.read(downloadsProvider).files[s.id]!];
    expect(own.every(isAnonymousFile), isTrue);
    await expectLater(c.read(clientProvider)!.star(id: 'd0'), throwsA(isA<SubsonicException>()));
    await audioHandler.saveNow();
    await moment(2000);
    expect(disk(), was); // nothing of it on the disk
    expect([...told, ...reported], isEmpty); // nor on the server

    final gone = await mode.end();
    expect(gone, (downloads: 3, all: true));
    expect((anonymous, c.read(anonymousProvider)), (false, false));
    expect(files().where((f) => f.contains('anonymous')), isEmpty);
    expect(Directory(anonymousFolder!).existsSync(), isFalse);
    expect(c.read(downloadsProvider).files.keys, ['b0']);
    expect(File(c.read(downloadsProvider).files['b0']!).existsSync(), isTrue);
    expect([for (final (s, _, _) in await libraryDb.downloads()) s.id], ['b0']);
    expect([for (final r in recentSearches()) r.title], ['an old search']);
    expect(c.read(settingsProvider).accentColor, isNot(1234));
    expect(c.read(libraryPinsProvider), isEmpty);
    expect(prefs.containsKey('anonymousLeftovers'), isFalse);
    expect(await until(() => audioHandler.songs.length == 3), isTrue);
    expect([for (final s in audioHandler.songs) s.id], ['b0', 'b1', 'b2']);
    expect(audioHandler.player.playing, isFalse);
    expect(disk().toString(), isNot(contains('ecret')));
    await c.read(clientProvider)!.star(id: 'b0'); // it's over: told again
    expect(told, contains(startsWith('star')));
  });

  playing('a download on its way when it ends stops and leaves nothing', () async {
    final (c, mode) = await app();
    final n = c.read(downloadsProvider.notifier);
    await mode.start();
    rig.answer = (r) {
      r.response.contentLength = 900 * 1024;
      r.response.add(List.filled(200 * 1024, 1)); // and then nothing comes
      r.response.flush().ignore();
    };
    await n.download(DownloadRig.songs(2));
    expect(await until(() => files().any((f) => f.contains('anonymous'))), isTrue);
    await mode.end();
    await moment();
    expect(files().where((f) => f.contains('anonymous')), isEmpty);
    expect(c.read(downloadsProvider).progress, isEmpty);
    expect(rig.savedQueue, isEmpty);
  });

  playing('a download from before carries on through it and stays', () async {
    final (c, mode) = await app();
    final n = c.read(downloadsProvider.notifier);
    final answer = rig.answer;
    final held = <HttpRequest>[];
    rig.answer = (r) => r.uri.path.contains('stream') || r.uri.path.contains('download') ? held.add(r) : answer(r);
    await n.download(DownloadRig.songs(1));
    expect(await until(() => held.isNotEmpty), isTrue);
    await mode.start();
    held.forEach(answer);
    expect(await until(() => n.has('q0')), isTrue);
    await mode.end();
    expect(n.has('q0'), isTrue);
    expect(File(c.read(downloadsProvider).files['q0']!).existsSync(), isTrue);
  });

  playing('closed in the middle of it: the next start deletes what it downloaded', () async {
    final (c, mode) = await app();
    final n = c.read(downloadsProvider.notifier);
    await mode.start();
    await n.download(DownloadRig.songs(1));
    expect(await until(() => n.has('q0')), isTrue);
    final file = c.read(downloadsProvider).files['q0']!;
    endAnonymous(); // (the app is gone, and with it what was only in memory)
    c.dispose();
    expect(prefs.getBool('anonymousLeftovers'), isTrue);

    await deleteAnonymousLeftovers();
    expect(File(file).existsSync(), isFalse);
    expect(prefs.containsKey('anonymousLeftovers'), isFalse);
    await FileDownloader().resetUpdates();
    final again = await rig.app();
    expect(again.read(downloadsProvider).files, isEmpty);
    expect(await libraryDb.downloads(), isEmpty);
  });

  playing('quitting in it deletes what it downloaded and saves nothing', () async {
    final (c, mode) = await app();
    final n = c.read(downloadsProvider.notifier);
    await audioHandler.playSongs(DownloadRig.songs(2, id: 'b'));
    await mode.start();
    final was = disk();
    await audioHandler.playSongs(DownloadRig.songs(2));
    await n.download(DownloadRig.songs(1));
    expect(await until(() => n.has('q0')), isTrue);
    await mode.quit();
    await audioHandler.saveNow();
    expect(files().where((f) => f.contains('anonymous')), isEmpty);
    expect(disk(), was);
    expect(keptPrefs.containsKey('anonymousLeftovers'), isFalse);
  });

  playing('the system, and every program that reads it there, sees no song', () async {
    final (_, mode) = await app();
    final system = QuietHandler(audioHandler, hidePlaying: true), tray = QuietHandler(audioHandler);
    final shown = <String?>[], states = <bool>[];
    await audioHandler.playSongs(DownloadRig.songs(2, id: 'b'));
    await moment();
    expect((system.mediaItem.value?.title, system.playbackState.value.playing), ('Song b0', true));
    expect(system.queue.value, hasLength(2));

    await mode.start();
    final subs = [
      system.mediaItem.listen((m) => shown.add(m?.title)),
      system.playbackState.listen((s) => states.add(s.playing)),
    ];
    await audioHandler.playSongs(DownloadRig.songs(3));
    await moment();
    audio.main.next();
    await moment();
    expect(audioHandler.mediaItem.value?.title, 'Song q1'); // Encore's own pages do
    expect(shown.toSet().difference({'Anonymous mode', null}), isEmpty);
    expect(states.toSet(), {false}); // not even that something plays
    expect(system.playbackState.value.processingState, AudioProcessingState.idle);
    expect(system.queue.value, isEmpty);
    expect(system.mediaItem.value?.artUri, isNull);
    expect(await system.getChildren(AudioService.recentRootId), isEmpty);
    // the tray's button still knows which of the two it is, and says no song either
    expect((tray.playbackState.value.playing, tray.mediaItem.value?.title), (true, 'Anonymous mode'));
    // one media key for both: "play" pauses what it doesn't know is playing
    await system.play();
    expect(audioHandler.player.playing, isFalse);
    unawaited(system.play()); // (done when the music stops)
    await moment(300);
    expect(audioHandler.player.playing, isTrue);

    await mode.end();
    expect(await until(() => system.mediaItem.value?.title == 'Song b0'), isTrue);
    expect(shown.toSet().difference({'Anonymous mode', 'Song b0', null}), isEmpty);
    for (final s in subs) {
      await s.cancel();
    }
  });

  playing('your other devices, a Jam and a speaker are off in it', () async {
    final (c, mode) = await app();
    await prefs.setBool('connectDevices', true);
    c.invalidate(devicesProvider);
    c.listen(devicesProvider, (_, _) {});
    await moment(300);
    await mode.start();
    await moment(300);
    told.clear();
    await c.read(devicesProvider.notifier).publish();
    await c.read(jamProvider.notifier).start();
    await moment();
    expect(told, isEmpty);
    expect(c.read(jamProvider).active, isFalse);
  });

  test('the server is only asked things: what is not known to only ask is held back', () {
    for (final m in ['getAlbum', 'search3', 'ping', 'getLyricsBySongId', 'deviceBye', 'jamEnd']) {
      expect(SubsonicClient.onlyAsks(m), isTrue, reason: m);
    }
    for (final m in [
      'scrobble', 'star', 'unstar', 'setRating', 'savePlayQueue', 'createPlaylist', 'updatePlaylist', 'deletePlaylist', //
      'deviceSync', 'jamStart', 'createBookmark', 'createShare', 'aCallFromNextYear',
    ]) {
      expect(SubsonicClient.onlyAsks(m), isFalse, reason: m);
    }
    expect(SubsonicClient.onlyAsks('lookupSongs', {'fetch': true}), isFalse);
    expect(SubsonicClient.onlyAsks('lookupSongs', {'id': 'x'}), isTrue);
    expect(SubsonicClient.onlyAsks('reportPlayback', {'state': 'playing'}), isFalse);
  });

  test('the settings on the disk stay as they are; what the device itself needs is saved', () async {
    SharedPreferences.setMockInitialValues({'a': 'old', 'gone': 1, 'list': ['x']});
    SharedPreferences.resetStatic();
    prefs = await SharedPreferences.getInstance();
    final own = prefs;
    beginAnonymous();
    await prefs.setString('a', 'new');
    await prefs.remove('gone');
    await prefs.setStringList('b', ['1']);
    await prefs.setBool('windowMaximized', true);
    expect((prefs.getString('a'), prefs.containsKey('gone')), ('new', false));
    expect(prefs.getStringList('b'), ['1']);
    expect(prefs.getKeys(), {'a', 'list', 'b', 'windowMaximized'});
    expect((own.getString('a'), own.getInt('gone'), own.containsKey('b')), ('old', 1, false));
    expect(own.getBool('windowMaximized'), isTrue);
    endAnonymous();
    expect(identical(prefs, own), isTrue);
    expect(prefs.getString('a'), 'old');
  });
}
