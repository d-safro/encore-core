// "Fix details" (Conductor's encore.tags): the client's calls; the editor (a suggestion fills the fields, only what
// changed is sent, the whole album, undo); the list of songs whose details look wrong (fix as suggested, leave as
// it is); and who's offered it (an admin, on a server that can).
import 'dart:convert';

import 'package:encore_core/core/appearance.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/events.dart';
import 'package:encore_core/data/song_details.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/ui/screens/fix_details.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

/// A pretend Conductor with one badly named song ("jude") on a two-song album, and one that's only misspelt.
class FakeConductor {
  FakeConductor({this.admin = true, this.offers = true});
  final bool admin, offers;
  final asked = <Uri>[];
  Map<String, dynamic> jude = {'title': '07 - The Beatles - Hey Jude (Official Video)', 'album': 'Singles'};
  Map<String, dynamic>? before;
  final fine = <String>{};

  List<Uri> calls(String method) => asked.where((u) => u.path.endsWith('/$method')).toList();

  Map<String, dynamic> get _shown => {
    'id': 'tr-1', 'tags': jude, 'path': 'dl/jude.flac', 'library': 'Music', 'suffix': 'flac', 'duration': 200,
    'albumId': 'al-1', 'albumSongs': 2, 'edited': before != null, 'inFile': before != null, 'canUndo': before != null,
    'canEdit': true, 'writesFiles': true, 'problems': jude['artist'] == null ? ['noArtist', 'artistInTitle', 'junk'] : [],
    'ignored': false, 'before': ?before,
  };

  http.Response _ok(Map<String, dynamic> body) =>
      http.Response(jsonEncode({'subsonic-response': {'status': 'ok', 'version': '1.16.1', ...body}}), 200);
  http.Response _fail(int code, String message) =>
      http.Response(jsonEncode({'subsonic-response': {'status': 'failed', 'error': {'code': code, 'message': message}}}), 200);

  http.Client get client => MockClient((req) async {
    final u = req.method == 'POST' ? req.url.replace(query: req.body) : req.url;
    asked.add(u);
    final p = u.queryParameters;
    final method = u.pathSegments.last;
    if (method == 'getOpenSubsonicExtensions') {
      return _ok({
        'openSubsonicExtensions': [
          if (offers) {'name': 'encore.tags', 'versions': [1]},
        ],
      });
    }
    if (method == 'getUser') return _ok({'user': {'username': 'me', 'adminRole': admin}});
    if (method.contains('Tag') && !admin) return _fail(50, 'Only admins can change songs\' details');
    switch (method) {
      case 'getSongTags':
        return _ok({'songTags': _shown});
      case 'getTagSuggestions':
        final byWords = (p['query'] ?? '').isNotEmpty;
        return _ok({
          'tagSuggestions': {
            'id': 'tr-1', 'query': p['query'] ?? '', 'online': true, 'sources': ['deezer', 'tidy'],
            'suggestion': [
              if (jude['artist'] == null || byWords)
                {
                  'source': 'deezer', 'name': byWords ? 'Deezer (by your words)' : 'Deezer', 'confidence': 90,
                  'tags': {'title': 'Hey Jude', 'artist': 'The Beatles', 'album': 'Past Masters', 'track': 7, 'year': 1988},
                  'changes': ['title', 'artist', 'album', 'track', 'year'],
                },
              if (jude['artist'] == null)
                {
                  'source': 'tidy', 'name': 'Tidied up', 'confidence': 70,
                  'tags': {'title': 'Hey Jude', 'artist': 'The Beatles', 'album': 'Singles', 'track': 7},
                  'changes': ['title', 'artist', 'track'],
                },
            ],
          },
        });
      case 'setSongTags':
        if ((p['title'] ?? 'x').isEmpty) return _fail(10, 'a song needs a title');
        before ??= Map.of(jude);
        for (final k in detailFields) {
          if (p.containsKey(k)) {
            p[k]!.isEmpty ? jude.remove(k) : jude[k] = detailNumbers.contains(k) ? int.parse(p[k]!) : p[k];
          }
        }
        return _ok({'songTags': {..._shown, 'changed': p['wholeAlbum'] == 'true' ? 2 : 1, 'keptOnServer': 0}});
      case 'undoSongTags':
        if (before == null) return _fail(0, 'This song\'s details weren\'t changed here: there\'s nothing to undo');
        jude = before!;
        before = null;
        return _ok({'songTags': _shown});
      case 'getTagProblems':
        final wantFine = p['ignored'] == 'true';
        final all = [
          if (jude['artist'] == null)
            {
              'id': 'tr-1', 'tags': jude, 'path': 'dl/jude.flac', 'duration': 200,
              'problems': ['noArtist', 'artistInTitle', 'junk'],
              'fix': {'title': 'Hey Jude', 'artist': 'The Beatles', 'track': 7},
            },
          {
            'id': 'tr-2', 'tags': {'title': 'Three', 'artist': 'alpha', 'album': 'Second'}, 'path': 'Alpha/Second/01 Three.flac',
            'duration': 100, 'problems': ['spelling'], 'fix': {'artist': 'Alpha'},
          },
          {
            'id': 'tr-3', 'tags': {'title': 'track03'}, 'path': 'dl/track03.mp3', 'duration': 100,
            'problems': ['noArtist', 'noAlbum'], 'fix': <String, dynamic>{},
          },
        ];
        final list = [
          for (final x in all)
            if (fine.contains(x['id']) == wantFine && (p['kind'] == null || (x['problems'] as List).contains(p['kind']))) x,
        ];
        return _ok({
          'tagProblems': {
            'total': list.length, 'offset': 0, 'ignored': fine.length,
            'counts': {'noTitle': 0, 'noArtist': 2, 'garbled': 0, 'artistInTitle': 1, 'numberInTitle': 0, 'junk': 1, 'spelling': 1, 'noAlbum': 1},
            'song': list,
          },
        });
      case 'ignoreTagProblems':
        p['ignore'] == 'false' ? fine.removeAll(u.queryParametersAll['id']!) : fine.addAll(u.queryParametersAll['id']!);
        return _ok({});
    }
    return _ok({});
  });
}

/// Counts the changes heard, without this device's copy of the library following (no database here).
class FakeChanged extends DetailsChanged {
  static int heard = 0;
  @override
  int build() => 0;
  @override
  void changed() {
    heard++;
    state++;
  }
}

SubsonicClient _client(FakeConductor s) =>
    SubsonicClient(const Credentials('http://conductor.test', 'me', 'pw'), httpClient: s.client);

Widget _app(FakeConductor s, Widget home, {Brightness brightness = Brightness.light}) => ProviderScope(
  overrides: [
    clientProvider.overrideWithValue(_client(s)),
    liveEventsProvider.overrideWithValue(null),
    detailsChangedProvider.overrideWith(FakeChanged.new),
  ],
  child: MaterialApp(
    theme: ThemeData(brightness: brightness, extensions: [AppLook.from(const Settings())]),
    home: home,
  ),
);

String _field(WidgetTester tester, String label) =>
    tester.widget<TextField>(find.widgetWithText(TextField, label)).controller!.text;

void main() {
  setUp(() {
    FakeChanged.heard = 0;
    // a phone's height and more: every row is built
    final view = TestWidgetsFlutterBinding.instance.platformDispatcher.views.first;
    view.physicalSize = const Size(1080, 4200);
    view.devicePixelRatio = 1.5;
  });
  tearDown(() {
    final view = TestWidgetsFlutterBinding.instance.platformDispatcher.views.first;
    view.resetPhysicalSize();
    view.resetDevicePixelRatio();
  });

  test('the calls: details, suggestions, a change, undo, the list', () async {
    final s = FakeConductor();
    final c = _client(s);
    final d = await c.songDetails('tr-1');
    expect((d.title, d.artist, d.path, d.albumSongs, d.canUndo), ('07 - The Beatles - Hey Jude (Official Video)', '', 'dl/jude.flac', 2, false));
    expect(d.problems, ['noArtist', 'artistInTitle', 'junk']);

    final g = await c.detailSuggestions('tr-1');
    expect(g.suggestions.map((x) => (x.source, x.confidence)), [('deezer', 90), ('tidy', 70)]);
    expect(g.suggestions.first.fix, {'title': 'Hey Jude', 'artist': 'The Beatles', 'album': 'Past Masters', 'track': '7', 'year': '1988'});
    await c.detailSuggestions('tr-1', query: 'beatles jude');
    expect(s.calls('getTagSuggestions').last.queryParameters['query'], 'beatles jude');

    final now = await c.setSongDetails('tr-1', {'title': 'Hey Jude', 'artist': 'The Beatles', 'year': ''}, wholeAlbum: true);
    final q = s.calls('setSongTags').single.queryParameters;
    expect((q['id'], q['title'], q['artist'], q['year'], q['wholeAlbum']), ('tr-1', 'Hey Jude', 'The Beatles', '', 'true'));
    expect(q.containsKey('album'), isFalse); // only what was given
    expect((now.title, now.changed, now.canUndo, now.before['title']), ('Hey Jude', 2, true, '07 - The Beatles - Hey Jude (Official Video)'));
    expect((await c.undoSongDetails('tr-1')).artist, '');

    final l = await c.detailProblems(kind: 'spelling');
    expect((l.total, l.counts['noArtist']), (1, 2));
    expect(l.songs.single.fix, {'artist': 'Alpha'});
    await c.ignoreDetailProblems(['tr-2']);
    expect((await c.detailProblems(ignored: true)).songs.single.id, 'tr-2');
    expect(s.calls('getTagProblems').last.queryParameters['ignored'], 'true');
  });

  test('what would change, in words', () {
    const now = {'title': '07 Hey Jude', 'album': 'Singles'};
    expect(detailChangesText(now, {'title': 'Hey Jude', 'artist': 'The Beatles', 'album': 'Singles'}), 'Title: Hey Jude (was 07 Hey Jude), Artist: The Beatles');
    expect(detailChangesText(now, {'album': ''}), 'Album: nothing (was Singles)');
    expect(detailChangesText(now, {'title': 'Hey Jude', 'album': ''}, was: false), 'Title: Hey Jude, Album: nothing');
    expect(detailProblemsText(['noArtist', 'junk', 'somethingNew']), 'No artist, junk in a name');
  });

  test('offered to an admin on a server that can, and to nobody else', () async {
    for (final (s, want) in [(FakeConductor(), true), (FakeConductor(admin: false), false), (FakeConductor(offers: false), false)]) {
      final container = ProviderContainer(overrides: [clientProvider.overrideWithValue(_client(s)), liveEventsProvider.overrideWithValue(null)]);
      addTearDown(container.dispose);
      final sub = container.listen(canFixDetailsProvider, (_, _) {});
      addTearDown(sub.close);
      await container.read(detailsOfferedProvider.future);
      await container.pump();
      for (var i = 0; i < 20 && container.read(canFixDetailsProvider) != want; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(container.read(canFixDetailsProvider), want);
    }
  });

  testWidgets('the editor: a suggestion fills the fields; only what changed is saved; undo', (tester) async {
    final s = FakeConductor();
    await tester.pumpWidget(_app(s, const FixDetailsScreen('tr-1')));
    await tester.pumpAndSettle();
    expect(find.text('Music: dl/jude.flac'), findsOneWidget);
    expect(find.text('No artist, the artist is in the title, junk in a name'), findsOneWidget);
    expect(_field(tester, 'Title'), '07 - The Beatles - Hey Jude (Official Video)');
    expect(_field(tester, 'Album'), 'Singles');
    // nothing changed yet: nothing to save, nothing to undo
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Save')).onPressed, isNull);
    expect(find.text('Undo what was changed'), findsNothing);
    expect(find.text('Deezer · 90% sure'), findsOneWidget);
    expect(find.text('Tidied up · 70% sure'), findsOneWidget);

    await tester.tap(find.text('Tidied up · 70% sure'));
    await tester.pump();
    expect((_field(tester, 'Title'), _field(tester, 'Artist'), _field(tester, 'Track')), ('Hey Jude', 'The Beatles', '7'));
    expect(_field(tester, 'Album'), 'Singles'); // not one of its changes
    expect(s.calls('setSongTags'), isEmpty); // filled in, not saved
    await tester.enterText(find.widgetWithText(TextField, 'Year'), '1968');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    final q = s.calls('setSongTags').single.queryParameters;
    expect((q['title'], q['artist'], q['track'], q['year']), ('Hey Jude', 'The Beatles', '7', '1968'));
    expect(q.containsKey('album') || q.containsKey('wholeAlbum'), isFalse);
    expect(find.text('Saved'), findsOneWidget);
    expect(find.text('Fix details: Hey Jude'), findsOneWidget);
    expect(FakeChanged.heard, 1);
    expect(find.text('No suggestions: nothing found that differs from what the song says now.'), findsOneWidget);

    // the whole album: its details go along even though they weren't changed
    await tester.tap(find.text('The whole album'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    final whole = s.calls('setSongTags').last.queryParameters;
    expect((whole['album'], whole['year'], whole['wholeAlbum']), ('Singles', '1968', 'true'));
    expect(whole.containsKey('title'), isFalse);
    expect(find.text('Saved on 2 songs'), findsOneWidget);

    // undo asks first, then everything is as the file said
    await tester.tap(find.text('Undo what was changed'));
    await tester.pumpAndSettle();
    expect(find.text('Undo what was changed?'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Undo'));
    await tester.pumpAndSettle();
    expect(s.calls('undoSongTags'), hasLength(1));
    expect(_field(tester, 'Title'), '07 - The Beatles - Hey Jude (Official Video)');
    expect(_field(tester, 'Artist'), '');
    expect(find.text('Changed back'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the editor: another suggestion takes back what the first filled in, not what you typed', (tester) async {
    final s = FakeConductor();
    await tester.pumpWidget(_app(s, const FixDetailsScreen('tr-1')));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Genre'), 'Pop');
    await tester.tap(find.text('Deezer · 90% sure'));
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect((_field(tester, 'Album'), _field(tester, 'Year')), ('Past Masters', '1988'));
    await tester.enterText(find.widgetWithText(TextField, 'Track'), '9');
    await tester.tap(find.text('Tidied up · 70% sure'));
    await tester.pump();
    expect((_field(tester, 'Album'), _field(tester, 'Year')), ('Singles', ''));
    expect((_field(tester, 'Title'), _field(tester, 'Track'), _field(tester, 'Genre')), ('Hey Jude', '7', 'Pop'));
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    final q = s.calls('setSongTags').single.queryParameters;
    expect((q['title'], q['genre'], q['album'], q['year']), ('Hey Jude', 'Pop', null, null));
  });

  testWidgets('the editor: looked up by other words; what the server refuses is said', (tester) async {
    final s = FakeConductor();
    await tester.pumpWidget(_app(s, const FixDetailsScreen('tr-1')));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Look it up by artist and title'), 'beatles jude');
    await tester.tap(find.byTooltip('Look up'));
    await tester.pumpAndSettle();
    expect(s.calls('getTagSuggestions').last.queryParameters['query'], 'beatles jude');
    expect(find.text('Deezer (by your words) · 90% sure'), findsOneWidget);
    // a title can't be emptied: the server says so, and nothing is lost
    await tester.enterText(find.widgetWithText(TextField, 'Title'), '');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.text('Couldn\'t save: a song needs a title'), findsOneWidget);
    expect(FakeChanged.heard, 0);
  });

  testWidgets('someone who isn\'t an admin is told so', (tester) async {
    await tester.pumpWidget(_app(FakeConductor(admin: false), const FixDetailsScreen('tr-1')));
    await tester.pumpAndSettle();
    expect(find.text('Couldn\'t open this song\'s details'), findsOneWidget);
    expect(find.text('Only an admin of your server can change songs\' details'), findsOneWidget);
  });

  testWidgets('songs to fix: fixed as suggested, with undo; left as it is; one kind', (tester) async {
    final s = FakeConductor();
    await tester.pumpWidget(_app(s, const SongsToFixScreen()));
    await tester.pumpAndSettle();
    expect(find.text('07 - The Beatles - Hey Jude (Official Video)'), findsOneWidget);
    expect(find.text('Suggested: Title: Hey Jude, Artist: The Beatles, Track: 7'), findsOneWidget);
    expect(find.text('alpha · Spelt another way elsewhere'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Fix'), findsNWidgets(2)); // not the one with no fix
    expect(find.text('Everything that looks wrong'), findsOneWidget); // what's shown; the kinds are in its menu
    expect(find.text('3 songs'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Fix').first);
    await tester.pumpAndSettle();
    final q = s.calls('setSongTags').single.queryParameters;
    expect((q['id'], q['title'], q['artist'], q['track']), ('tr-1', 'Hey Jude', 'The Beatles', '7'));
    expect(find.text('Fixed "Hey Jude"'), findsOneWidget);
    expect(find.text('07 - The Beatles - Hey Jude (Official Video)'), findsNothing); // off the list
    expect(FakeChanged.heard, 1);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(s.calls('undoSongTags'), hasLength(1));
    expect(find.text('07 - The Beatles - Hey Jude (Official Video)'), findsOneWidget);

    // fine as it is: off the list, onto "Left as they are", and back
    await tester.tap(find.byTooltip('More').at(1)); // Three
    await tester.pumpAndSettle();
    await tester.tap(find.text('It\'s fine as it is'));
    await tester.pumpAndSettle();
    expect(s.calls('ignoreTagProblems').single.queryParameters['id'], 'tr-2');
    expect(find.text('Three'), findsNothing);
    await tester.tap(find.text('Everything that looks wrong'));
    await tester.pumpAndSettle();
    expect(find.text('No artist (2)'), findsOneWidget);
    expect(find.text('Garbled letters (0)'), findsNothing); // no kind that nothing has
    await tester.tap(find.text('Left as they are (1)'));
    await tester.pumpAndSettle();
    expect(find.text('Left as they are'), findsOneWidget);
    expect(find.text('Three'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Fix'), findsNothing);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Look at it again'));
    await tester.pumpAndSettle();
    expect(s.calls('ignoreTagProblems').last.queryParameters['ignore'], 'false');
    expect(find.text('Nothing was left as it is'), findsOneWidget);

    await tester.tap(find.text('Left as they are'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Spelt another way elsewhere (1)'));
    await tester.pumpAndSettle();
    expect(s.calls('getTagProblems').last.queryParameters['kind'], 'spelling');
    expect(find.text('Three'), findsOneWidget);
    expect(find.text('track03'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('songs to fix: tapping one opens its details', (tester) async {
    final s = FakeConductor();
    await tester.pumpWidget(_app(s, const SongsToFixScreen()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('07 - The Beatles - Hey Jude (Official Video)'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'Album artist'), findsOneWidget);
    expect(s.calls('getSongTags').single.queryParameters['id'], 'tr-1');
  });

  testWidgets('the way in: only for an admin on a server that can', (tester) async {
    await tester.pumpWidget(_app(FakeConductor(), const Scaffold(body: Column(children: [SongsToFixTile()]))));
    await tester.pumpAndSettle();
    expect(find.text('Songs to fix'), findsOneWidget);
    await tester.pumpWidget(_app(FakeConductor(admin: false), const Scaffold(body: Column(children: [SongsToFixTile()]))));
    await tester.pumpAndSettle();
    expect(find.text('Songs to fix'), findsNothing);
  });

  for (final brightness in Brightness.values) {
    testWidgets('readable and labelled: tap targets, contrast (${brightness.name})', (tester) async {
      final handle = tester.ensureSemantics();
      final s = FakeConductor();
      await tester.pumpWidget(_app(s, const SongsToFixScreen(), brightness: brightness));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(FilledButton, 'Fix'), findsWidgets);
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      await expectLater(tester, meetsGuideline(textContrastGuideline));
      await tester.pumpWidget(_app(s, const FixDetailsScreen('tr-1'), brightness: brightness));
      await tester.pumpAndSettle();
      expect(find.text('Deezer · 90% sure'), findsOneWidget);
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      await expectLater(tester, meetsGuideline(textContrastGuideline));
      handle.dispose();
    });
  }
}
