// The phone's bottom tabs (ui/tab_bar.dart): an even row in every setting, big enough to tap, read out properly.
import 'package:encore_core/app.dart';
import 'package:encore_core/core/appearance.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/ui/tab_bar.dart';
import 'package:flutter/rendering.dart' show RenderBox, RenderObject, RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _four = ['home', 'discover', 'library', 'search'];
const _five = [..._four, 'audiobooks'];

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
    [for (final e in find.byType(Icon).evaluate()) t.getRect(find.byWidget(e.widget))]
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
      final taps = await _pump(t, labels: labels, tabs: _five, size: const Size(320, 568), textScale: 1.3);
      await expectLater(t, meetsGuideline(androidTapTargetGuideline));
      await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
      // the very corner of the bar still opens the last tab
      final bar = t.getRect(find.byType(EncoreTabBar));
      await t.tapAt(bar.bottomRight - const Offset(12, 4));
      await t.tapAt(bar.topLeft + const Offset(12, 4));
      expect(taps, [4, 0]);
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

  testWidgets('five tabs on a small phone with large text: every name whole, all one size', (t) async {
    await _pump(t, tabs: _five, size: const Size(320, 568), textScale: 1.3, selected: 4);
    final sizes = <double>{};
    for (final name in ['Home', 'Discover', 'Library', 'Search', 'Audiobooks']) {
      final text = t.widget<Text>(find.text(name));
      sizes.add(text.style!.fontSize!);
      // drawn whole: as wide as the words need, inside its own tab
      final p = t.renderObject<RenderParagraph>(find.text(name));
      expect(p.size.width + 0.01, greaterThanOrEqualTo(p.getMaxIntrinsicWidth(double.infinity)), reason: name);
      final tab = t.getRect(find.ancestor(of: find.text(name), matching: find.byType(Tooltip)));
      expect(p.size.width, lessThanOrEqualTo(tab.width), reason: '$name is wider than its tab');
    }
    expect(sizes, hasLength(1));
    // on a phone with room they are written at the standard size
    await _pump(t, tabs: _five, size: const Size(800, 900));
    expect(t.widget<Text>(find.text('Audiobooks')).style!.fontSize, 11);
  });

  testWidgets('the open tab is coloured in, with no block behind it', (t) async {
    for (final labels in NavLabels.values) {
      for (var open = 0; open < _five.length; open++) {
        await _pump(t, labels: labels, tabs: _five, selected: open);
        final cs = Theme.of(t.element(find.byType(EncoreTabBar))).colorScheme;
        // nothing is painted in the bar but the icons and the names
        expect(find.descendant(of: find.byType(EncoreTabBar), matching: find.byType(DecoratedBox)), findsNothing);
        for (var i = 0; i < _five.length; i++) {
          final tab = navDestinations[_five[i]]!;
          final icon = find.byIcon((i == open ? tab.selectedIcon : tab.icon).icon!);
          expect(icon, findsOneWidget, reason: '${tab.label}, with ${_five[open]} open');
          expect(
            IconTheme.of(t.element(icon)).color,
            i == open ? cs.primary : cs.onSurfaceVariant,
            reason: '${tab.label}, with ${_five[open]} open',
          );
        }
      }
    }
  });

  /// How the tab's icon is drawn now: where and at what size and angle (its paint transform, read off two points).
  (Offset, Offset) drawn(WidgetTester t, String key) {
    final tab = find.byWidgetPredicate((w) => w is Tooltip && w.message == navDestinations[key]!.label);
    final box = t.renderObject<RenderBox>(find.descendant(of: tab, matching: find.byType(Icon)).first);
    return (box.localToGlobal(Offset.zero), box.localToGlobal(const Offset(24, 24)));
  }

  testWidgets('a tapped icon makes its own move and comes back to rest, whether its tab was open or not', (t) async {
    for (final key in _five) {
      for (final open in [0, 4]) {
        final taps = await _pump(t, tabs: _five, selected: open);
        final rest = {for (final k in _five) k: drawn(t, k)};
        await t.tap(find.text(navDestinations[key]!.label));
        expect(taps, [_five.indexOf(key)]);
        var moved = false;
        for (var ms = 0; ms < EncoreTabBar.moveTime.inMilliseconds; ms += 40) {
          await t.pump(const Duration(milliseconds: 40));
          final now = drawn(t, key);
          if ((now.$1 - rest[key]!.$1).distance > 0.5 || (now.$2 - rest[key]!.$2).distance > 0.5) moved = true;
          // and no other icon stirs
          for (final other in _five.where((k) => k != key)) {
            expect(drawn(t, other), rest[other], reason: '$other moved when $key was tapped');
          }
        }
        expect(moved, isTrue, reason: '$key never moved');
        await t.pumpAndSettle();
        final after = drawn(t, key);
        expect((after.$1 - rest[key]!.$1).distance, lessThan(0.01), reason: '$key did not come back');
        expect((after.$2 - rest[key]!.$2).distance, lessThan(0.01), reason: '$key did not come back');
      }
    }
  });

  test('every move starts and ends at rest, stays inside the bar, and no two tabs share one', () {
    expect({for (final d in navDestinations.values) d.motion}, hasLength(navDestinations.length));
    for (final m in TabMotion.values) {
      for (final end in [0.0, 1.0]) {
        final at = EncoreTabBar.moveAt(m, end);
        expect(at.shift.distance, lessThan(1e-9), reason: '${m.name} at $end');
        expect(at.turn.abs(), lessThan(1e-9), reason: '${m.name} at $end');
        expect((at.size - const Offset(1, 1)).distance, lessThan(1e-9), reason: '${m.name} at $end');
      }
      var stirs = false;
      for (var i = 1; i < 100; i++) {
        final at = EncoreTabBar.moveAt(m, i / 100);
        if (at.shift.distance > 1 || at.turn.abs() > 0.05 || (at.size - const Offset(1, 1)).distance > 0.05) {
          stirs = true;
        }
        // an icon has 9 px above it at the least (the bar's edge and the room in its own box), and its neighbour
        // is further off than that
        expect(at.shift.dy, greaterThan(-8), reason: '${m.name} at ${i / 100}');
        expect(at.shift.dy, lessThan(1), reason: '${m.name} at ${i / 100}');
        expect(at.shift.dx.abs(), lessThan(6), reason: '${m.name} at ${i / 100}');
        expect(at.size.dx, inInclusiveRange(0.6, 1.3), reason: '${m.name} at ${i / 100}');
        expect(at.size.dy, inInclusiveRange(0.6, 1.3), reason: '${m.name} at ${i / 100}');
      }
      expect(stirs, isTrue, reason: m.name);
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
    final rest = drawn(t, 'library');
    final press = await t.startGesture(t.getCenter(find.text('Library')));
    await t.pump(const Duration(milliseconds: 150));
    await t.pump(const Duration(milliseconds: 150));
    expect(drawn(t, 'library'), rest);
    await press.up();
    for (var ms = 0; ms < EncoreTabBar.moveTime.inMilliseconds; ms += 40) {
      await t.pump(const Duration(milliseconds: 40));
      expect(drawn(t, 'library'), rest);
    }
    expect(taps, [2]);
  });

  testWidgets('a finger on a tab: the icon gives a little, and nothing lights up behind it', (t) async {
    await _pump(t, selected: 0);
    final rest = drawn(t, 'search');
    final press = await t.startGesture(t.getCenter(find.text('Search')));
    await t.pump(const Duration(milliseconds: 150)); // long enough to be a press
    await t.pump(const Duration(milliseconds: 150)); // and for the icon to give
    final held = drawn(t, 'search');
    expect((held.$2 - held.$1).dx, lessThan((rest.$2 - rest.$1).dx - 2), reason: 'the icon did not shrink');
    // no splash and no pressed colour: whatever ink the bar holds is invisible
    final ink = Material.of(t.element(find.text('Search'))) as RenderObject;
    expect(ink, paints..everything((method, args) => !args.any((a) => a is Paint && a.color.a > 0)));
    await press.up();
    await t.pumpAndSettle();
    expect(drawn(t, 'search'), rest);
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
