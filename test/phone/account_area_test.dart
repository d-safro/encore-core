// The account switcher (your picture on Home) and the account page, on phones of every size: with several
// accounts saved, long names and addresses, a Navidrome and a Conductor. Run as the phone (see
// test/support/phone_rig.dart); ENCORE_SHOTS=<folder> keeps a picture of each in <folder>/account/.
import 'dart:convert';
import 'dart:ui' show Offset, Size;

import 'package:encore_core/ui/account_switcher.dart';
import 'package:flutter/widgets.dart' show Scrollable;
import 'package:flutter_test/flutter_test.dart';

import '../support/phone_rig.dart';

/// The account in use (the rig's demo login) and three more: one on the same server, two elsewhere, one with
/// a very long name and address.
final _keyring = {
  'accounts': jsonEncode([
    {'server': 'https://music.example.test', 'user': 'demo', 'pass': 'demo', 'db': 'phone-test.db'},
    {'server': 'https://music.example.test', 'user': 'kids', 'pass': 'pw', 'db': 'encore-kids.db'},
    {'server': 'https://friend.example.org', 'user': 'sam', 'pass': 'pw', 'db': 'encore-sam.db'},
    {
      'server': 'https://a-rather-long-address-for-a-music-server.home.example.net:10000',
      'user': 'someone.with.a.really.long.username@example.org',
      'pass': 'pw',
      'db': 'encore-long.db',
    },
  ]),
};

void main() {
  setUpAll(setUpPhoneRig);

  for (final (what, size, scale) in [
    ('phone', phoneSize, 1.0),
    ('small', const Size(320, 568), 1.3),
    ('narrow', const Size(360, 740), 1.0),
    ('sideways', const Size(915, 412), 1.0),
  ]) {
    for (final kind in ['navidrome', 'conductor']) {
      testWidgets('the account page ($what, $kind)', (t) async {
        if (!asPhone) return;
        await pumpPhone(t, '/account', size: size, textScale: scale, serverKind: kind, keyring: _keyring);
        expect(find.text('Your account'), findsOneWidget);
        await shot(t, 'account/$what-$kind-page');
        final list = find.byType(Scrollable).first;
        await t.scrollUntilVisible(find.text('Change picture and name'), 150, scrollable: list);
        expect(
          find.text(kind == 'conductor'
              ? "Your server can't keep a picture or a name: it needs Conductor 1.15 or later"
              : "This server can't keep a picture or a name"),
          findsOneWidget,
        );
        // the whole page, a bit at a time; Navidrome answers 501 to a password change, so no row for it there
        var sawPassword = false;
        for (var i = 0; i < 40 && find.text('Sign out').hitTestable().evaluate().isEmpty; i++) {
          sawPassword |= find.text('Change password').evaluate().isNotEmpty;
          await t.drag(list, const Offset(0, -80));
          await t.pump(const Duration(milliseconds: 200));
        }
        sawPassword |= find.text('Change password').evaluate().isNotEmpty;
        expect(sawPassword, kind != 'navidrome');
        expect(find.text('Sign out').hitTestable(), findsOneWidget);
        await settle(t);
        await shot(t, 'account/$what-$kind-page-end');
      });
    }

    testWidgets('the switcher from Home ($what)', (t) async {
      if (!asPhone) return;
      await pumpPhone(t, '/home', size: size, textScale: scale, keyring: _keyring);
      await t.tap(find.byType(AccountButton));
      await settle(t);
      expect(find.text('Manage your account'), findsOneWidget);
      expect(find.text('kids'), findsOneWidget);
      expect(find.text('friend.example.org'), findsOneWidget);
      expect(find.text('Add an account'), findsOneWidget);
      await shot(t, 'account/$what-switcher');
    });
  }

  testWidgets('Manage your account opens the page', (t) async {
    if (!asPhone) return;
    final router = await pumpPhone(t, '/home', keyring: _keyring);
    await t.tap(find.byType(AccountButton));
    await settle(t);
    await t.tap(find.text('Manage your account'));
    await settle(t);
    expect(router.state.uri.path, '/account');
  });

  testWidgets('Settings: you, opening the account page', (t) async {
    if (!asPhone) return;
    final router = await pumpPhone(t, '/settings', keyring: _keyring);
    await t.tap(find.text('demo').first);
    await settle(t);
    expect(router.state.uri.path, '/account');
  });
}
