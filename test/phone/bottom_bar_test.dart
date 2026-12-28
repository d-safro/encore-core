// The phone's bottom bar (the mini player and the tabs under it) in each of its settings.
// Run as the phone (see test/support/phone_rig.dart); ENCORE_SHOTS=<folder> keeps a picture of each.
import 'dart:ui' show Size;

import 'package:encore_core/core/appearance.dart';
import 'package:encore_core/data/audiobooks.dart';
import 'package:encore_core/ui/screens/audiobooks.dart';
import 'package:encore_core/ui/tab_bar.dart';
import 'package:flutter/widgets.dart' show Offset, Scrollable, ScrollableState;
import 'package:material_ui/material_ui.dart' show DefaultTabController, TabBarView;
import 'package:flutter_test/flutter_test.dart';

import '../support/phone_rig.dart';

void main() {
  setUpAll(setUpPhoneRig);

  for (final labels in ['always', 'selected', 'never']) {
    for (final mini in ['floating', 'slim', 'flat']) {
      for (final theme in ['dark', 'light']) {
        testWidgets('names $labels, mini player $mini ($theme)', (t) async {
          if (!asPhone) return;
          await pumpPhone(t, '/library', theme: theme, settings: {'navLabels': labels, 'miniPlayer': mini});
          await shot(t, 'bar/$labels-$mini-$theme');
        });
      }
    }
  }

  for (final look in Look.values) {
    testWidgets('the ${look.name} look', (t) async {
      if (!asPhone) return;
      await pumpPhone(t, '/home', settings: look.changes);
      await shot(t, 'bar/look-${look.name}');
    });
  }

  testWidgets('nothing playing', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/home', playing: false);
    await shot(t, 'bar/idle');
  });

  // the smallest phone, with large text
  for (final labels in ['always', 'selected', 'never']) {
    testWidgets('a small phone, names $labels', (t) async {
      if (!asPhone) return;
      await pumpPhone(t, '/search', size: const Size(320, 568), textScale: 1.3, settings: {'navLabels': labels});
      await shot(t, 'bar/small-$labels');
    });
  }

  int open(WidgetTester t) => t.widget<EncoreTabBar>(find.byType(EncoreTabBar)).selected;

  testWidgets('tapping a tab opens it, and its pages keep it lit', (t) async {
    if (!asPhone) return;
    final router = await pumpPhone(t, '/home');
    expect(open(t), 0);
    await t.tap(find.text('Search'));
    await settle(t);
    expect(open(t), 3);
    await t.tap(find.text('Library'));
    await settle(t);
    expect(open(t), 2);
    router.push('/album/al2');
    await settle(t);
    expect(open(t), 2);
  });

  testWidgets('the open tab, tapped again, goes back to the top of its page', (t) async {
    if (!asPhone) return;
    final router = await pumpPhone(t, '/library?tab=4'); // Songs
    final list = find.descendant(of: find.byType(TabBarView), matching: find.byType(Scrollable)).last;
    double scrolled() => t.state<ScrollableState>(list).position.pixels;
    await t.drag(list, const Offset(0, -600));
    await settle(t);
    expect(scrolled(), greaterThan(300));
    await t.tap(find.descendant(of: find.byType(EncoreTabBar), matching: find.text('Library')));
    await settle(t);
    expect(scrolled(), 0);
    expect(router.state.uri.path, '/library');
    expect(DefaultTabController.of(t.element(find.byType(TabBarView))).index, 4, reason: 'still on Songs');
    // from a page opened inside the tab, the tap still goes back to the tab's own page
    router.push('/album/al2');
    await settle(t);
    await t.tap(find.descendant(of: find.byType(EncoreTabBar), matching: find.text('Library')));
    await settle(t);
    expect(router.state.uri.path, '/library');
  });

  testWidgets('audiobooks have no tab: their page is opened from Settings, over the tab you were on', (t) async {
    if (!asPhone) return;
    // a tab an older version saved is not shown
    final router = await pumpPhone(
      t,
      '/library',
      settings: {
        'navTabs': ['home', 'discover', 'library', 'search', 'audiobooks'],
      },
    );
    final tabs = t.widget<EncoreTabBar>(find.byType(EncoreTabBar)).tabs;
    expect([for (final d in tabs) d.label], ['Home', 'Discover', 'Library', 'Search']);
    router.push('/audiobooks');
    await settle(t);
    expect(find.text('Audiobooks'), findsOneWidget); // the page's title, not a tab
    expect(open(t), 2);
    // and it has a way back
    expect(router.canPop(), isTrue);
  });

  testWidgets('signed in to Audiobookshelf, Home\'s Audiobooks row opens the page over the Home tab', (t) async {
    if (!asPhone) return;
    final router = await pumpPhone(
      t,
      '/home',
      overrides: [
        absAccountProvider.overrideWith(_SignedInToAbs.new),
        booksProvider.overrideWith((ref) async => const [Book(id: 'b1', title: 'Night Ferry', duration: 3600)]),
      ],
    );
    final title = find.descendant(of: find.byType(AudiobooksShelf), matching: find.text('Audiobooks'));
    await t.scrollUntilVisible(title, 300, scrollable: find.byType(Scrollable).first);
    await t.tap(find.descendant(of: find.byType(AudiobooksShelf), matching: find.text('See all')));
    await settle(t);
    expect(router.state.uri.path, '/audiobooks');
    expect(open(t), 0);
    expect(find.byType(EncoreTabBar), findsOneWidget);
    expect(find.descendant(of: find.byType(EncoreTabBar), matching: find.text('Audiobooks')), findsNothing);
  });
}

class _SignedInToAbs extends AbsAccountNotifier {
  @override
  AbsAccount? build() => const AbsAccount('https://abs.example.test', 'tok', user: 'demo');
}
