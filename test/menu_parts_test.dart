// What menus are made of (ui/sheets.dart) and the menu that picks a playlist: on the desktop a row is one line
// with its explanation as a tooltip, groups have a line between them, a right click opens a menu, and a long
// list of playlists has a box to find one. The phone keeps its rows with the explanation under the name.
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:encore_core/core/platform.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/ui/actions.dart';
import 'package:encore_core/ui/sheets.dart';

Widget _app(Widget child) => ProviderScope(
  child: MaterialApp(
    home: Scaffold(body: Center(child: SizedBox(width: 320, child: child))),
  ),
);

List<Playlist> _lists(int n) => [
  for (var i = 0; i < n; i++) Playlist.fromJson({'id': 'pl$i', 'name': i == 3 ? 'Road trip' : 'Mix $i', 'songCount': i}),
];

/// The playlist menu behind a button, so what it answers can be read.
Future<List<Object?>> _openPicker(WidgetTester t, int n) async {
  final picked = <Object?>[];
  await t.pumpWidget(_app(Builder(
    builder: (ctx) => TextButton(
      onPressed: () async => picked.add(
        await showDialog<Object>(context: ctx, builder: (_) => Dialog(child: PlaylistPickMenu(_lists(n)))),
      ),
      child: const Text('open'),
    ),
  )));
  await t.tap(find.text('open'));
  await t.pumpAndSettle();
  return picked;
}

void main() {
  group('a menu\'s row', () {
    testWidgets('the desktop: one line, the explanation when the mouse rests on it', (t) async {
      var taps = 0;
      await t.pumpWidget(_app(MenuTile(
        leading: const Icon(Icons.radio_rounded),
        title: const Text('Song radio'),
        subtitle: const Text('This song, then songs like it'),
        onTap: () => taps++,
      )));
      expect(find.text('Song radio'), findsOneWidget);
      if (isDesktop) {
        expect(find.text('This song, then songs like it'), findsNothing);
        expect(find.byTooltip('This song, then songs like it'), findsOneWidget);
        expect(t.widget<ListTile>(find.byType(ListTile)).subtitle, isNull);
      } else {
        expect(find.text('This song, then songs like it'), findsOneWidget);
        expect(find.byType(Tooltip), findsNothing);
      }
      await t.tap(find.text('Song radio'));
      expect(taps, 1);
    });

    testWidgets('with nothing to explain there is no tooltip', (t) async {
      await t.pumpWidget(_app(const MenuTile(title: Text('Details'))));
      expect(find.byType(Tooltip), findsNothing);
    });

    testWidgets('a line between groups on the desktop, nothing on the phone', (t) async {
      await t.pumpWidget(_app(const Column(children: [Text('a'), MenuDivider(), Text('b')])));
      expect(find.byType(Divider), isDesktop ? findsOneWidget : findsNothing);
      expect(t.getSize(find.byType(MenuDivider)).height, isDesktop ? 9 : 0);
    });
  });

  group('a right click opens the menu', () {
    testWidgets('anywhere on it, and a left click still does what it did', (t) async {
      var menus = 0, taps = 0;
      await t.pumpWidget(_app(MenuArea(
        onMenu: () => menus++,
        child: ListTile(title: const Text('A song'), subtitle: const Text('An artist'), onTap: () => taps++),
      )));
      await t.tap(find.text('A song'));
      expect((taps, menus), (1, 0));
      await t.tap(find.text('An artist'), buttons: kSecondaryButton);
      // the empty end of the row too, not only its words
      await t.tapAt(t.getTopRight(find.byType(ListTile)) + const Offset(-6, 6), buttons: kSecondaryButton);
      expect((taps, menus), isDesktop ? (1, 2) : (1, 0));
    });

    testWidgets('no menu to open: nothing is put round it', (t) async {
      await t.pumpWidget(_app(const MenuArea(onMenu: null, child: Text('plain'))));
      expect(find.byType(GestureDetector), findsNothing);
    });
  });

  group('the playlists of "Add to playlist"', () {
    testWidgets('a few: New playlist, then each with its number of songs, and no box to find one', (t) async {
      final picked = await _openPicker(t, 4);
      expect(find.text('Add to playlist'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(t.getTopLeft(find.text('New playlist')).dy, lessThan(t.getTopLeft(find.text('Mix 0')).dy));
      expect(find.text('Road trip'), findsOneWidget);
      await t.tap(find.text('Road trip'));
      await t.pumpAndSettle();
      expect((picked.single as Playlist).id, 'pl3');
    });

    testWidgets('New playlist answers that', (t) async {
      final picked = await _openPicker(t, 2);
      await t.tap(find.text('New playlist'));
      await t.pumpAndSettle();
      expect(picked, ['new']);
    });

    testWidgets('none yet: it says so, and New playlist is still there', (t) async {
      await _openPicker(t, 0);
      expect(find.text('No playlists yet'), findsOneWidget);
      expect(find.text('New playlist'), findsOneWidget);
    });

    testWidgets('many: typing finds one, and Enter picks the only one left', (t) async {
      final picked = await _openPicker(t, PlaylistPickMenu.findFrom + 3);
      expect(find.byType(TextField), findsOneWidget);
      await t.enterText(find.byType(TextField), 'zzz');
      await t.pump();
      expect(find.text('No playlist with that name'), findsOneWidget);
      expect(find.text('New playlist'), findsOneWidget);
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pumpAndSettle();
      expect(picked, isEmpty); // nothing to pick: Enter does nothing
      await t.enterText(find.byType(TextField), 'road');
      await t.pump();
      expect(find.text('Road trip'), findsOneWidget);
      expect(find.text('Mix 0'), findsNothing);
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pumpAndSettle();
      expect((picked.single as Playlist).id, 'pl3');
    });

    testWidgets('a long list scrolls inside the menu instead of overflowing', (t) async {
      await _openPicker(t, 60);
      expect(t.takeException(), isNull);
      expect(find.byType(Scrollable), findsWidgets);
      expect(t.getSize(find.byType(PlaylistPickMenu)).height, lessThan(600));
    });
  });
}
