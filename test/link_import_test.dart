import 'dart:convert';

import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/link_import.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/ui/link_import_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

/// What Conductor answers (docs/api/encore.import.md), as far as a link needs it.
Map<String, dynamic> _import(String status, {List<Map<String, dynamic>> lists = const [], String? error, int missing = 0}) => {
  'id': 'b1',
  'status': status,
  'error': error,
  'from': 'link',
  'link': 'spotify:playlist:abc',
  'report': status == 'reading'
      ? <String, dynamic>{}
      : {
          'changes': {'lists': lists, 'albums': 0},
          'found': {'albumSongs': 0},
          'matched': {'albumSongs': 0},
          'missingTotal': missing,
          'missing': [
            for (var i = 0; i < missing; i++) {'artist': 'The Beatles', 'title': 'Taxman $i'},
          ],
          'notes': ['Only the first 100 songs could be read without a Spotify sign-in on the server.'],
        },
};

const _linked = {
  'playlist': [
    {
      'playlistId': 'p9',
      'name': 'Road trip',
      'service': 'spotify',
      'serviceName': 'Spotify',
      'url': 'https://open.spotify.com/playlist/abc',
      'title': 'Road Trip 2026',
      'songs': 12,
      'have': 9,
      'waiting': 2,
      'notFound': 1,
      'askMissing': true,
      'keepSynced': true,
      'synced': 1797400000000,
      'syncing': false,
      'error': null,
    },
    {'playlistId': '', 'name': 'broken'},
  ],
  'service': [
    {'id': 'spotify', 'name': 'Spotify', 'ready': true, 'note': ''},
    {'id': 'apple', 'name': 'Apple Music', 'ready': true, 'note': ''},
    {'id': 'deezer', 'name': 'Deezer', 'ready': true, 'note': ''},
    {'id': 'tidal', 'name': 'TIDAL', 'ready': false, 'note': 'TIDAL needs its API key'},
  ],
  'canAsk': true,
  'syncHours': 24,
};

/// A pretend server: [answer] gives each call's answer (a status code for a refusal); [asked] keeps the calls.
SubsonicClient _server(List<(String, Map<String, String>)> asked, Object Function(String method, Map<String, String> q) answer) =>
    SubsonicClient(
      const Credentials('http://server', 'me', 'pw'),
      httpClient: MockClient((req) async {
        final method = req.url.pathSegments.last;
        final q = {...req.url.queryParameters, if (req.method == 'POST') ...Uri.splitQueryString(req.body)};
        asked.add((method, q));
        final a = answer(method, q);
        if (a is int) return http.Response('no', a);
        return http.Response.bytes(utf8.encode(jsonEncode({'subsonic-response': {'status': 'ok', ...a as Map<String, dynamic>}})), 200);
      }),
    );

Widget _app(SubsonicClient c, {LinkedPlaylists? linked}) {
  final router = GoRouter(
    routes: [
      GoRoute(path: '/', builder: (_, _) => Scaffold(body: ListView(children: const [LinkImportSection()]))),
      GoRoute(path: '/playlist/:id', builder: (_, s) => Scaffold(body: Text('the playlist ${s.pathParameters['id']}'))),
    ],
  );
  return ProviderScope(
    overrides: [
      clientProvider.overrideWithValue(c),
      if (linked != null) linkedPlaylistsProvider.overrideWith((ref) async => linked),
    ],
    child: MaterialApp.router(routerConfig: router),
  );
}

void main() {
  test('reads the server answers', () {
    final i = LinkImport.fromJson(_import('preview', missing: 2, lists: [
      {'id': '', 'name': 'Road Trip 2026', 'new': true, 'songs': 10, 'missing': 2},
    ]));
    expect((i.id, i.status, i.working, i.failed, i.empty, i.isAlbum), ('b1', 'preview', false, false, false, false));
    expect((i.lists.single.name, i.lists.single.isNew, i.lists.single.songs, i.lists.single.missing), ('Road Trip 2026', true, 10, 2));
    expect(i.missing.first, ('The Beatles', 'Taxman 0'));
    expect(i.notes.single, contains('first 100'));
    expect(LinkImport.fromJson(_import('reading')).working, isTrue);

    final album = LinkImport.fromJson({
      'id': 'b2',
      'status': 'preview',
      'report': {'changes': {'lists': [], 'albums': 1}, 'found': {'albumSongs': 11}, 'matched': {'albumSongs': 4}},
    });
    expect((album.isAlbum, album.albumSongs, album.albumSongsHere, album.albums), (true, 11, 4, 1));

    final l = LinkedPlaylists.fromJson(_linked);
    expect(l.playlists.single.name, 'Road trip'); // one with no playlist: left out
    expect(l.of('p9')?.keepSynced, isTrue);
    expect(l.of('nope'), isNull);
    expect((l.canAsk, l.syncHours, l.supported), (true, 24, true));
    expect(l.names, 'Spotify, Apple Music or Deezer'); // TIDAL has no key on this server
    expect(const LinkedPlaylists().names, 'Spotify, Apple Music, Deezer or TIDAL');
    expect(linkedLine(l.playlists.single, DateTime.fromMillisecondsSinceEpoch(1797400000000 + 3 * 3600 * 1000)),
        'Spotify · updated 3 h ago · kept up to date');
    expect(linkedLine(const LinkedPlaylist(serviceName: 'Deezer', error: 'the playlist is private now')),
        "Couldn't update: the playlist is private now");
  });

  test('a server that doesn\'t read links: not supported, no error', () async {
    for (final refusal in [404, {'status': 'failed', 'error': {'code': 70, 'message': 'not found'}}]) {
      final box = ProviderContainer(overrides: [clientProvider.overrideWithValue(_server([], (_, _) => refusal))]);
      addTearDown(box.dispose);
      expect((await box.read(linkedPlaylistsProvider.future)).supported, isFalse);
    }
    final none = ProviderContainer(overrides: [clientProvider.overrideWithValue(null)]);
    addTearDown(none.dispose);
    expect((await none.read(linkedPlaylistsProvider.future)).supported, isFalse);
  });

  test('waits while the server reads the link, and sends what you chose', () async {
    final asked = <(String, Map<String, String>)>[];
    var reads = 0;
    final c = _server(asked, (m, q) => switch (m) {
      'importLink' => {'import': _import('reading')},
      'getImport' => {'import': _import(++reads < 3 ? 'reading' : 'preview')},
      'startImport' => {'import': _import('done')},
      _ => <String, dynamic>{},
    });
    final first = await c.importLink('https://open.spotify.com/playlist/abc?si=1');
    expect(first.working, isTrue);
    final read = await c.waitForImport(first, every: Duration.zero);
    expect((read.status, reads), ('preview', 3));
    expect(asked.first.$2['url'], 'https://open.spotify.com/playlist/abc?si=1');

    await c.startLinkImport('b1', getMissing: true, keepSynced: true);
    expect(asked.last.$1, 'startImport');
    expect((asked.last.$2['askMissing'], asked.last.$2['keepSynced'], asked.last.$2['kinds']), ('all', 'true', 'playlists,albums'));
    await c.startLinkImport('b1', getMissing: false);
    expect((asked.last.$2['askMissing'], asked.last.$2.containsKey('keepSynced')), ('0', false));

    await c.updateLinkedPlaylist('p9', sync: true);
    expect((asked.last.$1, asked.last.$2['id'], asked.last.$2['sync'], asked.last.$2.containsKey('keepSynced')),
        ('updateLinkedPlaylist', 'p9', 'true', false));
  });

  testWidgets('paste a link, see what was found, bring it in, land on the playlist', (tester) async {
    final asked = <(String, Map<String, String>)>[];
    var started = false;
    final c = _server(asked, (m, q) => switch (m) {
      'importLink' => {'import': _import('reading')},
      'getImport' => {
        'import': started
            ? _import('done', lists: [{'id': 'p10', 'name': 'Road Trip 2026', 'new': true, 'songs': 10, 'missing': 2}])
            : _import('preview', missing: 2, lists: [{'id': '', 'name': 'Road Trip 2026', 'new': true, 'songs': 10, 'missing': 2}]),
      },
      'startImport' => () {
        started = true;
        return {'import': _import('running')};
      }(),
      _ => <String, dynamic>{},
    });
    await tester.pumpWidget(_app(c, linked: LinkedPlaylists.fromJson(_linked)));
    await tester.pump();
    expect(find.text('From a link'), findsOneWidget);
    expect(find.textContaining('Spotify, Apple Music or Deezer'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Look')).onPressed, isNull); // nothing to look at yet

    await tester.enterText(find.byType(TextField), ' https://open.spotify.com/playlist/abc ');
    await tester.pump();
    await tester.tap(find.text('Look'));
    await tester.pump();
    expect(find.text('Reading the link…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(asked.first.$2['url'], 'https://open.spotify.com/playlist/abc');
    expect(find.text('Road Trip 2026'), findsOneWidget);
    expect(find.text("A new playlist · 10 songs in your library · 2 you don't have"), findsOneWidget);
    expect(find.text("Songs you don't have (2)"), findsOneWidget);
    expect(find.textContaining('first 100'), findsOneWidget);
    expect(find.text("Get the songs I don't have"), findsOneWidget);
    expect(tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, 'Keep it up to date')).value, isFalse);

    await tester.tap(find.text('Keep it up to date'));
    await tester.pump();
    await tester.tap(find.text('Bring it in'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    final start = asked.firstWhere((a) => a.$1 == 'startImport').$2;
    expect((start['id'], start['askMissing'], start['keepSynced']), ('b1', 'all', 'true'));
    expect(find.text('the playlist p10'), findsOneWidget);
    expect(asked.any((a) => a.$1 == 'deleteImport'), isFalse); // it was brought in: nothing to forget
    expect(tester.takeException(), isNull);
  });

  testWidgets('a link the server can\'t read says why; one looked at and left is forgotten', (tester) async {
    final asked = <(String, Map<String, String>)>[];
    var bad = true;
    final c = _server(asked, (m, q) => switch (m) {
      'importLink' => bad
          ? {'status': 'failed', 'error': {'code': 10, 'message': 'That\'s one song\'s link. Paste a playlist\'s or an album\'s.'}}
          : {'import': _import('preview', lists: [{'id': 'p9', 'name': 'Road trip', 'new': false, 'songs': 12, 'missing': 0}])},
      _ => <String, dynamic>{},
    });
    await tester.pumpWidget(_app(c, linked: LinkedPlaylists.fromJson(_linked)));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'https://open.spotify.com/track/xyz');
    await tester.pump();
    await tester.tap(find.text('Look'));
    await tester.pumpAndSettle();
    expect(find.textContaining("one song's link"), findsOneWidget);

    bad = false;
    await tester.enterText(find.byType(TextField), 'https://open.spotify.com/playlist/abc');
    await tester.pump();
    await tester.tap(find.text('Look'));
    await tester.pumpAndSettle();
    expect(find.text('Updates your playlist · 12 songs in your library'), findsOneWidget);
    expect(find.text('Update the playlist'), findsOneWidget);
    expect(find.text("Get the songs I don't have"), findsNothing); // none are missing
    // it's kept up to date already: stays so
    expect(tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, 'Keep it up to date')).value, isTrue);

    await tester.tap(find.text('Not this one'));
    await tester.pumpAndSettle();
    expect(asked.last.$1, 'deleteImport');
    expect(asked.last.$2['id'], 'b1');
    expect(find.text('Update the playlist'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('linked playlists: update now, keep up to date, unlink', (tester) async {
    final asked = <(String, Map<String, String>)>[];
    final c = _server(asked, (m, q) => switch (m) {
      'getLinkedPlaylists' => {'linkedPlaylists': _linked},
      'updateLinkedPlaylist' => {
        if (q['sync'] == 'true') 'import': _import('done'),
        'linkedPlaylist': (_linked['playlist'] as List).first,
      },
      _ => <String, dynamic>{},
    });
    await tester.pumpWidget(_app(c));
    await tester.pumpAndSettle();
    expect(find.text('Linked playlists'), findsOneWidget);
    expect(find.text('Road trip'), findsOneWidget);

    await tester.tap(find.byTooltip('Update now'));
    await tester.pumpAndSettle();
    final sync = asked.lastWhere((a) => a.$1 == 'updateLinkedPlaylist').$2;
    expect((sync['id'], sync['sync']), ('p9', 'true'));
    expect(find.text('Playlist updated'), findsOneWidget);

    await tester.tap(find.text('Road trip'));
    await tester.pumpAndSettle();
    expect(find.text('From Spotify: "Road Trip 2026"'), findsOneWidget);
    expect(find.text('9 songs here · 2 on the way · 1 not found'), findsOneWidget);
    await tester.tap(find.widgetWithText(SwitchListTile, 'Keep it up to date'));
    await tester.pumpAndSettle();
    final keep = asked.lastWhere((a) => a.$1 == 'updateLinkedPlaylist').$2;
    expect((keep['keepSynced'], keep.containsKey('sync')), ('false', false));

    await tester.tap(find.text('Unlink'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Unlink')); // the confirmation's
    await tester.pumpAndSettle();
    expect(asked.any((a) => a.$1 == 'unlinkPlaylist' && a.$2['id'] == 'p9'), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a server that doesn\'t read links: nothing there', (tester) async {
    await tester.pumpWidget(_app(_server([], (_, _) => 404)));
    await tester.pumpAndSettle();
    expect(find.text('From a link'), findsNothing);
    expect(find.byType(TextField), findsNothing);
  });
}
