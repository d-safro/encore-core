// The phone's bottom tabs (ui/tab_bar.dart): an even row in every setting, big enough to tap, read out properly.
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:encore_core/app.dart';
import 'package:encore_core/core/appearance.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/ui/tab_bar.dart';
import 'package:encore_core/ui/tab_icons.dart';
import 'package:flutter/rendering.dart' show RenderBox, RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _four = ['home', 'discover', 'library', 'search'];

Future<List<int>> _pump(
  WidgetTester t, {
  NavLabels labels = NavLabels.always,
  List<String> tabs = _four,
  int selected = 0,
  Size size = const Size(412, 915),
  double textScale = 1,
  Settings settings = const Settings(),
}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final taps = <int>[];
  await t.pumpWidget(
    MaterialApp(
      theme: encoreTheme(
        ColorScheme.fromSeed(seedColor: const Color(0xFF6750A4), brightness: Brightness.dark),
        settings,
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(
        bottomNavigationBar: EncoreTabBar(
          tabs: [for (final k in tabs) navDestinations[k]!],
          selected: selected,
          onSelected: taps.add,
          labels: labels,
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  return taps;
}

/// The tabs' icons, left to right.
List<Rect> _icons(WidgetTester t) =>
    [for (final e in find.byType(TabIcon).evaluate()) t.getRect(find.byWidget(e.widget))]
      ..sort((a, b) => a.left.compareTo(b.left));

void main() {
  for (final labels in NavLabels.values) {
    testWidgets('names ${labels.name}: every icon sits on one line, whichever tab is open', (t) async {
      final tops = <double>{};
      for (var open = 0; open < _four.length; open++) {
        await _pump(t, labels: labels, selected: open);
        final icons = _icons(t);
        expect(icons, hasLength(4));
        tops.addAll(icons.map((r) => r.top));
        // and they are spread evenly
        final gaps = [for (var i = 1; i < icons.length; i++) icons[i].left - icons[i - 1].left];
        expect(gaps.every((g) => (g - gaps.first).abs() < 0.01), isTrue, reason: '$gaps');
      }
      expect(tops, hasLength(1), reason: 'icons at different heights: $tops');
    });
  }

  testWidgets('names show under every tab, under the open one only, or not at all', (t) async {
    double shown(String name) =>
        t.widget<AnimatedOpacity>(find.ancestor(of: find.text(name), matching: find.byType(AnimatedOpacity))).opacity;
    await _pump(t, labels: NavLabels.always, selected: 2);
    expect(
      [
        for (final n in ['Home', 'Discover', 'Library', 'Search']) shown(n),
      ],
      [1, 1, 1, 1],
    );
    await _pump(t, labels: NavLabels.selected, selected: 2);
    expect(
      [
        for (final n in ['Home', 'Discover', 'Library', 'Search']) shown(n),
      ],
      [0, 0, 1, 0],
    );
    await _pump(t, labels: NavLabels.never, selected: 2);
    expect(find.text('Library'), findsNothing);
    // without names the bar is lower, and a long press still says which tab it is
    expect(t.getSize(find.byType(EncoreTabBar)).height, 52);
    expect(find.byWidgetPredicate((w) => w is Tooltip && w.message == 'Library'), findsOneWidget);
  });

  testWidgets('a tab is the whole column, not just its icon', (t) async {
    final handle = t.ensureSemantics();
    for (final labels in NavLabels.values) {
      final taps = await _pump(t, labels: labels, size: const Size(320, 568), textScale: 1.3);
      await expectLater(t, meetsGuideline(androidTapTargetGuideline));
      await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
      // the very corner of the bar still opens the last tab
      final bar = t.getRect(find.byType(EncoreTabBar));
      await t.tapAt(bar.bottomRight - const Offset(12, 4));
      await t.tapAt(bar.topLeft + const Offset(12, 4));
      expect(taps, [3, 0]);
    }
    handle.dispose();
  });

  testWidgets('read out as tabs: the name, which of how many, and whether it is the open one', (t) async {
    final handle = t.ensureSemantics();
    await _pump(t, selected: 1);
    final open = t.getSemantics(find.bySemanticsLabel(RegExp('^Discover')));
    expect(open.label, 'Discover\nTab 2 of 4');
    expect(open.flagsCollection.isSelected.toBoolOrNull(), isTrue);
    expect(open.flagsCollection.isButton, isTrue);
    final other = t.getSemantics(find.bySemanticsLabel(RegExp('^Home')));
    expect(other.flagsCollection.isSelected.toBoolOrNull(), isFalse);
    handle.dispose();
  });

  testWidgets('a narrow phone with large text: every name whole, all one size', (t) async {
    await _pump(t, size: const Size(320, 568), textScale: 1.3, selected: 3);
    final sizes = <double>{};
    for (final name in ['Home', 'Discover', 'Library', 'Search']) {
      final text = t.widget<Text>(find.text(name));
      sizes.add(text.style!.fontSize!);
      // drawn whole: as wide as the words need, inside its own tab
      final p = t.renderObject<RenderParagraph>(find.text(name));
      expect(p.size.width + 0.01, greaterThanOrEqualTo(p.getMaxIntrinsicWidth(double.infinity)), reason: name);
      final tab = t.getRect(find.ancestor(of: find.text(name), matching: find.byType(Tooltip)));
      expect(p.size.width, lessThanOrEqualTo(tab.width), reason: '$name is wider than its tab');
    }
    expect(sizes, hasLength(1));
    // (the test's typeface is far wider than the app's: here the names don't fit at the standard size)
    expect(sizes.single, lessThan(11));
    // on a phone with room they are written at the standard size
    await _pump(t, size: const Size(800, 900));
    expect(t.widget<Text>(find.text('Discover')).style!.fontSize, 11);
  });

  TabIcon icon(WidgetTester t, String key) => t.widget<TabIcon>(
    find.descendant(
      of: find.byWidgetPredicate((w) => w is Tooltip && w.message == navDestinations[key]!.label),
      matching: find.byType(TabIcon),
    ),
  );

  testWidgets('the open tab is coloured in, with no block behind it', (t) async {
    for (final labels in NavLabels.values) {
      for (var open = 0; open < _four.length; open++) {
        await _pump(t, labels: labels, selected: open);
        final cs = Theme.of(t.element(find.byType(EncoreTabBar))).colorScheme;
        // nothing is painted in the bar but the icons and the names
        expect(find.descendant(of: find.byType(EncoreTabBar), matching: find.byType(DecoratedBox)), findsNothing);
        for (var i = 0; i < _four.length; i++) {
          final it = icon(t, _four[i]);
          final why = '${_four[i]}, with ${_four[open]} open';
          expect(it.open, i == open ? 1 : 0, reason: why);
          expect(it.color, i == open ? cs.primary : cs.onSurfaceVariant, reason: why);
          expect(it.move, 0, reason: why);
        }
      }
    }
  });

  testWidgets('opening a tab colours its icon in, and the one left goes back to its outline', (t) async {
    Widget bar(int selected) => MaterialApp(
      home: Scaffold(
        bottomNavigationBar: EncoreTabBar(
          tabs: [for (final k in _four) navDestinations[k]!],
          selected: selected,
          onSelected: (_) {},
          labels: NavLabels.always,
        ),
      ),
    );
    await t.pumpWidget(bar(0));
    await t.pumpWidget(bar(2));
    await t.pump(const Duration(milliseconds: 80));
    expect(icon(t, 'home').open, inExclusiveRange(0, 1));
    expect(icon(t, 'library').open, inExclusiveRange(0, 1));
    await t.pumpAndSettle();
    expect(icon(t, 'home').open, 0);
    expect(icon(t, 'library').open, 1);
  });

  testWidgets('a tapped icon makes its move and comes back to rest, whether its tab was open or not', (t) async {
    for (final key in _four) {
      for (final open in [0, 3]) {
        final taps = await _pump(t, selected: open);
        await t.tap(find.text(navDestinations[key]!.label));
        expect(taps, [_four.indexOf(key)]);
        final seen = <double>[];
        await t.pump(); // the frame the move starts on
        for (var ms = 0; ms < EncoreTabBar.moveTime.inMilliseconds - 40; ms += 40) {
          await t.pump(const Duration(milliseconds: 40));
          seen.add(icon(t, key).move);
          // and no other icon stirs
          for (final other in _four.where((k) => k != key)) {
            expect(icon(t, other).move, 0, reason: '$other moved when $key was tapped');
          }
        }
        // it runs forward through the whole move
        expect(seen.first, greaterThan(0), reason: '$key never moved');
        expect(seen.last, greaterThan(0.85), reason: '$key stopped short');
        expect([for (var i = 1; i < seen.length; i++) seen[i] > seen[i - 1]], everyElement(isTrue));
        await t.pumpAndSettle();
        expect(icon(t, key).move, 0, reason: '$key did not come back to rest');
      }
    }
  });

  test('every move starts and ends at rest, with its parts stirring in between, and no two tabs share one', () {
    expect({for (final d in navDestinations.values) d.motion}, hasLength(navDestinations.length));
    for (final m in TabMotion.values) {
      final rest = tabIconPose(m, 0);
      final end = tabIconPose(m, 1);
      expect(end, hasLength(rest.length));
      for (var i = 0; i < rest.length; i++) {
        // (a part that turns may end a whole number of quarter turns or turns on: it looks the same)
        final d = (end[i] - rest[i]).abs();
        expect(
          d < 1e-9 || (d - math.pi / 2).abs() < 1e-9 || (d - 2 * math.pi).abs() < 1e-9,
          isTrue,
          reason: '${m.name}: part $i ends ${end[i]}, began ${rest[i]}',
        );
      }
      // every part moves at some point: several parts, each with its own timing
      expect(rest.length, greaterThanOrEqualTo(4), reason: m.name);
      final stirred = List.filled(rest.length, false);
      final peaks = <int>{};
      for (var i = 0; i < rest.length; i++) {
        var most = 0.0, at = 0;
        for (var k = 1; k < 100; k++) {
          final d = (tabIconPose(m, k / 100)[i] - rest[i]).abs();
          if (d > 1e-3) stirred[i] = true;
          if (d > most) (most, at) = (d, k);
        }
        peaks.add(at);
      }
      expect(stirred, everyElement(isTrue), reason: m.name);
      expect(peaks.length, greaterThan(1), reason: '${m.name}: its parts all move as one');
    }
  });

  /// What [painter] draws, in a box with [margin] px of room on every side of the icon's own 24, as RGBA bytes.
  Future<Uint8List> picture(WidgetTester t, TabIconPainter painter, {int margin = 8}) async {
    final side = 24 + 2 * margin;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..translate(margin.toDouble(), margin.toDouble());
    painter.paint(canvas, const Size.square(24));
    final image = recorder.endRecording().toImageSync(side, side);
    final bytes = (await t.runAsync(() => image.toByteData()))!.buffer.asUint8List();
    image.dispose();
    return bytes;
  }

  testWidgets('each icon is drawn the same before and after its move, and never leaves the room it has', (t) async {
    const white = Color(0xFFFFFFFF);
    // the room an icon has in the bar: 9 px above it at the least and more below (its name, or the bar's edge),
    // and a quarter of the narrowest bar's width to each side
    const margin = 8, side = 24 + 2 * margin;
    for (final m in TabMotion.values) {
      for (final open in [0.0, 1.0]) {
        TabIconPainter at(double move) => TabIconPainter(motion: m, open: open, move: move, color: white);
        final rest = await picture(t, at(0));
        expect(rest.any((b) => b != 0), isTrue, reason: '${m.name}: nothing drawn');
        expect(await picture(t, at(1)), rest, reason: '${m.name} (open $open) ends drawn differently');
        var changed = false;
        for (var k = 1; k < 20; k++) {
          final now = await picture(t, at(k / 20));
          if (!changed) {
            for (var i = 0; i < now.length; i++) {
              if (now[i] != rest[i]) {
                changed = true;
                break;
              }
            }
          }
          // nothing reaches the edge of the room
          for (var i = 0; i < side; i++) {
            for (final px in [i, (side - 1) * side + i, i * side, i * side + side - 1]) {
              expect(now[px * 4 + 3], 0, reason: '${m.name} at ${k / 20} (open $open) draws outside its room');
            }
          }
        }
        expect(changed, isTrue, reason: '${m.name}: the picture never changes');
      }
      // the outline and the coloured-in icon are different pictures
      expect(
        await picture(t, TabIconPainter(motion: m, open: 0, move: 0, color: white)),
        isNot(await picture(t, TabIconPainter(motion: m, open: 1, move: 0, color: white))),
        reason: m.name,
      );
    }
  });

  testWidgets('with animations off (Reduce motion, or the phone\'s own switch) a tap moves nothing', (t) async {
    final taps = <int>[];
    await t.pumpWidget(
      MaterialApp(
        builder: (context, child) =>
            MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: child!),
        home: Scaffold(
          bottomNavigationBar: EncoreTabBar(
            tabs: [for (final k in _four) navDestinations[k]!],
            selected: 0,
            onSelected: taps.add,
            labels: NavLabels.always,
          ),
        ),
      ),
    );
    final at = t.getRect(find.byWidget(icon(t, 'library')));
    final press = await t.startGesture(t.getCenter(find.text('Library')));
    await t.pump(const Duration(milliseconds: 150));
    await t.pump(const Duration(milliseconds: 150));
    expect(t.getRect(find.byWidget(icon(t, 'library'))), at);
    await press.up();
    for (var ms = 0; ms < EncoreTabBar.moveTime.inMilliseconds; ms += 40) {
      await t.pump(const Duration(milliseconds: 40));
      expect(icon(t, 'library').move, 0);
    }
    expect(taps, [2]);
  });

  testWidgets('a finger on a tab: the icon gives a little, and nothing lights up behind it', (t) async {
    await _pump(t, selected: 0);
    double width() {
      final box = t.renderObject<RenderBox>(find.byWidget(icon(t, 'search')));
      return (box.localToGlobal(const Offset(24, 0)) - box.localToGlobal(Offset.zero)).dx;
    }

    expect(width(), 24);
    final press = await t.startGesture(t.getCenter(find.text('Search')));
    await t.pump(const Duration(milliseconds: 150)); // long enough to be a press
    await t.pump(const Duration(milliseconds: 150)); // and for the icon to give
    expect(width(), lessThan(22), reason: 'the icon did not shrink');
    // no splash and no pressed colour: whatever ink the bar holds is invisible
    final ink = (Material.of(t.element(find.text('Search'))) as dynamic).debugInkFeatures as List<InkFeature>?;
    for (final f in ink ?? const <InkFeature>[]) {
      expect((f as InteractiveInkFeature).color.a, 0, reason: '$f');
    }
    await press.up();
    await t.pumpAndSettle();
    expect(width(), 24);
  });

  test('settings saved when one name was the standard move to every name, once', () {
    // what an older version saved: "open tab", whether chosen or not
    final old = Map<String, dynamic>.of(const Settings().toJson())
      ..remove('navNamesAlways')
      ..['navLabels'] = 'selected';
    expect(Settings.fromJson(old).navLabels, NavLabels.always);
    // "never" was always a choice, and stays
    expect(Settings.fromJson({...old, 'navLabels': 'never'}).navLabels, NavLabels.never);
    // choosing "open tab" now sticks, through saving and loading
    final chosen = Settings.fromJson(old).copyWith({'navLabels': 'selected'});
    expect(chosen.navLabels, NavLabels.selected);
    expect(Settings.fromJson(chosen.toJson()).navLabels, NavLabels.selected);
    // a new install, and the standard look, name every tab
    expect(const Settings().navLabels, NavLabels.always);
    expect(Look.encore.changes['navLabels'], 'always');
    expect(lookOf(Settings.fromJson(old)), Look.encore);
  });
}
