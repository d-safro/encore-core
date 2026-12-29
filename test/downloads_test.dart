// The songs kept on this device: the queue, taking songs off again, and what happens while both go on.
import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/audiobooks.dart';
import 'package:encore_core/data/book_downloads.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/keep_awake.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/download_rig.dart';

void main() {
  late DownloadRig rig;
  setUp(() async => rig = await DownloadRig.start());
  tearDown(() => rig.stop());
  const until = DownloadRig.until;

  // 30 s at 160 kbps is 600 KB; more than 845 KB counts as bigger than the quality makes it
  const big = Song(id: 's1', title: 'Pluck', artist: 'A', duration: 30, suffix: 'flac');

  test("a song that doesn't get smaller keeps its file when it's made smaller again, and isn't offered again", () async {
    rig.answer = (r) => DownloadRig.song(r, size: 1000 * 1024);
    final c = await rig.app();
    final n = c.read(downloadsProvider.notifier);
    await n.download([big]);
    expect(await until(() => n.has('s1')), isTrue);
    String file() => c.read(downloadsProvider).files['s1']!;
    Future<void> shrink(List<(List<Song>, String, int)> l) async {
      await n.shrink(l);
      expect(await until(() => n.shrinking.value == null), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }

    final offered = await n.oversized();
    expect(offered, hasLength(1));
    await shrink(offered);
    expect(file(), endsWith('s1-160.opus'));
    expect(File(file()).existsSync(), isTrue);
    await shrink([([big], file(), 1000 * 1024)]);
    expect(File(file()).existsSync(), isTrue);
    expect(await n.oversized(), isEmpty); // it won't get smaller than this
  });

  test('asked twice to make a song smaller before the first copy came: the copy stays', () async {
    rig.answer = (r) async {
      if (rig.asked.length == 1) return DownloadRig.song(r, size: 3000 * 1024);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      DownloadRig.song(r);
    };
    final c = await rig.app();
    final n = c.read(downloadsProvider.notifier);
    await n.download([big]);
    expect(await until(() => n.has('s1')), isTrue);
    final offered = await n.oversized();
    await n.shrink(offered);
    await n.shrink(offered);
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(File(c.read(downloadsProvider).files['s1']!).lengthSync(), 600 * 1024);
  });

  test("a song's file isn't deleted at the start for a list an older Encore left, one that was replaced is", () async {
    final dir = Directory('${rig.tmp.path}/music/a')..createSync(recursive: true);
    final has = File('${dir.path}/s1-160.opus')..writeAsBytesSync(List.filled(20000, 1));
    final old = File('${dir.path}/s1.opus')..writeAsBytesSync(List.filled(30000, 1));
    await libraryDb.addDownload(big, has.path, 20000);
    await prefs.setStringList('deleteLater', [has.path, old.path]);
    final c = await rig.app();
    expect(c.read(downloadsProvider).files, {'s1': has.path});
    expect((has.existsSync(), old.existsSync()), (true, false));
  });

  test("a song asked for and never answered doesn't hold up the rest for good", () async {
    var held = 0;
    rig.answer = (r) {
      if (held < 3) {
        held++; // the server's computer went away: the connection stays, nothing comes
        return;
      }
      DownloadRig.song(r);
    };
    final c = await rig.app();
    final n = c.read(downloadsProvider.notifier);
    await n.download(DownloadRig.songs(5));
    expect(await until(() => held == 3), isTrue);
    c.read(settingsProvider.notifier).update({'offlineMode': true});
    await Future<void>.delayed(const Duration(seconds: 1));
    c.read(settingsProvider.notifier).update({'offlineMode': false});
    expect(await until(() => c.read(downloadsProvider).files.length == 5), isTrue);
  });

  test("removing everything also calls off the songs still waiting, and switches the collections off", () async {
    rig.answer = (r) async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      DownloadRig.song(r);
    };
    final c = await rig.app();
    final n = c.read(downloadsProvider.notifier);
    await n.pin('library', DownloadRig.songs(20));
    expect(await until(() => c.read(downloadsProvider).files.length >= 3), isTrue);
    await n.removeAll();
    expect(rig.savedQueue, isEmpty);
    await Future<void>.delayed(const Duration(seconds: 1));
    final now = c.read(downloadsProvider);
    expect([...now.files.keys, ...now.progress.keys, ...now.pins], isEmpty);
    expect(n.queued, 0);
    expect(await libraryDb.downloads(), isEmpty);
    expect(Directory('${rig.tmp.path}/music/a').listSync(), isEmpty);
  });

  for (final (what, code, message) in [
    ('the login', 40, 'Wrong username or password'),
    ('the login for a while', 40, 'Too many wrong passwords. Try again in a few minutes.'),
    ('with a database error', 0, 'Server error (database)'),
  ]) {
    test('songs waiting to download are kept when the server refuses $what', () async {
      var refuses = true;
      rig.answer = (r) {
        if (!refuses) return DownloadRig.song(r);
        r.response.write(
          '{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":$code,"message":"$message"}}}',
        );
        r.response.close();
      };
      final c = await rig.app();
      final n = c.read(downloadsProvider.notifier);
      await n.download(DownloadRig.songs(12), manual: true);
      expect(await until(() => rig.asked.length >= 3), isTrue);
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(n.queued, 12);
      if (code == 40) expect(rig.asked, hasLength(3)); // the rest wait: servers count wrong passwords
      refuses = false;
      await c.read(serverReachableProvider.notifier).check(); // the login is right again
      n.resume();
      expect(await until(() => c.read(downloadsProvider).files.length == 12), isTrue);
    });
  }

  test("a song that's gone from the server is still given up on", () async {
    rig.answer = (r) {
      r.response.write('{"subsonic-response":{"status":"failed","error":{"code":70,"message":"File not found"}}}');
      r.response.close();
    };
    final n = (await rig.app()).read(downloadsProvider.notifier);
    await n.download(DownloadRig.songs(2));
    expect(await until(() => n.queued == 0), isTrue);
  });

  test("two songs with the same name each have their own file; one an older Encore gave another's gets its own", () async {
    Song intro(int n) => Song(
      id: 'i$n', title: 'Intro', artist: 'A', album: 'Album $n', albumId: 'al$n', track: 1, duration: 60, suffix: 'mp3',
    );
    Song hit(int n) => Song(id: 'h$n', title: 'Hit', artist: 'A', album: 'Album $n', albumId: 'al$n', duration: 200);
    rig.answer = (r) => DownloadRig.song(r, byte: int.tryParse((r.uri.queryParameters['id'] ?? 'x0').substring(1)) ?? 0);
    // as an older Encore left them: i2 playing i1's file, and one recording on two albums
    final dir = Directory('${rig.tmp.path}/music/a')..createSync(recursive: true);
    final first = File('${dir.path}/i1-160.opus')..writeAsBytesSync(List.filled(600 * 1024, 1));
    final shared = File('${dir.path}/h1.opus')..writeAsBytesSync(List.filled(600 * 1024, 1));
    for (final (s, f) in [(intro(1), first), (intro(2), first), (hit(1), shared), (hit(2), shared)]) {
      await libraryDb.addDownload(s, f.path, 600 * 1024);
    }
    final c = await rig.app();
    final n = c.read(downloadsProvider.notifier);
    int plays(String id) => File(c.read(downloadsProvider).files[id]!).readAsBytesSync().first;
    expect(plays('i2'), 1); // (still there until its own arrives)
    await n.download([intro(3)]);
    expect(await until(() => n.queued == 0), isTrue);
    expect([for (var i = 1; i <= 3; i++) plays('i$i')], [1, 2, 3]);
    expect(rig.asked.toSet(), {'i2', 'i3'});
    expect(c.read(downloadsProvider).files['h2'], shared.path);
    expect({for (final (s, path, _) in await libraryDb.downloads()) s.id: path}, c.read(downloadsProvider).files);
  });

  test("a file it shared until its own came stays when another account has it", () async {
    // (from before each account had a folder of its own)
    final path = '${rig.tmp.path}/music/i1.opus';
    await File(path).create(recursive: true);
    await File(path).writeAsBytes(List.filled(600 * 1024, 1));
    const a = Song(id: 'i1', title: 'Intro', artist: 'A', album: 'One', duration: 60);
    const b = Song(id: 'i2', title: 'Intro', artist: 'A', album: 'Two', duration: 60);
    final other = await LibraryDb.open(file: 'encore-other.db');
    await other.addDownload(a, path, 1);
    await other.close();
    await libraryDb.addDownload(a, path, 1);
    await libraryDb.addDownload(b, path, 0);
    final c = await rig.app();
    final n = c.read(downloadsProvider.notifier);
    await n.remove(['i1']);
    n.resume();
    expect(await until(() => n.queued == 0), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(c.read(downloadsProvider).files['i2'], endsWith('a/i2.opus'));
    expect(prefs.getStringList('deleteLater') ?? const [], isEmpty);
  });

  test('a song that arrives while others are being removed is there', () async {
    final dir = Directory('${rig.tmp.path}/music/a')..createSync(recursive: true);
    final old = DownloadRig.songs(300, id: 'old');
    for (final s in old) {
      final f = File('${dir.path}/${s.id}.opus')..writeAsBytesSync(List.filled(20000, 1));
      await libraryDb.addDownload(s, f.path, 20000);
    }
    final go = Completer<void>();
    rig.answer = (r) async {
      await go.future;
      DownloadRig.song(r);
    };
    final c = await rig.app();
    final n = c.read(downloadsProvider.notifier);
    await n.download(DownloadRig.songs(1, id: 'new'));
    expect(await until(() => rig.asked.isNotEmpty), isTrue);
    final removed = n.remove([for (final s in old) s.id]);
    go.complete();
    await removed;
    expect(await until(() => n.queued == 0), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final now = c.read(downloadsProvider);
    expect(now.files.keys, ['new0']);
    expect(now.progress, isEmpty);
    expect([for (final (s, _, _) in await libraryDb.downloads()) s.id], ['new0']);
    expect(dir.listSync().map((f) => f.uri.pathSegments.last), ['new0.opus']);
  });

  test('a song removed at the moment it arrives stays off the device', () async {
    final c = await rig.app();
    final n = c.read(downloadsProvider.notifier);
    for (var ms = 0; ms < 40; ms += 2) {
      await n.download(DownloadRig.songs(1));
      final had = rig.asked.length;
      await until(() => rig.asked.length > had);
      await Future<void>.delayed(Duration(milliseconds: ms ~/ 2));
      await n.remove(['q0']);
      expect(await until(() => n.queued == 0), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(c.read(downloadsProvider).files, isEmpty, reason: 'removed ${ms ~/ 2} ms after it was asked for');
      expect(await libraryDb.downloads(), isEmpty);
    }
  });

  test("taking off a song that's still on its way leaves its copy on another album waiting", () async {
    final go = Completer<void>();
    rig.answer = (r) async {
      await go.future;
      DownloadRig.song(r);
    };
    final c = await rig.app();
    final n = c.read(downloadsProvider.notifier);
    await n.download(const [
      Song(id: 'a', title: 'Hit', artist: 'A', album: 'Album', duration: 200),
      Song(id: 'b', title: 'Hit', artist: 'A', album: 'Greatest Hits', duration: 200),
    ]);
    await n.remove(['a']);
    go.complete();
    expect(await until(() => n.has('b')), isTrue);
    expect(n.has('a'), isFalse);
  });

  test('switching off a big collection calls its waiting songs off at once', () async {
    final hold = Completer<void>();
    rig.answer = (r) async {
      await hold.future;
      DownloadRig.song(r);
    };
    final c = await rig.app();
    final n = c.read(downloadsProvider.notifier);
    final songs = DownloadRig.songs(3000);
    final dir = Directory('${rig.tmp.path}/music/a')..createSync(recursive: true);
    for (var i = 0; i < 500; i++) {
      File('${dir.path}/other$i.opus').writeAsBytesSync([1]);
    }
    final part = File('${dir.path}/q7.opus.part')..writeAsBytesSync([1]);
    final partOf = File('${dir.path}/q7.opus.part-of')..writeAsStringSync('"a"');
    await n.pin('library', songs);
    expect(await until(() => rig.asked.length == 3), isTrue);
    final t = Stopwatch()..start();
    final off = n.unpin('library', songs);
    await Future<void>.delayed(Duration.zero);
    // (closed now, the next start has nothing to carry on with)
    expect((n.queued, c.read(downloadsProvider).progress.length, rig.savedQueue.length), (0, 0, 0));
    await off;
    expect(t.elapsed, lessThan(const Duration(seconds: 3)));
    expect(part.existsSync() || partOf.existsSync(), isFalse);
    hold.complete();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(rig.asked, hasLength(3)); // nothing asked for just to throw it away
  });

  group('Encore keeps running in the background', () {
    void slowly(HttpRequest r) async {
      if (r.uri.path.contains('ping')) return DownloadRig.song(r);
      r.response.bufferOutput = false;
      try {
        for (var i = 0; i < 6; i++) {
          r.response.add(List.filled(100 * 1024, 1));
          await r.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        await r.response.close();
      } catch (_) {}
    }

    tearDown(() => KeepAwake.patience = const Duration(minutes: 10));

    test('while the server is gone for a moment, until every song is here', () async {
      var gone = false;
      rig.answer = (r) {
        // (gone by the count of songs, not by the clock: all six could have been asked for before it went)
        if (rig.asked.length == 5) gone = true;
        gone ? r.response.detachSocket(writeHeaders: false).then((s) => s.destroy()) : slowly(r);
      };
      final c = await rig.app();
      final n = c.read(downloadsProvider.notifier);
      await n.download(DownloadRig.songs(6));
      expect(await until(() => n.queued == 2 && rig.asked.length == 6), isTrue); // four came, two failed once
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect((n.queued, rig.asked.length), (2, 6));
      expect(rig.toGo.last, 2);
      gone = false;
      n.resume();
      expect(await until(() => n.queued == 0), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(rig.toGo.last, 0);
      expect(rig.toGo.skipWhile((n) => n < 6).skipWhile((n) => n > 0), everyElement(0)); // and not once before
    });

    test('not for a song the server has nothing but an error for, however often it is asked for again', () async {
      rig.answer = (r) {
        if (rig.asked.lastOrNull != 'bad0') return DownloadRig.song(r);
        r.response.write('{"subsonic-response":{"status":"failed","error":{"code":0,"message":"no such file"}}}');
        r.response.close().ignore();
      };
      final c = await rig.app();
      final n = c.read(downloadsProvider.notifier);
      await n.download(DownloadRig.songs(1, id: 'bad'));
      for (var i = 1; i < 4; i++) {
        expect(await until(() => rig.asked.length == i && rig.toGo.lastOrNull == 0, seconds: 3), isTrue, reason: 'try $i: ${rig.toGo}');
        n.resume(); // (as its next try by itself)
      }
      expect(n.queued, 1);
    });

    test('off Wi-Fi only for a while, and not in offline mode', () async {
      rig.answer = slowly;
      KeepAwake.patience = const Duration(seconds: 1);
      final c = await rig.app();
      final n = c.read(downloadsProvider.notifier);
      Future<void> settle(int ms) => Future.delayed(Duration(milliseconds: ms));
      await n.download(DownloadRig.songs(30));
      await settle(300);
      rig.net.add([ConnectivityResult.mobile]);
      await settle(500);
      expect(rig.toGo.last, n.queued);
      await settle(1500);
      expect(rig.toGo.last, 0);
      expect(n.queued, greaterThan(0));
      rig.net.add([ConnectivityResult.wifi]);
      await settle(300);
      expect(rig.toGo.last, n.queued);
      c.read(settingsProvider.notifier).update({'offlineMode': true});
      await settle(100);
      expect(rig.toGo.last, 0);
    });

    test('for a book and songs together: neither ends it for the other', () async {
      final book = Completer<void>(), song = Completer<void>();
      BookDownloadsNotifier.dir = (id) async => Directory('${rig.tmp.path}/$id');
      rig.answer = (r) async {
        if (!r.uri.path.endsWith('.mp3') && !r.uri.path.contains('stream')) {
          r.response.write(
            r.uri.path.endsWith('/play')
                ? '{"id":"x","audioTracks":[{"startOffset":0,"duration":600,"contentUrl":"/f.mp3","mimeType":"audio/mpeg"}]}'
                : '{"id":"b1","media":{"duration":600,"metadata":{"title":"Dune"}}}',
          );
          return r.response.close().ignore();
        }
        await (r.uri.path.endsWith('.mp3') ? book : song).future;
        DownloadRig.song(r);
      };
      final c = await rig.app();
      final songs = c.read(downloadsProvider.notifier);
      Future<void> settle() => Future.delayed(const Duration(milliseconds: 300));
      final done = c
          .read(bookDownloadsProvider.notifier)
          .download(AbsAccount(rig.base, 'tok'), const Book(id: 'b1', title: 'Dune', duration: 600));
      await settle();
      expect(rig.toGo.last, 1);
      songs.resume(); // as when Encore is opened again
      expect(rig.toGo.last, 1);
      await songs.download(DownloadRig.songs(2));
      expect(rig.toGo.last, 3);
      book.complete();
      await done;
      expect(c.read(bookDownloadsProvider).kept, contains('b1'));
      expect(rig.toGo.last, 2);
      song.complete();
      expect(await until(() => songs.queued == 0), isTrue);
      await settle();
      expect(rig.toGo.last, 0);
    });
  });
}
