// A heart you changed here and then on another device: what the server says since is what's shown (heartsProvider
// only stands in for lists loaded before the change here).
import 'dart:async';
import 'dart:convert';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoDb extends Fake implements LibraryDb {}

void main() {
  late ProviderContainer c;
  late Set<String> liked; // on the server
  Completer<void>? hold;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    liked = {};
    hold = null;
    Map<String, Object?> song(String id) => {'id': id, 'title': id, if (liked.contains(id)) 'starred': '2026-01-01T00:00:00Z'};
    c = ProviderContainer(overrides: [
      offlineProvider.overrideWithValue(false),
      dbProvider.overrideWithValue(_NoDb()),
      clientProvider.overrideWithValue(SubsonicClient(
        const Credentials('https://music.test', 'me', 'pw'),
        httpClient: MockClient((req) async {
          final body = jsonEncode({
            'subsonic-response': {
              'status': 'ok',
              'album': {'id': 'al', 'name': 'Al', 'song': [song('a'), song('b'), {...song('dz-1'), 'title': '⬇ c'}]},
              'starred2': {'song': [for (final id in liked) song(id)]},
            },
          });
          await hold?.future;
          return http.Response.bytes(utf8.encode(body), 200);
        }),
      )),
    ]);
    addTearDown(c.dispose);
  });

  void heart(String id, bool on) => c.read(heartsProvider.notifier).set(id, on);
  Future<Map<String, bool>> album() async => {
    for (final s in (await c.read(repoProvider).album('al')).songs) s.id: c.read(heartsProvider)[s.id] ?? s.starred,
  };

  test('taken off, or given, on another device: shown as the server has it now', () async {
    heart('a', true);
    heart('b', false);
    liked = {'b'};
    expect(await album(), containsPair('a', false));
    expect(await album(), containsPair('b', true));
    // the same from the list of everything you like, which doesn't name the ones you don't
    heart('a', true);
    liked = {'b'};
    await c.read(repoProvider).starred();
    expect(c.read(heartsProvider)['a'], isFalse);
  });

  test("an answer asked for before the change here doesn't undo it", () async {
    hold = Completer<void>();
    final before = album();
    await Future<void>.delayed(Duration.zero);
    heart('a', true);
    hold!.complete();
    expect(await before, containsPair('a', true));
  });

  test("a heart on a song that's still to come stays: the lists don't say it", () async {
    heart('dz-1', true);
    final s = Song.fromJson({'id': 'dz-1', 'title': '⬇ c'});
    expect(s.isLookup, isTrue);
    expect(await album(), containsPair('dz-1', true));
    await c.read(repoProvider).starred();
    expect(c.read(heartsProvider)['dz-1'], isTrue);
  });
}
