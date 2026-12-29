// Play on an artist's page, on a pretend server that takes its time. Run as the phone (see test/support/phone_rig.dart).
import 'dart:convert';

import 'package:encore_core/data/artist_extra.dart' show ArtistExtra;
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../support/phone_rig.dart';

/// 12 albums by one artist, each asked for apart ([albums]) and 300 ms on its way.
class _Slow {
  final albums = <String>[];
  bool away = false;
  late final client = SubsonicClient(
    const Credentials('https://music.example.test', 'demo', 'demo'),
    httpClient: MockClient((req) async {
      final m = req.url.pathSegments.last.replaceAll('.view', '');
      final q = {...req.url.queryParameters, if (req.method == 'POST') ...Uri.splitQueryString(req.body)};
      Map<String, dynamic>? body;
      if (m == 'getAlbum') {
        albums.add(q['id']!);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (away) return http.Response('{"subsonic-response":{"status":"failed","error":{"code":0,"message":"Broken"}}}', 200);
      } else if (m == 'getArtist') {
        body = {
          'artist': {
            'id': 'ar0',
            'name': 'Marisol Vega',
            'album': q['id'] == 'dz-r-5'
                ? [{'id': 'dz-a-7', 'name': '⬇ Whole', 'artist': 'Marisol Vega'}]
                : [for (var i = 0; i < 12; i++) albumJson(i)],
          },
        };
      }
      body ??= answer(m, q);
      return http.Response(
        jsonEncode({'subsonic-response': {'status': 'ok', 'version': '1.16.1', ...body}}),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    }),
  );
}

/// Notes what it's asked to play.
class _Noting extends EncoreAudioHandler {
  _Noting(super.container);
  final played = <List<String>>[];
  @override
  Future<void> playSongs(
    List<Song> songs, {
    int index = 0,
    bool shuffle = false,
    bool allowLookup = false,
    Song? radio,
    PlayContext? context,
    String? source,
    bool keepQueued = true,
    Duration? position,
  }) async => played.add([for (final s in songs) s.id]);
}

const _top = ArtistExtra(top: [
  Song(id: 'dz-t-1', title: '⬇ Hit one', artist: 'Marisol Vega', lookup: LookupState.available),
  Song(id: 'dz-t-2', title: '⬇ Hit two', artist: 'Marisol Vega', lookup: LookupState.available),
]);

void main() {
  setUpAll(setUpPhoneRig);

  final play = find.descendant(of: find.byType(PlayButtons), matching: find.byType(FilledButton));
  _Noting note(WidgetTester t) =>
      audioHandler = _Noting(ProviderScope.containerOf(t.element(find.byType(PlayButtons))));

  testWidgets("Play shows it's busy, asks for a few albums at a time, and a second tap changes nothing", (t) async {
    if (!asPhone) return;
    final server = _Slow();
    await pumpPhone(t, '/artist/ar0', client: server.client);
    final player = note(t);
    await t.tap(play);
    await t.pump(const Duration(milliseconds: 100));
    expect(server.albums, hasLength(greaterThan(3)), reason: 'one after another');
    expect(find.descendant(of: play, matching: find.byType(CircularProgressIndicator)), findsOneWidget);
    await t.tap(play);
    await t.tap(find.byTooltip('Shuffle'));
    await t.pump(const Duration(seconds: 1));
    await settle(t);
    expect(server.albums, hasLength(12));
    expect(player.played, hasLength(1));
    // the whole of it, the newest album first
    expect(player.played.single, hasLength([for (var i = 0; i < 12; i++) 8 + i % 6].reduce((a, b) => a + b)));
    expect(player.played.single.first, 's11-0');
    expect(find.descendant(of: play, matching: find.byIcon(Icons.play_arrow_rounded)), findsOneWidget);
  });

  testWidgets("Play says why when the songs can't be had", (t) async {
    if (!asPhone) return;
    final server = _Slow()..away = true;
    await pumpPhone(t, '/artist/ar0', client: server.client);
    final player = note(t);
    await t.tap(play);
    await t.pump(const Duration(seconds: 1));
    await settle(t);
    expect(player.played, isEmpty);
    expect(find.textContaining('Broken'), findsOneWidget);
    expect(find.descendant(of: play, matching: find.byIcon(Icons.play_arrow_rounded)), findsOneWidget);
  });

  testWidgets('an artist you have nothing of: Play plays the Popular songs', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/artist/dz-r-5', client: _Slow().client, serverKind: 'conductor', extra: _top);
    final player = note(t);
    await t.tap(play);
    await settle(t);
    expect(player.played, [['dz-t-1', 'dz-t-2']]);
  });

  testWidgets("and there's no Play when those aren't got by themselves", (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/artist/dz-r-5', client: _Slow().client, serverKind: 'conductor', extra: _top, settings: {'autoGetSongs': false});
    expect(play, findsNothing);
    expect(find.byTooltip('Shuffle'), findsNothing);
    expect(find.byTooltip('Artist radio'), findsNothing);
    expect(find.byTooltip('Share'), findsOneWidget);
  });

  testWidgets('a list with nothing to play leaves what is playing as it is', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/home');
    audioHandler.playSource = 'album:al1';
    await audioHandler.playSongs(const [], source: 'artist:dz-r-5');
    expect(audioHandler.playSource, 'album:al1', reason: "the artist's Play would turn into a Pause for other music");
  });
}
