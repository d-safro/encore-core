// The account switcher and the account page (ui/account_switcher.dart, ui/screens/account.dart): switching between
// accounts saved on the device (two on one server, one on another) keeps each one's queue; hosting a Jam asks
// first; signing out keeps the downloads; "Delete this account's downloads" deletes only this account's; Change
// password only where the server does it (Navidrome answers 501), and the new password is kept.
import 'dart:convert';
import 'dart:io';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/jam.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/account_switcher.dart';
import 'package:encore_core/ui/screens/account.dart';
import 'package:encore_core/ui/screens/people.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_audio.dart';

const _home = 'https://music.example.test'; // a Conductor
const _friend = 'https://friend.example.org'; // a Navidrome

class _NoSync extends SyncNotifier {
  @override
  Future<void> sync() async {}
}

/// Downloads that are only a list (nothing fetched); what was deleted is noted.
class _Downloads extends DownloadsNotifier {
  _Downloads(this.files);
  final Map<String, String> files;
  static final removed = <String>[];
  @override
  DownloadsState build() => DownloadsState(files: files, pins: const {'starred'});
  @override
  Future<void> remove(Iterable<String> ids) async {
    removed.addAll(ids);
    state = state.copy(files: {...state.files}..removeWhere((k, _) => ids.contains(k)));
  }

  @override
  Future<void> unpin(String key, List<Song> songs) async => state = state.copy(pins: {...state.pins}..remove(key));
}

/// A Jam you're hosting (or not); ending it is noted.
class _Jam extends JamNotifier {
  _Jam(this.hosting);
  final bool hosting;
  static var ended = 0;
  @override
  JamState build() => JamState(active: hosting, url: hosting ? 'https://jam.example/x' : null);
  @override
  Future<void> end() async {
    ended++;
    state = const JamState();
  }
}

/// The player, as far as switching sees it: leaving saves what it plays as the queue (the account's own
/// setting, put aside on a switch), coming back plays the queue it finds.
class _Player extends EncoreAudioHandler {
  _Player(super.container);
  String? playing;

  /// How long the server takes to take the queue being left.
  Duration slow = Duration.zero;
  final log = <String>[];
  @override
  Future<void> leaveServer() async {
    log.add('leave');
    if (playing != null) await prefs.setString('queue', playing!);
    if (slow > Duration.zero) await Future<void>.delayed(slow);
    playing = null;
  }

  @override
  Future<void> enterServer() async {
    log.add('enter');
    playing = prefs.getString('queue');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const keyring = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late Map<String, String> stored;
  late Directory tmp;
  final asked = <Uri>[];
  var passwordAnswer = 'ok'; // what the Conductor says to changePassword: ok, or 501

  http.Client serverAt(String base) => MockClient((req) async {
    final u = req.method == 'POST' ? req.url.replace(query: req.body) : req.url;
    asked.add(u);
    final method = u.pathSegments.last;
    final navidrome = base == _friend;
    if (method == 'changePassword' && (navidrome || passwordAnswer == '501')) return http.Response('Not implemented', 501);
    final body = switch (method) {
      'getUser' => {'user': {'username': u.queryParameters['username'], 'adminRole': false}},
      'getUsers' => {
        'users': {
          'user': [
            {'username': 'demo', 'adminRole': true},
            {'username': 'ann', 'adminRole': false},
          ],
        },
      },
      _ => <String, dynamic>{},
    };
    return http.Response(
      jsonEncode({
        'subsonic-response': {'status': 'ok', 'version': '1.16.1', 'type': navidrome ? 'navidrome' : 'conductor', ...body},
      }),
      200,
    );
  });

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    JustAudioPlatform.instance = FakeAudio();
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('account-area');
    await databaseFactory.setDatabasesPath(tmp.path);
    libraryDb = await LibraryDb.open(); // encore.db: the first account's
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    asked.clear();
    passwordAnswer = 'ok';
    _Downloads.removed.clear();
    _Jam.ended = 0;
    stored = {
      'server': _home,
      'user': 'demo',
      'pass': 'pw-demo',
      'accounts': jsonEncode([
        {'server': _home, 'user': 'demo', 'pass': 'pw-demo', 'db': 'encore.db'},
        {'server': _home, 'user': 'kids', 'pass': 'pw-kids', 'db': 'encore-kids.db'},
        {'server': _friend, 'user': 'sam', 'pass': 'pw-sam', 'db': 'encore-sam.db'},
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
        case 'readAll':
          return stored;
        case 'containsKey':
          return stored.containsKey(key);
      }
      return null;
    });
  });

  tearDown(() async {
    await libraryDb.close();
    await tmp.delete(recursive: true);
  });

  /// The app around [start] ('/switcher': a page with the switcher on it, or '/account'), signed in as demo.
  Future<(ProviderContainer, _Player)> pump(
    WidgetTester t,
    String start, {
    bool hostingJam = false,
    Map<String, String> downloads = const {},
  }) async {
    final c = ProviderContainer(overrides: [
      syncProvider.overrideWith(_NoSync.new),
      downloadsProvider.overrideWith(() => _Downloads(downloads)),
      jamProvider.overrideWith(() => _Jam(hostingJam)),
      clientProvider.overrideWith((ref) {
        final cr = ref.watch(accountProvider).value;
        return cr == null ? null : SubsonicClient(cr, httpClient: serverAt(cr.base));
      }),
    ]);
    addTearDown(c.dispose);
    final player = _Player(c);
    audioHandler = player;
    await t.runAsync(() => c.read(accountProvider.future));
    final router = GoRouter(initialLocation: start, routes: [
      GoRoute(path: '/switcher', builder: (_, _) => const Scaffold(body: AccountSwitcherPanel())),
      GoRoute(path: '/account', builder: (_, _) => const AccountScreen()),
      GoRoute(path: '/people', builder: (_, _) => const PeopleScreen()),
      GoRoute(path: '/home', builder: (_, _) => const Scaffold(body: Text('Home'))),
    ]);
    await t.pumpWidget(UncontrolledProviderScope(container: c, child: MaterialApp.router(routerConfig: router)));
    await settle(t);
    addTearDown(() async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 1));
    });
    return (c, player);
  }

  testWidgets('switching between two accounts on one server and one on another keeps each queue', (t) async {
    final (c, player) = await pump(t, '/switcher');
    expect(find.text('demo'), findsOneWidget);
    expect(find.text('music.example.test'), findsNWidgets(2), reason: 'demo (in use) and kids');
    expect(find.text('friend.example.org'), findsOneWidget);
    player.playing = 'queue of demo';

    // another account on the same server
    await t.tap(find.text('kids'));
    await settle(t);
    expect(c.read(accountProvider).value?.username, 'kids');
    expect(c.read(accountProvider).value?.base, _home);
    expect(stored['user'], 'kids');
    expect(libraryDb.file, 'encore-kids.db', reason: 'its own library and downloads');
    expect(player.log, ['leave', 'enter']);
    expect(player.playing, isNull, reason: "kids had nothing queued: demo's queue isn't played for kids");

    // now the one on another server (from the switcher, as it's listed after switching)
    player.playing = 'queue of kids';
    await t.tap(find.text('sam'));
    await settle(t);
    expect(c.read(accountProvider).value?.base, _friend);
    expect(libraryDb.file, 'encore-sam.db');
    expect(player.playing, isNull);
    // it learned it's a Navidrome, and says so
    expect(find.text('friend.example.org · Navidrome'), findsOneWidget);

    // and back: each one's queue is there as it was left
    await t.tap(find.text('demo'));
    await settle(t);
    expect(c.read(accountProvider).value?.username, 'demo');
    expect(libraryDb.file, 'encore.db');
    expect(player.playing, 'queue of demo');
    await t.tap(find.text('kids'));
    await settle(t);
    expect(player.playing, 'queue of kids');
    expect(_Jam.ended, 0);
  });

  for (final (second, gap) in [('kids', 0), ('kids', 40), ('kids', 150), ('sam', 40)]) {
    testWidgets('a second tap ($second, $gap ms later) while it switches changes nothing', (t) async {
      final (c, player) = await pump(t, '/switcher');
      player
        ..playing = 'queue of demo'
        ..slow = const Duration(milliseconds: 100);
      await prefs.setString('libraryPins', 'pins of demo');
      final kids = (await t.runAsync(savedAccounts))!.firstWhere((a) => a.user == 'kids');
      final demo = (await t.runAsync(savedAccounts))!.firstWhere((a) => a.user == 'demo');
      await prefs.setString('queue@${kids.id}', 'queue of kids');
      await prefs.setString('libraryPins@${kids.id}', 'pins of kids');
      final (first, again) = (t.getCenter(find.text('kids')), t.getCenter(find.text(second)));
      await t.tapAt(first);
      for (var i = 0; i < gap ~/ 10; i++) {
        await t.pump(const Duration(milliseconds: 10));
      }
      await t.tapAt(again);
      await settle(t);
      expect(c.read(accountProvider).value?.username, 'kids');
      expect((player.playing, prefs.getString('libraryPins')), ('queue of kids', 'pins of kids'));
      expect((prefs.getString('queue@${demo.id}'), prefs.getString('libraryPins@${demo.id}')), ('queue of demo', 'pins of demo'));
      await t.runAsync(() => libraryDb.downloads()); // its library file is open
    });
  }

  testWidgets('hosting a Jam: switching asks first, and ends the Jam only when you say so', (t) async {
    final (c, _) = await pump(t, '/switcher', hostingJam: true);
    await t.tap(find.text('kids'));
    await settle(t);
    expect(find.text('Switch to kids?'), findsOneWidget);
    expect(find.textContaining('it ends for the people in it'), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await settle(t);
    expect(c.read(accountProvider).value?.username, 'demo');
    expect(_Jam.ended, 0);

    await t.tap(find.text('kids'));
    await settle(t);
    await t.tap(find.text('End Jam and switch'));
    await settle(t);
    expect(_Jam.ended, 1);
    expect(c.read(accountProvider).value?.username, 'kids');
  });

  testWidgets('not hosting a Jam: switching asks nothing', (t) async {
    final (c, _) = await pump(t, '/switcher');
    await t.tap(find.text('sam'));
    await settle(t);
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.read(accountProvider).value?.username, 'sam');
  });

  testWidgets('signing out keeps the downloads; the next saved account takes over', (t) async {
    await t.runAsync(() => libraryDb.addDownload(const Song(id: 's1', title: 'One'), '/music/s1.flac', 1000));
    final (c, _) = await pump(t, '/account');
    await t.scrollUntilVisible(find.text('Sign out'), 200);
    await t.tap(find.text('Sign out'));
    await settle(t);
    expect(find.text('Sign out of demo?'), findsOneWidget);
    expect(find.text('Downloads stay on the computer.'), findsOneWidget);
    await t.tap(find.widgetWithText(FilledButton, 'Sign out'));
    await settle(t);
    expect(c.read(accountProvider).value?.username, 'kids');
    expect([for (final a in await t.runAsync(savedAccounts) ?? <SavedAccount>[]) a.user], ['kids', 'sam']);
    expect(await t.runAsync(() => LibraryDb.hasDownloads('encore.db')), isTrue, reason: 'kept for signing in again');
    expect(prefs.getKeys().where((k) => k.startsWith('accountCard:')).length, lessThanOrEqualTo(2));
  });

  testWidgets("Delete this account's downloads deletes them all, after asking", (t) async {
    final f = File('${tmp.path}/a.flac')..writeAsBytesSync(List.filled(3 << 20, 0));
    await pump(t, '/account', downloads: {'s1': f.path, 's2': f.path, 's3': '/gone.flac'});
    await t.scrollUntilVisible(find.text("Delete this account's downloads"), 200);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50))); // the size, from the file
    await settle(t);
    expect(find.text('3 songs, 3 MB on the computer'), findsOneWidget);
    await t.tap(find.text("Delete this account's downloads"));
    await settle(t);
    await t.tap(find.text('Cancel'));
    await settle(t);
    expect(_Downloads.removed, isEmpty);
    await t.tap(find.text("Delete this account's downloads"));
    await settle(t);
    await t.tap(find.widgetWithText(FilledButton, 'Delete'));
    await settle(t);
    expect(_Downloads.removed.toSet(), {'s1', 's2', 's3'});
    expect(find.text("Delete this account's downloads"), findsNothing, reason: 'nothing left to delete');
  });

  testWidgets('Change password: done on the server, then kept here; queue and downloads carry on', (t) async {
    final (c, player) = await pump(t, '/account');
    await t.scrollUntilVisible(find.text('Change password'), 200);
    await t.tap(find.text('Change password'));
    await settle(t);
    final fields = find.byType(TextField);
    await t.enterText(fields.at(0), 'wrong');
    await t.enterText(fields.at(1), 'new-secret');
    await t.enterText(fields.at(2), 'new-secret');
    await t.tap(find.text('Change'));
    await settle(t);
    expect(find.text("That isn't your password now"), findsOneWidget);
    expect(asked.where((u) => u.path.endsWith('/changePassword')), isEmpty);

    await t.enterText(fields.at(0), 'pw-demo');
    await t.enterText(fields.at(2), 'not-the-same');
    await t.tap(find.text('Change'));
    await settle(t);
    expect(find.text("The new passwords don't match"), findsOneWidget);

    await t.enterText(fields.at(2), 'new-secret');
    await t.tap(find.text('Change'));
    await settle(t);
    final sent = asked.where((u) => u.path.endsWith('/changePassword')).single.queryParameters;
    expect(sent['username'], 'demo');
    String hex(String s) => 'enc:${utf8.encode(s).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
    expect(sent['password'], hex('new-secret'));
    expect(sent['currentPassword'], hex('pw-demo'), reason: 'Conductor changes your own only with the one you have now');
    expect(find.text('Password changed'), findsOneWidget);
    expect(stored['pass'], 'new-secret');
    expect([for (final a in await t.runAsync(savedAccounts) ?? <SavedAccount>[]) if (a.user == 'demo') a.pass], ['new-secret']);
    expect(c.read(accountProvider).value?.password, 'new-secret');
    expect(player.log, isEmpty, reason: 'the player carries on');
    expect(libraryDb.file, 'encore.db');
  });

  testWidgets("People: an admin's own password asks for the one now; someone else's doesn't", (t) async {
    final (c, _) = await pump(t, '/people');
    await t.tap(find.text('ann'));
    await settle(t);
    await t.tap(find.text('Set a new password'));
    await settle(t);
    await t.enterText(find.byType(TextField), 'ann-secret');
    await t.tap(find.text('Save'));
    await settle(t);
    Map<String, String> sent() => asked.where((u) => u.path.endsWith('/changePassword')).last.queryParameters;
    expect((sent()['username'], sent()['password'], sent()['currentPassword']), ('ann', 'ann-secret', null));
    expect(c.read(accountProvider).value?.password, 'pw-demo');

    await t.tap(find.text('demo (you)'));
    await settle(t);
    await t.tap(find.text('Set a new password'));
    await settle(t);
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(3));
    await t.enterText(fields.at(0), 'pw-demo');
    await t.enterText(fields.at(1), 'new-secret');
    await t.enterText(fields.at(2), 'new-secret');
    await t.tap(find.text('Change'));
    await settle(t);
    expect((sent()['username'], sent()['currentPassword'] != null), ('demo', true));
    expect(c.read(accountProvider).value?.password, 'new-secret', reason: 'this device stays signed in');
  });

  testWidgets('Change password is hidden on Navidrome, and goes when a server answers 501', (t) async {
    // Navidrome: not offered
    stored['server'] = _friend;
    stored['user'] = 'sam';
    stored['pass'] = 'pw-sam';
    var (c, _) = await pump(t, '/account');
    await t.scrollUntilVisible(find.text('Add an account'), 200);
    expect(find.text('Change password'), findsNothing);
    expect(find.text("This server can't keep a picture or a name"), findsOneWidget);
    await t.pumpWidget(const SizedBox());

    // a server that says 501 when asked: told so, and the row goes
    stored['server'] = _home;
    stored['user'] = 'demo';
    stored['pass'] = 'pw-demo';
    passwordAnswer = '501';
    (c, _) = await pump(t, '/account');
    await t.scrollUntilVisible(find.text('Change password'), 200);
    await t.tap(find.text('Change password'));
    await settle(t);
    final fields = find.byType(TextField);
    await t.enterText(fields.at(0), 'pw-demo');
    await t.enterText(fields.at(1), 'new-secret');
    await t.enterText(fields.at(2), 'new-secret');
    await t.tap(find.text('Change'));
    await settle(t);
    expect(find.text("This server doesn't let apps change passwords"), findsOneWidget);
    expect(find.text('Change password'), findsNothing);
    expect(stored['pass'], 'pw-demo', reason: 'nothing changed');
    expect(c.read(accountProvider).value?.password, 'pw-demo');
  });

  testWidgets('picture and name: greyed out, with why', (t) async {
    await pump(t, '/account');
    final tile = t.widget<ListTile>(find.widgetWithText(ListTile, 'Change picture and name'));
    expect(tile.enabled, isFalse);
    expect(find.text("Your server can't keep a picture or a name: it needs Conductor 1.14 or later"), findsOneWidget);
  });

  for (final page in ['/account', '/switcher']) {
    testWidgets('$page meets the tap-target, label and contrast guidelines', (t) async {
      final semantics = t.ensureSemantics();
      await pump(t, page);
      await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
      await expectLater(t, meetsGuideline(androidTapTargetGuideline));
      await expectLater(t, meetsGuideline(textContrastGuideline));
      semantics.dispose();
    });
  }

  testWidgets('the button says whose account it is, for a screen reader', (t) async {
    final c = ProviderContainer(overrides: [
      syncProvider.overrideWith(_NoSync.new),
      downloadsProvider.overrideWith(() => _Downloads(const {})),
      jamProvider.overrideWith(() => _Jam(false)),
      clientProvider.overrideWith((ref) {
        final cr = ref.watch(accountProvider).value;
        return cr == null ? null : SubsonicClient(cr, httpClient: serverAt(cr.base));
      }),
    ]);
    addTearDown(c.dispose);
    await t.runAsync(() => c.read(accountProvider.future));
    final semantics = t.ensureSemantics();
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: Scaffold(body: Center(child: AccountButton()))),
    ));
    await settle(t);
    expect(find.bySemanticsLabel('Your account: demo. Switch accounts'), findsOneWidget);
    semantics.dispose();
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 1));
  });
}

/// Lets requests answer, the databases open and the page build.
Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 100));
  }
}
