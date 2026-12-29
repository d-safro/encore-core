import 'dart:convert';

import 'package:encore_core/data/artist_extra.dart';
import 'package:encore_core/data/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  /// The albums on an artist's page when Deezer lists these.
  Future<List<Album>> page(List<String> titles) async {
    final deezer = MockClient((r) async => http.Response.bytes(
          utf8.encode(jsonEncode({
            'data': switch (r.url.path) {
              '/search/artist' => [{'id': 1, 'name': 'X'}],
              '/artist/1/albums' => [
                for (final (i, t) in titles.indexed)
                  {'id': i, 'title': t, 'record_type': 'album', 'release_date': '${2020 - i}-01-01'},
              ],
              _ => const [],
            },
          })),
          200,
        ));
    final e = await http.runWithClient(() => fetchArtistExtra('X'), () => deezer);
    return [for (final (a, _) in e.albums) a];
  }

  Future<List<String>> names(List<String> titles) async =>
      [for (final a in await page(titles)) a.name.replaceFirst('⬇', '').trim()];

  test("albums whose names differ only in brackets, or are only signs, are all on the artist's page", () async {
    for (final all in [
      ["1989 (Taylor's Version)", '1989'],
      ['Weezer (Black Album)', 'Weezer (Teal Album)', 'Weezer'],
      ['-', '=', '÷', '+'],
      ['Alive', 'Alive (Live)'],
    ]) {
      expect(await names(all), all);
    }
  });

  test('the same album twice, or in another edition, is there once', () async {
    expect(await names(['Red', 'Red', 'Red (Deluxe Edition)', 'Red [2012 Remaster]', 'Red (Explicit)']), ['Red']);
    expect(await names(["Red (Taylor's Version)", "Red (Taylor's Version) [Deluxe]"]), ["Red (Taylor's Version)"]);
    expect(await names(['÷', '÷ (Deluxe)']), ['÷']);
  });

  test('your own copy stands for the album it is, not for its namesake', () async {
    Album mine(String name) => Album.fromJson({'id': 'al-$name', 'name': name});
    Future<List<String?>> own(List<String> have, List<String> listed) async =>
        [for (final a in ownCopies([for (final n in have) mine(n)], await page(listed))) a?.name];
    expect(await own(['1989'], ["1989 (Taylor's Version)", '1989']), [null, '1989']);
    expect(await own(['1989 (Deluxe)'], ["1989 (Taylor's Version)", '1989']), [null, '1989 (Deluxe)']);
    expect(await own(['÷'], ['÷', '=']), ['÷', null]);
    expect(await own(['Frozen'], ['Frozen (Songs from the Film)']), ['Frozen']); // there's only one it could be
    expect(await own(['Weezer'], ['Weezer (Teal Album)', 'Weezer (Black Album)']), [null, null]);
  });
}
