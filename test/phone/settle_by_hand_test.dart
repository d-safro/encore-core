// "Songs to fix", "Fix details" and "I already have it" on the phone, with a pretend server that offers them:
// nothing overflows or throws, on a common phone, a small one with large text, and a phone held sideways.
// Run as the phone (see test/support/phone_rig.dart); ENCORE_SHOTS=<folder> keeps a picture of each.
import 'dart:ui' show Size;

import 'package:encore_core/data/song_details.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Scrollable;

import '../support/phone_rig.dart';

void main() {
  setUpAll(setUpPhoneRig);
  setUp(() => serverFixes = true);
  tearDown(() => serverFixes = false);

  for (final (what, theme, size, scale) in [
    ('dark', 'dark', phoneSize, 1.0),
    ('light', 'light', phoneSize, 1.0),
    ('small', 'dark', const Size(320, 568), 1.3),
    ('sideways', 'dark', const Size(915, 412), 1.0),
  ]) {
    testWidgets('songs to fix, and one song\'s details ($what)', (t) async {
      if (!asPhone) return;
      await pumpPhone(t, '/fix', theme: theme, size: size, textScale: scale);
      expect(find.text('Songs to fix'), findsOneWidget);
      await shot(t, '$what/fix');
      await t.scrollUntilVisible(find.text('Halo'), 100);
      await t.tap(find.text('Halo'));
      await settle(t);
      expect(find.textContaining('Fix details'), findsOneWidget);
      await shot(t, '$what/fix-details');
      await t.scrollUntilVisible(find.text('Suggested fixes'), 100, scrollable: find.byType(Scrollable).first);
      await shot(t, '$what/fix-details-suggested');
      expect(t.takeException(), isNull);
    });

    testWidgets('a song that wasn\'t found: what can be done, and "I already have it" ($what)', (t) async {
      if (!asPhone) return;
      await pumpPhone(t, '/getting', theme: theme, size: size, textScale: scale);
      await t.scrollUntilVisible(find.text('Missing Song'), 100);
      await t.tap(find.text('Missing Song'));
      await settle(t);
      expect(find.text('Send a file of mine'), findsOneWidget);
      await shot(t, '$what/getting-actions');
      await t.tap(find.text('I already have it'));
      await settle(t);
      expect(find.text('Which song is "Missing Song"?'), findsOneWidget);
      await shot(t, '$what/have-it');
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('Settings has the way in, for an admin', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/settings');
    await t.scrollUntilVisible(find.text('Songs to fix'), 200);
    expect(find.text('Songs to fix'), findsOneWidget);
  });

  testWidgets('a song\'s menu has "Fix details…", for an admin', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/liked');
    // the app asks this as it starts (lib/app.dart), so it's known before the first menu opens
    ProviderScope.containerOf(t.element(find.byTooltip('More').first)).listen(canFixDetailsProvider, (_, _) {});
    await settle(t);
    await t.tap(find.byTooltip('More').first);
    await settle(t);
    await t.scrollUntilVisible(find.text('Fix details…'), 200, scrollable: find.byType(Scrollable).last);
    expect(find.text('Fix details…'), findsOneWidget);
    await shot(t, 'dark/song-menu-fix');
  });
}
