// Things that were there twice (handoff/plans/redundant-ui-review.md): each is now in one place, and each thing
// has one name. Runs as the desktop (`flutter test`) and as the phone (`--dart-define=ENCORE_FORM=phone`): the
// buttons that go on the desktop stay on the phone.
import 'package:encore_core/core/platform.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/ui/screens/appearance.dart' show homeSectionNames;
import 'package:encore_core/ui/screens/home.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Icons, ListTile, Scrollable;

import 'support/phone_rig.dart';

void main() {
  setUpAll(setUpPhoneRig);

  group('Home', () {
    testWidgets('Settings and Downloads buttons: only on the phone (the desktop has them in its sidebar)', (t) async {
      await pumpPhone(t, '/home');
      expect(find.byTooltip('Settings'), isDesktop ? findsNothing : findsOneWidget);
      expect(find.byTooltip('Downloads'), isDesktop ? findsNothing : findsOneWidget);
    });

    testWidgets('the stats shortcut is called "Your listening", like its page', (t) async {
      await pumpPhone(t, '/home');
      expect(find.bySemanticsLabel('Your listening'), findsOneWidget);
      expect(find.text('Your stats'), findsNothing);
    });
  });

  testWidgets('Library: Folders and Radio stations buttons only on the phone', (t) async {
    await pumpPhone(t, '/library');
    expect(find.byTooltip('Folders'), isDesktop ? findsNothing : findsOneWidget);
    expect(find.byTooltip('Radio stations'), isDesktop ? findsNothing : findsOneWidget);
    expect(find.byTooltip('Radio'), findsNothing);
  });

  testWidgets('the stations page is "Radio stations"', (t) async {
    await pumpPhone(t, '/radio');
    expect(find.text('Radio stations'), findsWidgets);
    expect(find.text('Internet radio'), findsNothing);
  });

  testWidgets('Artists tab: followed artists are "Following", as on the sidebar and their page', (t) async {
    await pumpPhone(t, '/library?tab=3');
    expect(find.text('Following'), findsOneWidget);
    expect(find.text('Followed artists'), findsNothing);
  });

  testWidgets('Settings: downloads are "Downloads"', (t) async {
    await pumpPhone(t, '/settings');
    final row = find.byIcon(Icons.offline_pin_outlined);
    await t.scrollUntilVisible(row, 150, scrollable: find.byType(Scrollable).first);
    expect(find.descendant(of: find.ancestor(of: row, matching: find.byType(ListTile)), matching: find.text('Downloads')),
        findsOneWidget);
    expect(find.text('Downloaded music'), findsNothing);
  });

  group('Home sections', () {
    test('"Recently played" is gone from the list ("Jump back in" shows those albums)', () {
      expect(homeSectionNames.containsKey('recent'), isFalse);
      expect(const Settings().homeSections, isNot(contains('recent')));
      expect(homeSectionNames['random'], HomeScreen.titles['random']); // "Something different", as Home shows it
      expect(homeSectionNames['starred'], 'Liked albums');
    });

    test('an order saved with "Recently played" in it still loads, without it', () {
      final old = Settings.fromJson({
        'homeMixesAdded': true,
        'homeSections': ['newest', 'recent', 'playlists'],
      });
      expect(old.homeSections, ['newest', 'playlists']);
      // and the same order coming from another device (data/sync.dart goes through update, so copyWith)
      final synced = const Settings().copyWith({
        'homeSections': ['recent', 'frequent'],
      });
      expect(synced.homeSections, ['frequent']);
    });

    testWidgets('Appearance opens with such an order, and the sections editor too', (t) async {
      await pumpPhone(t, '/appearance', settings: {
        'homeSections': ['recent', 'newest'],
      });
      await t.scrollUntilVisible(find.text('Sections'), 300, scrollable: find.byType(Scrollable).first);
      expect(find.text('Recently added'), findsOneWidget);
      expect(find.textContaining('Recently played'), findsNothing);
      await t.tap(find.text('Sections'));
      await settle(t);
      expect(find.text('Home screen sections'), findsOneWidget);
      expect(find.text('Recently played'), findsNothing);
      expect(find.text('Something different'), findsOneWidget);
    });
  });

  group('song menu', () {
    testWidgets('Song radio, no Instant mix; the heart is Like / Unlike', (t) async {
      await pumpPhone(t, '/liked');
      await t.tap(find.byTooltip('More').first);
      await settle(t);
      expect(find.text('Song radio'), findsOneWidget);
      expect(find.text('Instant mix'), findsNothing);
      expect(find.text('Play next'), findsOneWidget);
      expect(find.text('Add to queue'), findsOneWidget);
      expect(find.text('Unlike'), findsOneWidget); // a liked song
      expect(find.textContaining('favourites'), findsNothing);
    });

    testWidgets("from the player: no Play next or Add to queue for the song that's playing", (t) async {
      await pumpPhone(t, '/player');
      await t.tap(find.byTooltip('More').first);
      await settle(t);
      expect(find.text('Song radio'), findsOneWidget);
      expect(find.text('Play next'), findsNothing);
      expect(find.text('Add to queue'), findsNothing);
    });
  });
}
