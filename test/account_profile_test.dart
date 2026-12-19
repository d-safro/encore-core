// Your picture and the name you show (Conductor's encore.account, through test/support/fake_server.dart):
// shown in the switcher, on the account page and in People; changed, removed and named from the account page;
// an admin changes someone's name or takes their picture away (never chooses one); each server error in plain
// words; another device's change arrives as a `profile` live event. Older servers keep the greyed-out line.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:encore_core/core/platform.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/accounts.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/events.dart';
import 'package:encore_core/data/jam.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/my_library.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/account_switcher.dart';
import 'package:encore_core/ui/screens/account.dart';
import 'package:encore_core/ui/screens/people.dart';
import 'package:encore_core/ui/screens/playlist_edit.dart' show CropScreen;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_audio.dart';
import 'support/avatar_cache.dart';
import 'support/fake_server.dart';

const _home = 'https://music.example.test';

class _NoSync extends SyncNotifier {
  @override
  Future<void> sync() async {}
}

class _Downloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

class _Jam extends JamNotifier {
  @override
  JamState build() => const JamState();
}

/// The event stream, fed by the test.
class _Events {
  final streams = <StreamController<List<int>>>[];
  Future<Stream<List<int>>> connect(String? last) async {
    final c = StreamController<List<int>>();
    streams.add(c);
    return c.stream;
  }

  void send(String text) => streams.last.add(utf8.encode(text));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const keyring = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late Map<String, String> stored;
  late Directory tmp;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    JustAudioPlatform.instance = FakeAudio();
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('account-profile');
    await databaseFactory.setDatabasesPath(tmp.path);
    libraryDb = await LibraryDb.open();
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    serverType = 'conductor';
    resetProfiles(on: true, start: {
      'demo': {'displayName': 'Sam Rivers', 'avatar': 'tok-sam'},
      'ann': {'displayName': 'Ann Lee', 'avatar': 'tok-ann'},
    });
    stored = {
      'server': _home,
      'user': 'demo',
      'pass': 'demo',
      'accounts': jsonEncode([
        {'server': _home, 'user': 'demo', 'pass': 'demo', 'db': 'encore.db'},
        {'server': _home, 'user': 'kids', 'pass': 'kids', 'db': 'encore-kids.db'},
      ]),
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(keyring, (call) async {
      final args = (call.arguments as Map?) ?? const {};
      final key = args['key'] as String?;
      switch (call.method) {
        case 'read':
          return stored[key];
        case 'write':
          stored[key!] = args['value'] as String;
        case 'delete':
          stored.remove(key);
        case 'deleteAll':
          stored.clear();
      }
      return null;
    });
    debugPickPicture = null;
    avatarCache = FakeAvatarCache(Directory('${tmp.path}/avatars')..createSync());
  });

  tearDown(() async {
    resetProfiles();
    serverType = 'navidrome';
    await libraryDb.close();
    await tmp.delete(recursive: true);
  });

  Future<ProviderContainer> pump(WidgetTester t, String start) async {
    final c = ProviderContainer(overrides: [
      syncProvider.overrideWith(_NoSync.new),
      downloadsProvider.overrideWith(_Downloads.new),
      jamProvider.overrideWith(_Jam.new),
      liveEventsProvider.overrideWithValue(null),
      clientProvider.overrideWith((ref) {
        final cr = ref.watch(accountProvider).value;
        return cr == null ? null : SubsonicClient(cr, httpClient: fakeServer());
      }),
    ]);
    addTearDown(c.dispose);
    audioHandler = EncoreAudioHandler(c);
    await t.runAsync(() => c.read(accountProvider.future));
    final router = GoRouter(initialLocation: start, routes: [
      GoRoute(path: '/switcher', builder: (_, _) => const Scaffold(body: AccountSwitcherPanel())),
      GoRoute(path: '/account', builder: (_, _) => const AccountScreen()),
      GoRoute(path: '/people', builder: (_, _) => const PeopleScreen()),
    ]);
    await t.pumpWidget(UncontrolledProviderScope(container: c, child: MaterialApp.router(routerConfig: router)));
    await settle(t);
    addTearDown(() async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 1));
    });
    return c;
  }

  /// The picture shown for [user], if it's a chosen one (else their letter): its cache key.
  List<String> pictures(WidgetTester t) => [
    for (final w in t.widgetList<CachedNetworkImage>(find.byType(CachedNetworkImage))) w.cacheKey ?? '',
  ];

  testWidgets('your chosen picture and name show in the switcher and on the page; no picture: the letter', (t) async {
    await pump(t, '/switcher');
    expect(find.text('Sam Rivers'), findsOneWidget);
    expect(find.text('demo · music.example.test'), findsOneWidget, reason: 'the username beside the chosen name');
    expect(pictures(t), [startsWith('$_home|avatar|demo|tok-sam|')]);
    expect(find.text('kids'), findsOneWidget, reason: 'not used yet here: no picture known, its letter shows');
    final w = t.widget<CachedNetworkImage>(find.byType(CachedNetworkImage));
    final u = Uri.parse(w.imageUrl);
    expect(u.path, endsWith('/rest/getAvatar'));
    expect(u.queryParameters, containsPair('username', 'demo'));
    expect(u.queryParameters, containsPair('v', 'tok-sam'));
    expect(int.parse(u.queryParameters['size']!), inInclusiveRange(32, 512));
  });

  testWidgets('a picture known from before shows for an account not in use', (t) async {
    final kids = SavedAccount(_home, 'kids', '', '').id;
    await prefs.setString('accountCard:$kids', jsonEncode({'displayName': 'The kids', 'kind': 'conductor', 'avatar': 'tok-k'}));
    await pump(t, '/switcher');
    expect(find.text('The kids'), findsOneWidget);
    expect(pictures(t), containsAll([startsWith('$_home|avatar|kids|tok-k|')]));
  });

  testWidgets('Change name: saved on the server, shown at once; empty shows the username again', (t) async {
    final c = await pump(t, '/account');
    expect(find.text('People see Sam Rivers'), findsOneWidget);
    await t.tap(find.text('Change name'));
    await settle(t);
    await t.enterText(find.byType(TextField), '  Samuel  ');
    await t.tap(find.text('Save'));
    await settle(t);
    expect(profileCalls, contains('setProfile displayName=Samuel'));
    expect(find.text('Name saved'), findsOneWidget);
    expect(find.text('Samuel'), findsWidgets);
    expect(c.read(currentAccountProvider)?.name, 'Samuel');

    await t.tap(find.text('Change name'));
    await settle(t);
    final field = t.widget<TextField>(find.byType(TextField));
    expect(field.maxLength, 64);
    await t.enterText(find.byType(TextField), '');
    await t.tap(find.text('Save'));
    await settle(t);
    expect(profiles['demo']?['displayName'], '');
    expect(find.text('People see your username, demo'), findsOneWidget);
  });

  testWidgets('Change picture: the one picked, made square and a JPEG on the device, goes to setAvatar', (t) async {
    final c = await pump(t, '/account');
    debugPickPicture = (from) async => Uint8List.fromList(fakeAvatarPng('new'));
    await t.tap(find.text('Change picture'));
    await settle(t);
    expect(find.text('Remove picture'), findsOneWidget, reason: 'there is one to remove');
    await t.tap(find.text(isDesktop ? 'Choose a picture' : 'Choose a file'));
    await settle(t);
    expect(find.byType(CropScreen), findsOneWidget);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300))); // the picture is read
    await t.pump();
    await t.tap(find.text('Done'));
    for (var i = 0; i < 20 && avatarsSent.isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await t.pump();
    }
    await settle(t);
    expect(avatarsSent, hasLength(1));
    expect(avatarsSent.single.take(2), [0xFF, 0xD8], reason: 'sent as a JPEG, whatever was picked');
    expect(find.text('Your picture is saved: your other devices show it too'), findsOneWidget);
    expect(c.read(currentAccountProvider)?.avatar, 'tok1');
    expect(pictures(t), contains(startsWith('$_home|avatar|demo|tok1|')));
  });

  testWidgets('Remove picture: back to your letter', (t) async {
    final c = await pump(t, '/account');
    await t.tap(find.text('Change picture'));
    await settle(t);
    await t.tap(find.text('Remove picture'));
    await settle(t);
    expect(profileCalls, contains('deleteAvatar'));
    expect(find.text('Picture removed'), findsOneWidget);
    expect(c.read(currentAccountProvider)?.avatar, '');
    expect(pictures(t), isEmpty);
  });

  testWidgets('People: pictures and names; an admin changes a name and takes a picture away, never chooses one', (t) async {
    await pump(t, '/people');
    expect(find.text('Sam Rivers (you)'), findsOneWidget);
    expect(find.text('Ann Lee'), findsOneWidget);
    expect(find.textContaining('ann · '), findsOneWidget, reason: 'the username beside the chosen name');
    expect(pictures(t), containsAll([startsWith('$_home|avatar|demo|tok-sam|'), startsWith('$_home|avatar|ann|tok-ann|')]));

    await t.tap(find.text('Ann Lee'));
    await settle(t);
    expect(find.text('Change name'), findsOneWidget);
    expect(find.text('Remove picture'), findsOneWidget);
    expect(find.textContaining('Choose'), findsNothing, reason: 'no choosing a picture for someone else');
    await t.tap(find.text('Remove picture'));
    await settle(t);
    expect(profileCalls, contains('deleteAvatar username=ann'));
    expect(find.text("Removed Ann Lee's picture"), findsOneWidget);
    expect(pictures(t), isNot(contains(startsWith('$_home|avatar|ann|'))));

    await t.tap(find.text('Ann Lee'));
    await settle(t);
    expect(find.text('Remove picture'), findsNothing, reason: 'none left');
    await t.tap(find.text('Change name'));
    await settle(t);
    expect(find.text('Name for ann'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'Annie');
    await t.tap(find.text('Save'));
    await settle(t);
    expect(profileCalls, contains('setProfile displayName=Annie&username=ann'));
    expect(find.text('Annie'), findsOneWidget);
  });

  testWidgets('an older server: picture and name stay greyed out with why', (t) async {
    resetProfiles(); // a Conductor before encore.account
    await pump(t, '/account');
    expect(find.text("Your server can't keep a picture or a name: it needs Conductor 1.14 or later"), findsOneWidget);
    expect(t.widget<ListTile>(find.widgetWithText(ListTile, 'Change picture and name')).enabled, isFalse);
    expect(find.text('Change name'), findsNothing);
    expect(pictures(t), isEmpty);
  });

  test("the server's refusals, in plain words", () {
    expect(profileError(SubsonicException(0, 'Server answered 413')), 'The picture is too large (8 MB at most)');
    expect(profileError(SubsonicException(10, 'The picture must be JPEG, PNG or WebP')), 'The picture must be JPEG, PNG or WebP');
    expect(profileError(SubsonicException(10, 'The picture is too small')), 'The picture is too small');
    expect(profileError(SubsonicException(50, 'not allowed')), startsWith("You can't change that"));
    expect(profileError(SubsonicException(70, 'User not found')), "There's no such account on the server");
  });

  test('setAvatar: a picture over 8 MB or not a picture is refused with why', () async {
    final c = SubsonicClient(const Credentials(_home, 'demo', 'demo'), httpClient: fakeServer());
    await expectLater(
      c.setAvatar(List.filled((8 << 20) + 1, 0xFF)),
      throwsA(predicate((e) => profileError(e!) == 'The picture is too large (8 MB at most)')),
    );
    await expectLater(
      c.setAvatar(utf8.encode('not a picture')),
      throwsA(predicate((e) => profileError(e!) == 'The picture must be JPEG, PNG or WebP')),
    );
    await expectLater(c.setProfile('x' * 65), throwsA(predicate((e) => profileError(e!).contains('too long'))));
  });

  test("another device's change (the profile live event) is fetched again", () async {
    final events = _Events();
    final live = LiveEvents(events.connect);
    addTearDown(live.stop);
    live.start();
    final c = ProviderContainer(overrides: [
      clientProvider.overrideWithValue(SubsonicClient(const Credentials(_home, 'demo', 'demo'), httpClient: fakeServer())),
      liveEventsProvider.overrideWithValue(live),
    ]);
    addTearDown(c.dispose);
    c.listen(profileChangesProvider, (_, _) {});
    final sub = c.listen(meProvider, (_, _) {});
    addTearDown(sub.close);
    expect((await c.read(meProvider.future))?.shownName, 'Sam Rivers');
    profiles['demo']!['displayName'] = 'Sam on the laptop';
    for (var i = 0; i < 50 && events.streams.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    events.send('id: a-1\nevent: hello\ndata: {"keepalive":20,"resumed":false,"events":["profile"]}\n\n');
    events.send('id: a-2\nevent: profile\ndata: {"username":"demo"}\n\n');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect((await c.read(meProvider.future))?.shownName, 'Sam on the laptop');
  });
}

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 100));
  }
}
