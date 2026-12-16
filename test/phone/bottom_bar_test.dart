// The phone's bottom bar (the mini player and the tabs under it) in each of its settings.
// Run as the phone (see test/support/phone_rig.dart); ENCORE_SHOTS=<folder> keeps a picture of each.
import 'dart:ui' show Size;

import 'package:encore_core/core/appearance.dart';
import 'package:encore_core/ui/tab_bar.dart';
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

  // five tabs (Audiobooks joins when you sign in to Audiobookshelf) on the smallest phone, with large text
  for (final labels in ['always', 'selected', 'never']) {
    testWidgets('five tabs on a small phone, names $labels', (t) async {
      if (!asPhone) return;
      await pumpPhone(
        t,
        '/audiobooks',
        size: const Size(320, 568),
        textScale: 1.3,
        settings: {'navLabels': labels, 'navTabs': ['home', 'discover', 'library', 'search', 'audiobooks']},
      );
      await shot(t, 'bar/five-$labels');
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

  testWidgets('the Audiobooks tab lights up when it is the open one', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/audiobooks', settings: {'navTabs': ['home', 'discover', 'library', 'search', 'audiobooks']});
    expect(open(t), 4);
  });
}
