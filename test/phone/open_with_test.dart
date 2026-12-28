// "Open with Encore" on a music file: Android's Flutter side passes the file's address on as if it were a page of
// the app. The app opens (or stays where it is), never a "Page Not Found" with no way out.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:encore_core/ui/tab_bar.dart';

import '../support/phone_rig.dart';

void main() {
  setUpAll(setUpPhoneRig);

  void isApp() {
    expect(find.text('Page Not Found'), findsNothing);
    expect(find.byType(EncoreTabBar), findsOneWidget);
  }

  void startAt(WidgetTester t, String address) {
    t.platformDispatcher.defaultRouteNameTestValue = address;
    addTearDown(t.platformDispatcher.clearDefaultRouteNameTestValue);
  }

  for (final address in ['/', '/external/audio/media/1234', '/document/primary:Music/100% Love song.mp3']) {
    testWidgets('started at $address: Home', (t) async {
      startAt(t, address);
      await pumpPhone(t, '/home');
      isApp();
      expect(t.takeException(), isNull);
    }, skip: !asPhone);
  }

  testWidgets('started at a page of the app: that page', (t) async {
    startAt(t, '/settings');
    await pumpPhone(t, '/home'); // (goes nowhere by itself)
    isApp();
    expect(find.text('Settings'), findsWidgets);
  }, skip: !asPhone);

  testWidgets('signed out, started by opening a file: signing in, not an error', (t) async {
    startAt(t, '/external/audio/media/1234');
    await pumpPhone(t, '/login', signedIn: false);
    expect(find.text('Page Not Found'), findsNothing);
    expect(find.byType(EncoreTabBar), findsNothing);
  }, skip: !asPhone);

  testWidgets('already running: the page you were on stays', (t) async {
    startAt(t, '/');
    await pumpPhone(t, '/settings');
    final was = find.text('Settings').evaluate().length;
    expect(was, greaterThan(0));
    final msg = const JSONMethodCodec().encodeMethodCall(const MethodCall('pushRouteInformation', {
      'location': 'content://media/external/audio/media/1234',
      'state': null,
    }));
    await t.binding.defaultBinaryMessenger.handlePlatformMessage('flutter/navigation', msg, (_) {});
    await settle(t);
    isApp();
    expect(find.text('Settings'), findsNWidgets(was));
  }, skip: !asPhone);
}
