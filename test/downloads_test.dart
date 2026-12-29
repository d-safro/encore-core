// The songs kept on this device: the queue, taking songs off again, and what happens while both go on.
import 'dart:io';

import 'package:encore_core/core/settings.dart';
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
}
