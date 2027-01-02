// What the screens offer in a browser, which has no equalizer, widget, microphone for "What's playing?" or
// notifications of its own (W1-11). Run as the phone (see test/support/phone_rig.dart): a browser gets its screens.
import 'package:encore_core/core/platform.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/phone_rig.dart';

void main() {
  setUpAll(setUpPhoneRig);
  tearDown(() => debugCapabilities = null);

  /// Everything written in Settings from its top to the end of Playback (further down are pictures the app brings).
  Future<Set<String>> readAll(WidgetTester t) async {
    final seen = <String>{};
    final list = find.byType(Scrollable).hitTestable().first;
    for (var i = 0; i < 180 && !seen.contains('Skip back'); i++) {
      seen.addAll([for (final w in t.widgetList<Text>(find.byType(Text))) w.data ?? '']);
      final at = t.state<ScrollableState>(list).position;
      at.jumpTo(at.pixels + 100); // (small steps: a big one went past the end of Playback to those pictures)
      await t.pump(const Duration(milliseconds: 100));
    }
    return seen;
  }

  const notThere = [
    'Equalizer',
    'Skip silence',
    'Add the widget to your home screen',
    'New podcast episodes',
    'Marquee · Concerts near you',
  ];

  for (final browser in [false, true]) {
    final where = browser ? 'a browser' : 'the phone';
    testWidgets('Settings in $where', skip: !asPhone, (t) async {
      if (browser) debugCapabilities = Capabilities.browser;
      await pumpPhone(t, '/settings');
      final seen = await readAll(t);
      expect([for (final n in notThere) if (seen.contains(n)) n], browser ? isEmpty : notThere);
      expect(seen, containsAll(['ReplayGain', 'Crossfade', 'Private session']));
    });

    testWidgets('Search and releases in $where', skip: !asPhone, (t) async {
      if (browser) debugCapabilities = Capabilities.browser;
      final router = await pumpPhone(t, '/search');
      expect(find.byTooltip('Pitch · What\'s playing?'), browser ? findsNothing : findsOneWidget);
      router.push('/following?tab=1');
      await settle(t);
      expect(find.text('Tell me about new releases'), browser ? findsNothing : findsOneWidget);
    });
  }

  testWidgets('the sound button opens what a browser can do: the speed and even loudness', skip: !asPhone, (t) async {
    debugCapabilities = Capabilities.browser;
    // (nobody answers for the device's volume there)
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('encore/audio'),
      (call) async => call.method == 'output' ? null : throw MissingPluginException(call.method),
    );
    await pumpPhone(t, '/player');
    await t.tap(find.text('This phone'));
    await settle(t);
    expect(find.text('Speed  1.00×'), findsOneWidget);
    expect(find.text('Even out loudness'), findsOneWidget);
    expect(find.byType(Slider), findsNWidgets(2), reason: 'the song\'s own, and the speed');
    for (final n in ['Volume', 'Pitch  1.00×', 'Change', 'Bluetooth devices', ...notThere]) {
      expect(find.text(n), findsNothing, reason: n);
    }
  });
}
