// Anonymous mode on the phone: its switch, the strip that says it's on, and searches that aren't remembered. Run as the
// phone (see test/support/phone_rig.dart).
import 'package:encore_core/core/anonymous.dart';
import 'package:encore_core/ui/anonymous.dart';
import 'package:encore_core/ui/screens/search.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/phone_rig.dart';

/// Something that reads and writes files (which pretend time doesn't do), and what the page then shows.
Future<void> _really(WidgetTester t, Future<void> Function() tap, bool Function() done) async {
  await tap();
  for (var i = 0; i < 100 && !done(); i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 100));
  }
  await settle(t);
}

void main() {
  setUpAll(setUpPhoneRig);
  tearDown(endAnonymous);

  testWidgets('switched on in Settings: every page says so, and a search is not kept', (t) async {
    final router = await pumpPhone(t, '/settings');
    expect(find.text('Turn off'), findsNothing);
    await t.scrollUntilVisible(find.byType(AnonymousSwitch), 300, scrollable: find.byType(Scrollable).first);
    await settle(t);
    final tile = find.descendant(of: find.byType(AnonymousSwitch), matching: find.byType(Switch));
    await _really(t, () => t.tap(tile), () => anonymous);
    expect(anonymous, isTrue);
    expect(t.widget<Switch>(tile).value, isTrue);

    router.go('/search');
    await settle(t);
    expect(find.descendant(of: find.byType(AnonymousStrip), matching: find.text('Anonymous mode')), findsOneWidget);
    await t.enterText(find.byType(EditableText).first, 'song');
    await t.testTextInput.receiveAction(TextInputAction.search);
    await settle(t);
    await settle(t);
    expect(recentSearches(), isEmpty);

    await _really(t, () => t.tap(find.text('Turn off')), () => router.state.uri.path == '/home');
    expect(anonymous, isFalse);
    expect(find.text('Turn off'), findsNothing);
    expect(router.state.uri.path, '/home');
  }, skip: !asPhone);

  for (final (name, size, scale) in [('small-big-text', const Size(320, 640), 2.0), ('common', phoneSize, 1.0)]) {
    testWidgets('the strip and the player say it: $name', (t) async {
      beginAnonymous();
      final router = await pumpPhone(t, '/home', size: size, textScale: scale);
      expect(find.byType(AnonymousStrip), findsOneWidget);
      expect(find.text('Turn off').hitTestable(), findsOneWidget);
      await shot(t, 'anonymous/home-$name');
      router.push('/player');
      await settle(t);
      expect(find.textContaining('Anonymous mode').hitTestable(), findsOneWidget);
      await shot(t, 'anonymous/player-$name');
      router.go('/settings');
      await settle(t);
      await t.scrollUntilVisible(find.byType(AnonymousSwitch), 300, scrollable: find.byType(Scrollable).first);
      await settle(t);
      await shot(t, 'anonymous/settings-$name');
      expect(t.takeException(), isNull);
    }, skip: !asPhone);
  }
}
