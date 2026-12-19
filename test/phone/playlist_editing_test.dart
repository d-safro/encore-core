// Making and editing a playlist on the phone, from the real screens with a pretend server whose playlists change:
// New playlist › name › Create opens the new playlist, its big Add songs finds and adds songs (the sheet stays
// open), Edit opens one screen, and Back with changes asks first. Also drawn on small, narrow and sideways
// phones: nothing overflows. Run as the phone (see test/support/phone_rig.dart); ENCORE_SHOTS=<folder> keeps
// a picture of each step.

import 'package:encore_core/ui/screens/browse.dart' show PlaylistScreen;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/phone_rig.dart';

late FakePlaylists store;

/// Scrolls [within] until [f] can be tapped (a small phone has the header's art first; the bars cover the edges).
Future<void> _scrollTo(WidgetTester t, Finder f, {Finder? within}) async {
  final list =
      within ?? find.descendant(of: find.byType(PlaylistScreen), matching: find.byType(Scrollable)).first;
  for (var i = 0; i < 30 && f.hitTestable().evaluate().isEmpty; i++) {
    await t.drag(list, const Offset(0, -80));
    await t.pump(const Duration(milliseconds: 50));
  }
  await settle(t);
}

Finder _adds() => find.byWidgetPredicate((w) => w is IconButton && (w.tooltip ?? '').startsWith('Add "'));

void main() {
  setUpAll(setUpPhoneRig);
  setUp(() {
    store = FakePlaylists([
      FakePlaylist('pl0', 'Morning Coffee', [for (var k = 0; k < 9; k++) 's$k-${k % 8}'],
          comment: 'Gentle songs to start the day'),
    ]);
    playlistStore = store;
  });
  tearDown(() => playlistStore = null);

  testWidgets('new playlist: name, Create, it opens, Add songs, Edit, Back asks', (t) async {
    if (!asPhone) return;
    final router = await pumpPhone(t, '/library');
    await t.tap(find.text('New playlist'));
    await settle(t);
    await t.tap(find.text('Playlist'));
    await settle(t);
    expect(find.text('Create'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'Sunday walk');
    await t.pump();
    await shot(t, 'playlist-editing/1-name');
    await t.tap(find.text('Create'));
    await settle(t);

    // the new playlist's page, at once, with the one thing to do next
    final id = store.lists.keys.last;
    expect(router.state.uri.path, '/playlist/$id');
    expect(find.text('No songs yet'), findsOneWidget);
    expect(find.textContaining('tap +'), findsOneWidget);
    await shot(t, 'playlist-editing/2-new-playlist');

    await t.tap(find.widgetWithText(FilledButton, 'Add songs'));
    await settle(t);
    expect(find.text('Add songs to Sunday walk'), findsOneWidget);
    expect(find.text('Recently played'), findsOneWidget);
    await shot(t, 'playlist-editing/3-add-songs');
    await t.tap(_adds().first);
    await settle(t);
    await t.tap(_adds().first);
    await settle(t);
    expect(find.text('Added 2 songs'), findsOneWidget, reason: 'the sheet stays open');
    expect(find.byTooltip('In the playlist'), findsWidgets);
    await shot(t, 'playlist-editing/4-added');
    expect(store.lists[id]!.songs, hasLength(2), reason: 'each saved as it was added');
    await t.tap(find.text('Done'));
    await settle(t);

    // the page now has the songs, and Edit and Add songs beside Play and Shuffle
    expect(find.byTooltip('Edit'), findsOneWidget);
    expect(find.byTooltip('Add songs'), findsOneWidget);
    await shot(t, 'playlist-editing/5-page');

    await t.tap(find.byTooltip('Edit'));
    await settle(t);
    expect(find.text('Edit playlist'), findsOneWidget);
    await shot(t, 'playlist-editing/6-edit');
    await t.tap(find.byIcon(Icons.remove_circle_outline_rounded).first);
    await settle(t);
    await t.binding.handlePopRoute(); // the back gesture
    await settle(t);
    expect(find.text('Leave without saving?'), findsOneWidget);
    await shot(t, 'playlist-editing/7-leave');
    await t.tap(find.text('Keep editing'));
    await settle(t);
    await t.tap(find.text('Save'));
    await settle(t);
    expect(store.lists[id]!.songs, hasLength(1));
    expect(find.text('Saved'), findsOneWidget);
  });

  testWidgets("a song's menu in a playlist: Remove from this playlist", (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/playlist/pl0');
    await t.tap(find.byTooltip('More').first); // the first song's
    await settle(t);
    expect(find.text('Remove from this playlist'), findsOneWidget);
    await shot(t, 'playlist-editing/8-song-menu');
    await t.tap(find.text('Remove from this playlist'));
    await settle(t);
    expect(store.lists['pl0']!.songs, hasLength(8));
    expect(find.text('Undo'), findsOneWidget);
  });

  testWidgets("the page's menu: Edit first, no scattered edit entries", (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/playlist/pl0');
    await t.tap(find.byTooltip('Show menu'));
    await settle(t);
    final edit = find.text('Edit'), pin = find.text('Pin, queue, download…');
    expect(edit, findsOneWidget);
    expect(t.getRect(edit).top, lessThan(t.getRect(pin).top));
    expect(find.text('Reorder / remove songs'), findsNothing);
    expect(find.text('Edit name and description'), findsNothing);
    await shot(t, 'playlist-editing/9-page-menu');
  });

  // the editor and the Add songs sheet on the smallest phones with bigger text, a narrow one, and sideways
  for (final (what, size, scale) in [
    ('small', const Size(320, 568), 1.3),
    ('narrow', const Size(360, 740), 1.0),
    ('sideways', const Size(915, 412), 1.0),
  ]) {
    testWidgets('edit screen and Add songs ($what)', (t) async {
      if (!asPhone) return;
      await pumpPhone(t, '/playlist/pl0', size: size, textScale: scale);
      await _scrollTo(t, find.byTooltip('Edit'));
      await t.tap(find.byTooltip('Edit'));
      await settle(t);
      expect(t.takeException(), isNull);
      await shot(t, 'playlist-editing/$what-edit');
      await _scrollTo(t, find.text('Add songs'), within: find.byType(ReorderableListView));
      await t.tap(find.text('Add songs'));
      await settle(t);
      expect(t.takeException(), isNull);
      await shot(t, 'playlist-editing/$what-add-songs');
    });

    testWidgets('an empty playlist ($what)', (t) async {
      if (!asPhone) return;
      store.lists['pl0']!.songs.clear();
      await pumpPhone(t, '/playlist/pl0', size: size, textScale: scale);
      await _scrollTo(t, find.text('No songs yet'));
      expect(find.text('No songs yet'), findsOneWidget);
      expect(t.takeException(), isNull);
      await shot(t, 'playlist-editing/$what-empty');
    });
  }
}
