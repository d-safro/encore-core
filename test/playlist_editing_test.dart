// Editing a playlist on one screen (the desktop's form; the phone's flow is in test/phone/playlist_editing_test.dart):
// Save keeps a song someone added meanwhile and never rewrites the whole list, Cancel and Back ask first when
// something changed, a smart playlist edits its rules, someone else's playlist has no Edit, and a song's menu
// takes it out of the playlist with Undo.
import 'dart:io';

import 'package:encore_core/core/platform.dart';
import 'package:encore_core/core/settings.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/browse.dart';
import 'package:encore_core/ui/screens/playlist_edit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/fake_server.dart';

const _creds = Credentials('https://music.example.test', 'demo', 'demo');

class _Account extends AccountNotifier {
  @override
  Future<Credentials?> build() async => _creds;
}

class _NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

late FakePlaylists store;

Future<ProviderContainer> _pump(WidgetTester t, Widget page) async {
  t.view.physicalSize = const Size(1200, 900);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final container = ProviderContainer(
    overrides: [
      accountProvider.overrideWith(_Account.new),
      clientProvider.overrideWithValue(SubsonicClient(_creds, httpClient: fakeServer())),
      offlineProvider.overrideWithValue(false),
      downloadsProvider.overrideWith(_NoDownloads.new),
    ],
  );
  addTearDown(container.dispose);
  audioHandler = EncoreAudioHandler(container);
  await t.pumpWidget(UncontrolledProviderScope(container: container, child: MaterialApp(home: page)));
  await _settle(t);
  addTearDown(() async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 5));
  });
  return container;
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

/// A button on the page that opens the editor, as the playlist's page does.
class _Opener extends ConsumerWidget {
  const _Opener(this.p, {this.rules});
  final Playlist p;
  final Map<String, dynamic>? rules;
  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    body: Center(
      child: TextButton(onPressed: () => openPlaylistEditor(context, ref, p, rules: rules), child: const Text('open')),
    ),
  );
}

Playlist _read(String id) => Playlist.fromJson(store.json(store.lists[id]!, songs: true));

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    await databaseFactory.setDatabasesPath((await Directory.systemTemp.createTemp('playlist_editing')).path);
    libraryDb = await LibraryDb.open();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({'settings': '{}'});
    prefs = await SharedPreferences.getInstance();
    store = FakePlaylists([
      FakePlaylist('pl1', 'Road trip', ['s0-0', 's1-1', 's2-2', 's3-3']),
    ]);
    playlistStore = store;
  });
  tearDown(() => playlistStore = null);

  testWidgets('Save: your changes, plus the song a friend added meanwhile, without rewriting the list', (t) async {
    await _pump(t, _Opener(_read('pl1')));
    await t.tap(find.text('open'));
    await _settle(t);
    expect(find.text('Edit playlist'), findsOneWidget);
    expect(find.text('Save'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);

    // rename, take out the second song, and a friend adds one through Chorus while you're at it
    await t.enterText(find.widgetWithText(TextField, 'Name'), 'Road trip 2027');
    final second = FakePlaylists.song('s1-1')['title'] as String;
    await t.tap(find.byTooltip('Take out "$second"'));
    await t.pump();
    store.lists['pl1']!.songs.add('s9-4');

    await t.tap(find.text('Save'));
    await _settle(t);
    expect(find.text('Edit playlist'), findsNothing, reason: 'back on the page');
    expect(store.lists['pl1']!.name, 'Road trip 2027');
    expect(store.lists['pl1']!.songs, ['s0-0', 's2-2', 's3-3', 's9-4']);
    expect(store.writes.where((w) => w.startsWith('replace')), isEmpty, reason: 'no blind setPlaylistSongs');
    expect(find.textContaining('someone added while you were editing'), findsOneWidget);
  });

  testWidgets('Cancel with changes asks first; Keep editing stays, Leave drops them', (t) async {
    await _pump(t, _Opener(_read('pl1')));
    await t.tap(find.text('open'));
    await _settle(t);
    await t.enterText(find.widgetWithText(TextField, 'Description'), 'For the coast');
    await t.pump();

    await t.tap(find.text('Cancel'));
    await _settle(t);
    expect(find.text('Leave without saving?'), findsOneWidget);
    await t.tap(find.text('Keep editing'));
    await _settle(t);
    expect(find.text('Edit playlist'), findsOneWidget);

    // Back (Escape, the phone's back gesture) asks too
    await t.binding.handlePopRoute();
    await _settle(t);
    expect(find.text('Leave without saving?'), findsOneWidget);
    await t.tap(find.text('Leave without saving'));
    await _settle(t);
    expect(find.text('Edit playlist'), findsNothing);
    expect(store.lists['pl1']!.comment, '');
    expect(store.writes, isEmpty);
  });

  testWidgets('a screen reader: every button on the editor and in Add songs is named, rows can be moved', (t) async {
    final handle = t.ensureSemantics();
    await _pump(t, _Opener(_read('pl1')));
    await t.tap(find.text('open'));
    await _settle(t);
    await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
    // moving a song without dragging: the row's own actions
    final first = FakePlaylists.song('s0-0')['title'] as String;
    final row = t.getSemantics(find.ancestor(of: find.text(first), matching: find.byType(ListTile)).first);
    expect(row.getSemanticsData().customSemanticsActionIds, isNotEmpty);
    await t.tap(find.widgetWithText(FilledButton, 'Add songs'));
    await _settle(t);
    await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
    handle.dispose();
  });

  testWidgets('nothing changed: Cancel just closes', (t) async {
    await _pump(t, _Opener(_read('pl1')));
    await t.tap(find.text('open'));
    await _settle(t);
    await t.tap(find.text('Cancel'));
    await _settle(t);
    expect(find.text('Leave without saving?'), findsNothing);
    expect(find.text('Edit playlist'), findsNothing);
  });

  testWidgets('songs added from the Add songs sheet are saved with the rest', (t) async {
    await _pump(t, _Opener(_read('pl1')));
    await t.tap(find.text('open'));
    await _settle(t);
    await t.tap(find.widgetWithText(FilledButton, 'Add songs'));
    await _settle(t);
    expect(find.text('Add songs to Road trip'), findsOneWidget);
    expect(find.text('Recently played'), findsOneWidget);
    await t.scrollUntilVisible(find.text('Liked songs'), 400, scrollable: find.byType(Scrollable).last);
    expect(find.text('Liked songs'), findsOneWidget);
    // songs already in it have a tick
    expect(find.byTooltip('In the playlist'), findsWidgets);

    await t.enterText(find.widgetWithText(TextField, 'Search your library'), 'light');
    await t.pump(const Duration(milliseconds: 400));
    await _settle(t);
    final adds = find.byWidgetPredicate((w) => w is IconButton && (w.tooltip ?? '').startsWith('Add "'));
    expect(adds, findsWidgets);
    await t.tap(adds.first);
    await _settle(t);
    expect(find.text('Added 1 song'), findsOneWidget, reason: 'the sheet stays open');
    await t.tap(find.text('Done'));
    await _settle(t);
    expect(store.writes, isEmpty, reason: 'nothing saved before Save');
    await t.tap(find.text('Save'));
    await _settle(t);
    expect(store.lists['pl1']!.songs, hasLength(5));
    expect(store.writes.single, startsWith('update pl1 +'));
  });

  testWidgets('a smart playlist: name, picture and Edit rules, no song list', (t) async {
    await _pump(t, _Opener(_read('pl1'), rules: const {'all': [], 'sort': 'random'}));
    await t.tap(find.text('open'));
    await _settle(t);
    expect(find.text('Edit rules'), findsOneWidget);
    expect(find.text('Change picture'), findsWidgets);
    expect(find.widgetWithText(FilledButton, 'Add songs'), findsNothing);
    expect(find.byIcon(Icons.drag_handle_rounded), findsNothing);
  });

  group('the playlist page', () {
    testWidgets('Edit and Add songs beside Play; a song taken out from its menu comes back with Undo', (t) async {
      await _pump(t, const PlaylistScreen(id: 'pl1'));
      expect(find.byTooltip('Edit'), findsOneWidget);
      expect(find.byTooltip('Add songs'), findsOneWidget);

      final title = FakePlaylists.song('s2-2')['title'] as String;
      await t.tap(find.text(title).first, buttons: kSecondaryButton);
      await _settle(t);
      await t.tap(find.text('Remove from this playlist'));
      await _settle(t);
      expect(store.lists['pl1']!.songs, ['s0-0', 's1-1', 's3-3']);
      expect(find.text('Removed "$title" from Road trip'), findsOneWidget);
      await t.tap(find.text('Undo'));
      await _settle(t);
      expect(store.lists['pl1']!.songs, ['s0-0', 's1-1', 's2-2', 's3-3'], reason: 'back where it was');
    });

    testWidgets("someone else's playlist: no Edit, no Add songs, no Remove from this playlist", (t) async {
      store.lists['pl1']!.owner = 'someone';
      await _pump(t, const PlaylistScreen(id: 'pl1'));
      expect(find.byTooltip('Edit'), findsNothing);
      expect(find.byTooltip('Add songs'), findsNothing);
      final title = FakePlaylists.song('s2-2')['title'] as String;
      await t.tap(find.text(title).first, buttons: kSecondaryButton);
      await _settle(t);
      expect(find.text('Remove from this playlist'), findsNothing);
    });

    testWidgets('an empty playlist: a big Add songs', (t) async {
      store.lists['pl1']!.songs.clear();
      await _pump(t, const PlaylistScreen(id: 'pl1'));
      expect(find.text('No songs yet'), findsOneWidget);
      expect(find.textContaining(isDesktop ? 'click +' : 'tap +'), findsOneWidget);
      await t.tap(find.widgetWithText(FilledButton, 'Add songs'));
      await _settle(t);
      final adds = find.byWidgetPredicate((w) => w is IconButton && (w.tooltip ?? '').startsWith('Add "'));
      await t.tap(adds.first);
      await _settle(t);
      expect(store.lists['pl1']!.songs, hasLength(1), reason: 'saved as soon as it is added');
      expect(find.byTooltip('In the playlist'), findsWidgets, reason: 'and ticked');
    });
  });
}
