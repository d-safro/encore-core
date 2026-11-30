// Small things that made the desktop look unfinished.
import 'package:encore_core/core/platform.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('a header\'s blurred art stays inside the header (no lighter band under the play buttons)', (t) async {
    await t.pumpWidget(const ProviderScope(
      child: MaterialApp(home: Scaffold(body: Column(children: [ArtBackdrop(cover: '', height: 200), SizedBox(height: 100)]))),
    ));
    final blur = find.byType(ImageFiltered);
    expect(blur, findsOneWidget);
    final clip = find.descendant(of: find.byType(ArtBackdrop), matching: find.byType(ClipRect));
    expect(find.descendant(of: clip, matching: blur), findsOneWidget);
  });

  testWidgets('an artist on a shelf: a round picture and its name, with the rounded hover of an album card', (t) async {
    var tapped = 0;
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
          body: Center(child: ArtistCircleCard(name: 'Где Фантом?', cover: '', subtitle: '12 plays', onTap: () => tapped++)),
        ),
      ),
    ));
    expect(find.text('Где Фантом?'), findsOneWidget);
    expect(find.text('12 plays'), findsOneWidget);
    expect(find.byType(Tappable), findsOneWidget);
    expect(find.byType(InkWell), findsNothing); // (a square highlight, flush with the picture)
    await t.tap(find.text('Где Фантом?'));
    expect(tapped, 1);
  });

  testWidgets('desktop: a control that would stretch across a wide window keeps its width, on the left', (t) async {
    t.view.physicalSize = const Size(1600, 1000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: Column(children: [
          DesktopWidth(child: SizedBox(key: Key('w'), width: double.infinity, height: 40)),
          Expanded(child: DesktopColumn(child: SizedBox(key: Key('c'), width: double.infinity))),
        ]),
      ),
    ));
    expect(t.getSize(find.byKey(const Key('w'))).width, isDesktop ? 520 : 1600);
    expect(t.getTopLeft(find.byKey(const Key('w'))).dx, 0);
    expect(t.getSize(find.byKey(const Key('c'))).width, isDesktop ? 860 : 1600);
    if (isDesktop) expect(t.getCenter(find.byKey(const Key('c'))).dx, 800); // in the middle
  });
}
