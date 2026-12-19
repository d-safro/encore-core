// Pictures and names (Conductor's encore.account) on phones of every size: the account page with your picture,
// the switcher, People with everyone's, a person's menu for an admin, the name editor and the picture menu.
// Run as the phone (see test/support/phone_rig.dart); ENCORE_SHOTS=<folder> keeps a picture of each in
// <folder>/account-profile/.
import 'dart:convert';
import 'dart:ui' show Offset, Size;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/ui/account_switcher.dart';
import 'package:flutter/widgets.dart' show Scrollable;
import 'package:flutter_test/flutter_test.dart';

import '../support/phone_rig.dart';

const _server = 'https://music.example.test';

final _keyring = {
  'accounts': jsonEncode([
    {'server': _server, 'user': 'demo', 'pass': 'demo', 'db': 'phone-test.db'},
    {'server': _server, 'user': 'kids', 'pass': 'pw', 'db': 'encore-kids.db'},
    {'server': 'https://friend.example.org', 'user': 'sam', 'pass': 'pw', 'db': 'encore-sam.db'},
  ]),
};

/// What the server keeps: demo (you) and ann chose a picture and a name; kids a long name only.
const _profiles = {
  'demo': {'displayName': 'Sam Rivers', 'avatar': 'tok-sam'},
  'ann': {'displayName': 'Ann Lee', 'avatar': 'tok-ann'},
  'kids': {'displayName': 'The kids, with a name far too long for one line', 'avatar': ''},
};

/// The card the switcher keeps for kids (known from when it was in use).
final _cards = {
  'accountCard:${SavedAccount(_server, 'kids', '', '').id}':
      jsonEncode({'displayName': 'The kids, with a name far too long for one line', 'kind': 'conductor', 'avatar': ''}),
};

Future<void> _open(WidgetTester t, String path, Size size, double scale) => pumpPhone(
  t,
  path,
  size: size,
  textScale: scale,
  serverKind: 'conductor',
  profiles: _profiles,
  keyring: _keyring,
  extraPrefs: _cards,
);

/// Lets the pictures be read from their files (real time) and drawn.
Future<void> _pictures(WidgetTester t) async {
  for (var i = 0; i < 4; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await t.pump(const Duration(milliseconds: 250));
  }
}

void main() {
  setUpAll(setUpPhoneRig);

  for (final (what, size, scale) in [
    ('phone', phoneSize, 1.0),
    ('small', const Size(320, 568), 1.3),
    ('narrow', const Size(360, 740), 1.0),
    ('sideways', const Size(915, 412), 1.0),
  ]) {
    testWidgets('the account page with a picture and a name ($what)', (t) async {
      if (!asPhone) return;
      await _open(t, '/account', size, scale);
      await _pictures(t);
      expect(find.text('Sam Rivers'), findsWidgets);
      expect(find.byType(CachedNetworkImage), findsOneWidget);
      await shot(t, 'account-profile/$what-page');
      await t.scrollUntilVisible(find.text('Change name'), 120, scrollable: find.byType(Scrollable).first);
      await settle(t);
      expect(find.text('People see Sam Rivers'), findsOneWidget);
    });

    testWidgets('the switcher with pictures ($what)', (t) async {
      if (!asPhone) return;
      await _open(t, '/home', size, scale);
      await t.tap(find.byType(AccountButton));
      await settle(t);
      await _pictures(t);
      expect(find.text('Sam Rivers'), findsOneWidget);
      expect(find.text('The kids, with a name far too long for one line'), findsOneWidget);
      await shot(t, 'account-profile/$what-switcher');
    });

    testWidgets('People with pictures and names, and a person\'s menu ($what)', (t) async {
      if (!asPhone) return;
      await _open(t, '/people', size, scale);
      await _pictures(t);
      expect(find.text('Sam Rivers (you)'), findsOneWidget);
      expect(find.text('Ann Lee'), findsOneWidget);
      await shot(t, 'account-profile/$what-people');
      await t.tap(find.text('Ann Lee'));
      await settle(t);
      await _pictures(t);
      expect(find.text('Remove picture'), findsOneWidget);
      await shot(t, 'account-profile/$what-person-menu');
    });
  }

  testWidgets('the picture menu and the name editor', (t) async {
    if (!asPhone) return;
    await _open(t, '/account', phoneSize, 1);
    await _pictures(t);
    await t.tap(find.text('Change picture'));
    await settle(t);
    expect(find.text('Choose from your photos'), findsOneWidget);
    expect(find.text('Remove picture'), findsOneWidget);
    await shot(t, 'account-profile/picture-menu');
    await t.tapAt(const Offset(200, 100)); // away from the sheet: it closes
    await settle(t);
    await t.scrollUntilVisible(find.text('Change name'), 120, scrollable: find.byType(Scrollable).first);
    await t.tap(find.text('Change name'));
    await settle(t);
    expect(find.text('Your name'), findsOneWidget);
    await shot(t, 'account-profile/name-editor');
  });

  testWidgets('the account page in the light theme', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/account', theme: 'light', serverKind: 'conductor', profiles: _profiles, keyring: _keyring);
    await _pictures(t);
    await shot(t, 'account-profile/light-page');
  });
}
