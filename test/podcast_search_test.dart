// Search finds the podcasts you follow: shows by their name or maker, episodes by their title, misspelt or not,
// without a show's name listing every episode it has.
import 'dart:convert';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/podcast_search.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/ui/screens/podcasts.dart' show podcastNamesProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

PodcastChannel _show(String id, String title, String author, List<String> episodes) => PodcastChannel(
  id: id,
  title: title,
  author: author,
  episodes: [
    for (final (i, t) in episodes.indexed)
      PodcastEpisode(id: '$id-$i', channelId: id, title: t, show: title, published: DateTime.utc(2026, 1, 1 + i)),
  ],
);

final _names = PodcastNames([
  _show('pc-1', 'The Listening Room', 'Ada Moreau', [
    'Why cities sound different at night',
    'An interview with a piano tuner',
    'The room where it was recorded',
  ]),
  _show('pc-2', 'Café Society', 'Harbour Radio', ['Interview: the last jazz club', 'Coffee and cities']),
]);

List<String> _shows(String q) => [for (final s in _names.find(q).shows) s.id];
List<String> _episodes(String q) => [for (final e in _names.find(q).episodes) e.id];

class _NoDb extends Fake implements LibraryDb {}

/// What Search has to go by, at first and in the end, when the server answers [answer] (null: an error).
Future<List<PodcastNames>> _given({
  List<PodcastChannel>? answer,
  List<PodcastChannel> kept = const [],
  bool offline = false,
}) async {
  SharedPreferences.setMockInitialValues({
    'podcastCache': jsonEncode({
      'list': [for (final s in kept) s.toJson()..remove('episode')],
      for (final s in kept) 'ch:${s.id}': s.toJson(),
    }),
  });
  prefs = await SharedPreferences.getInstance();
  final c = SubsonicClient(
    const Credentials('https://music.test', 'me', 'pw'),
    httpClient: MockClient(
      (_) async => http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'subsonic-response': answer == null
                ? {'status': 'failed', 'error': {'code': 0, 'message': 'not implemented'}}
                : {'status': 'ok', 'podcasts': {'channel': [for (final s in answer) s.toJson()]}},
          }),
        ),
        200,
      ),
    ),
  );
  final box = ProviderContainer(
    overrides: [
      clientProvider.overrideWithValue(c),
      offlineProvider.overrideWithValue(offline),
      repoProvider.overrideWith((ref) => Repo(c, _NoDb(), offline, const Settings())),
    ],
  );
  final seen = <PodcastNames>[];
  box.listen(podcastNamesProvider, (_, v) {
    if (v.hasError) fail('${v.error}\n${v.stackTrace}');
    if (v.value case final n? when !seen.contains(n)) seen.add(n);
  });
  for (var i = 0; i < 50 && !(seen.lastOrNull?.complete ?? false); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  box.dispose();
  return seen;
}

void main() {
  final room = _show('pc-1', 'The Listening Room', 'Ada Moreau', ['Piano tuner']);
  final cafe = _show('pc-2', 'Café Society', 'Harbour Radio', ['Jazz club']);

  test('the copy on this device answers at once, then the server', () async {
    final seen = await _given(answer: [room, cafe], kept: [room]);
    expect([for (final n in seen) (n.shows.length, n.complete)], [(1, false), (2, true)]);
    expect(seen.first.find('piano').episodes, hasLength(1));
  });

  test('offline: the copy on this device', () async {
    final n = (await _given(kept: [room], offline: true)).single;
    expect(n.find('piano').episodes.single.id, 'pc-1-0');
  });

  test("a server that doesn't do podcasts: none, and no offer to find new ones", () async {
    final n = (await _given()).single;
    expect((n.shows.length, n.supported, n.complete), (0, false, true));
  });

  test('a show by its name, by who makes it, without its accents, and misspelt', () {
    expect(_shows('listening room'), ['pc-1']);
    expect(_names.find('listening room').exact, isTrue);
    expect(_shows('ada moreau'), ['pc-1']);
    expect(_shows('cafe'), ['pc-2']);
    expect(_shows('listning room'), ['pc-1']);
    expect(_names.find('listning room').exact, isFalse); // a guess
  });

  test('an episode by its title, the newer of two first', () {
    expect(_episodes('piano tuner'), ['pc-1-1']);
    expect(_episodes('cities'), ['pc-2-1', 'pc-1-0']);
    expect(_episodes('intervew'), unorderedEquals(['pc-1-1', 'pc-2-0']));
  });

  test("a show's name and a word of the episode's title find that episode", () {
    expect(_episodes('listening room cities'), ['pc-1-0']);
    expect(_shows('listening room cities'), isEmpty);
  });

  test('a word too many still finds the show', () {
    expect(_shows('listening room podcast'), ['pc-1']);
    expect(_episodes('listening room podcast'), isEmpty);
  });

  test("a show's name alone doesn't list every episode, only those called that", () {
    expect(_episodes('ada moreau'), isEmpty);
    expect(_episodes('room'), ['pc-1-2']);
  });

  test('nothing for an empty search, for words that are nowhere, or for the filters about music', () {
    for (final q in ['', '   ', 'zzyzx', 'artist:ada', 'lyrics: cities', 'year:2026 cities']) {
      expect(_names.find(q).isEmpty, isTrue, reason: q);
    }
  });

  test('many episodes are searched fast enough to do while drawing', () {
    final many = PodcastNames([
      for (var s = 0; s < 20; s++)
        _show('pc-$s', 'Show number $s', 'Maker $s', [for (var e = 0; e < 500; e++) 'Episode $e about subject ${e * s % 997}']),
    ]);
    many.find('subject');
    final sw = Stopwatch()..start();
    expect(many.find('episode subject').episodes, hasLength(50));
    // ignore: avoid_print
    print('10,000 episodes: ${sw.elapsedMilliseconds} ms');
  });
}
