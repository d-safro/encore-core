// A cover changed on the server shows in the app; an artist's popular songs say who they're by; an artist
// card's hover box hugs it.
import 'dart:io';
import 'dart:typed_data';

import 'package:encore_core/data/artist_extra.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:file/file.dart' as fs;
import 'package:file/local.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

/// The picture cache, as files in a folder: only what [recheckCover] uses.
class _FolderCache implements BaseCacheManager {
  _FolderCache(this.dir);
  final Directory dir;
  final files = <String, File>{};

  @override
  Future<FileInfo?> getFileFromCache(String key, {bool ignoreMemCache = false}) async {
    final f = files[key];
    return f == null ? null : FileInfo(const LocalFileSystem().file(f.path), FileSource.Cache, DateTime.now().add(const Duration(days: 30)), key);
  }

  @override
  Future<fs.File> putFile(String url, Uint8List fileBytes,
      {String? key, String? eTag, Duration maxAge = const Duration(days: 30), String fileExtension = 'file'}) async {
    final f = File('${dir.path}/${files.length}.$fileExtension')..writeAsBytesSync(fileBytes);
    files[key ?? url] = f;
    return const LocalFileSystem().file(f.path);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

List<int> picture(int seed) => [0xFF, 0xD8, 0xFF, for (var i = 0; i < 300; i++) (i * seed) % 256];

void main() {
  late Directory dir;
  late _FolderCache cache;
  final url = Uri.parse('http://server/rest/getCoverArt?id=al-1&size=200');
  setUp(() {
    dir = Directory.systemTemp.createTempSync('covers');
    cache = _FolderCache(dir);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  File shownFile(List<int> bytes, {Duration age = Duration.zero}) {
    final f = File('${dir.path}/shown.jpg')..writeAsBytesSync(bytes);
    f.setLastModifiedSync(DateTime.now().subtract(age));
    return f;
  }

  Future<File?> recheck(File shown, List<int> server, {int status = 200}) {
    var asked = 0;
    return http.runWithClient(() async {
      final f = await recheckCover(cache, 'k', url, shown);
      return f;
    }, () => MockClient((req) async {
      asked++;
      expect(asked, 1);
      return http.Response.bytes(server, status);
    }));
  }

  test('a cover replaced on the server (same id) comes back as the new picture, after a day', () async {
    final old = shownFile(picture(3), age: const Duration(days: 2));
    cache.files['k'] = old;
    final got = await recheck(old, picture(7));
    expect(got, isNotNull);
    expect(got!.readAsBytesSync(), picture(7));
    expect(cache.files['k']!.readAsBytesSync(), picture(7)); // and it's what the cache holds now
  });

  test('the same picture: nothing changes, but it counts as checked for another day', () async {
    final old = shownFile(picture(3), age: const Duration(days: 2));
    cache.files['k'] = old;
    expect(await recheck(old, picture(3)), isNull);
    final again = cache.files['k']!;
    expect(again.path, isNot(old.path)); // a fresh entry: not asked again today
    var asked = false;
    await http.runWithClient(() => recheckCover(cache, 'k', url, again), () => MockClient((_) async {
      asked = true;
      return http.Response('', 200);
    }));
    expect(asked, isFalse);
  });

  test('a picture checked within the day: the server isn\'t asked', () async {
    final now = shownFile(picture(3));
    cache.files['k'] = now;
    var asked = false;
    final got = await http.runWithClient(() => recheckCover(cache, 'k', url, now), () => MockClient((_) async {
      asked = true;
      return http.Response('', 200);
    }));
    expect(got, isNull);
    expect(asked, isFalse);
  });

  test('a copy kept with the downloads (nothing in the cache) is checked', () async {
    final kept = shownFile(picture(3));
    expect((await recheck(kept, picture(9)))!.readAsBytesSync(), picture(9));
  });

  test('an error or "no cover" from the server never replaces the picture shown', () async {
    final old = shownFile(picture(3), age: const Duration(days: 2));
    cache.files['k'] = old;
    expect(await recheck(old, picture(7), status: 500), isNull);
    expect(await recheck(old, '{"subsonic-response":{"status":"failed"}}'.codeUnits.followedBy(List.filled(80, 32)).toList()), isNull);
    expect(cache.files['k']!.path, old.path);
  });

  test('popular songs credit every main artist (a sample or a duet isn\'t another artist\'s song here)', () {
    Map song(String main, List<(String, String)> contributors) => {
      'artist': {'name': main},
      'contributors': [for (final (n, r) in contributors) {'name': n, 'role': r}],
    };
    expect(deezerCredits(song('Mac Miller', [('Mac Miller', 'Main'), ('Empire Of The Sun', 'Main')]), 'x'),
        'Mac Miller, Empire Of The Sun');
    expect(deezerCredits(song('Empire Of The Sun', [('Empire Of The Sun', 'Main')]), 'x'), 'Empire Of The Sun');
    expect(deezerCredits(song('A', [('A', 'Main'), ('B', 'Featured')]), 'x'), 'A'); // only main artists
    expect(deezerCredits(song('A', []), 'x'), 'A'); // no contributors in the answer
    expect(deezerCredits({}, 'Fallback'), 'Fallback');
  });

  testWidgets('an artist card on a shelf: the hover box hugs the picture and name, centred, top edge inside the row',
      (t) async {
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
          body: Shelf(title: 'Sounds like', height: 160, children: [
            ArtistCircleCard(name: 'Panchiko', cover: '', onTap: () {}),
            ArtistCircleCard(name: 'Dr. Ambrose & The Midnight Orchestra', cover: '', onTap: () {}),
          ]),
        ),
      ),
    ));
    final row = t.getRect(find.byType(ListView));
    for (final card in [find.byType(ArtistCircleCard).first, find.byType(ArtistCircleCard).last]) {
      final box = t.getRect(find.descendant(of: card, matching: find.byType(Tappable)));
      final pic = t.getRect(find.descendant(of: card, matching: find.byType(Cover)).first);
      final name = t.getRect(find.descendant(of: card, matching: find.byType(Text)).first);
      expect(box.top - 6, greaterThanOrEqualTo(row.top)); // the 6 px the box reaches past it stays in the row
      expect(box.bottom, moreOrLessEquals(name.bottom, epsilon: 0.5)); // ends with the name, not the row
      expect(box.height, lessThan(row.height - 12));
      expect(pic.center.dx, moreOrLessEquals(box.center.dx, epsilon: 0.5)); // the picture is centred
      expect(box.width, t.getSize(card).width); // every card's box as wide as the card
    }
  });
}
