// The password was changed on another device: this one is refused by the server from then on. It says so and takes
// the new one, shows what's on the device meanwhile, and doesn't try the old one over and over (a server stops
// answering the right one too after a number of wrong ones).
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/devices.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/data/sync.dart';
import 'package:encore_core/ui/new_password.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _NoSync extends SyncNotifier {
  @override
  Future<void> sync() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late HttpServer srv;
  late Map<String, String> stored;
  late ProviderContainer c;
  var password = 'old', tooMany = false, proxySaysNo = false;
  final asked = <(String, bool)>[]; // every request, and whether its password was right

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    HttpOverrides.global = null; // real HTTP to the little server below
    srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    srv.listen((req) async {
      final q = {...req.uri.queryParameters};
      if (req.method == 'POST') q.addAll(Uri.splitQueryString(await utf8.decodeStream(req)));
      final right = q['t'] == md5.convert(utf8.encode('$password${q['s']}')).toString();
      final method = req.uri.pathSegments.last;
      asked.add((method, right));
      final body = tooMany || !right
          ? {
              'status': 'failed',
              'error': {'code': 40, 'message': tooMany ? 'Too many wrong passwords. Try again in a few minutes.' : 'Wrong username or password'},
            }
          : {
              'status': 'ok',
              if (method == 'getAlbumList2') 'albumList2': {'album': [{'id': 'al2', 'name': 'From the server'}]},
            };
      if (proxySaysNo) req.response.statusCode = 403;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'subsonic-response': {...body, 'version': '1.16.1'}}));
      await req.response.close();
    });
  });
  tearDownAll(() => srv.close(force: true));

  setUp(() async {
    HttpOverrides.global = null;
    password = 'old';
    tooMany = proxySaysNo = false;
    tmp = await Directory.systemTemp.createTemp('new-password');
    await databaseFactory.setDatabasesPath(tmp.path);
    libraryDb = await LibraryDb.open();
    await libraryDb.replaceLibrary(
      artists: [], songs: [], playlists: [], playlistSongs: {},
      albums: [Album.fromJson({'id': 'al1', 'name': 'On the device', 'artist': 'X'})],
    );
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    final server = 'http://127.0.0.1:${srv.port}';
    stored = {
      'server': server, 'user': 'ann', 'pass': 'old',
      'accounts': jsonEncode([SavedAccount(server, 'ann', 'old', 'encore.db').toJson()]),
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        final args = (call.arguments as Map?) ?? const {};
        if (call.method == 'read') return stored[args['key']];
        if (call.method == 'write') stored[args['key'] as String] = args['value'] as String;
        return null;
      },
    );
    c = ProviderContainer(overrides: [
      syncProvider.overrideWith(_NoSync.new),
      noNetworkProvider.overrideWithValue(false),
    ]);
  });
  tearDown(() async {
    c.dispose();
    await libraryDb.close();
    await tmp.delete(recursive: true);
  });

  Future<void> a(int ms) => Future<void>.delayed(Duration(milliseconds: ms));
  Future<Object> albums() async {
    try {
      return [for (final x in await c.read(repoProvider).albums('alphabeticalByName')) x.name];
    } catch (e) {
      return friendlyError(e);
    }
  }

  Future<void> start() async {
    await c.read(accountProvider.future);
    c.listen(offlineProvider, (_, _) {});
    c.listen(syncServiceProvider, (_, _) {});
    c.listen(devicesProvider, (_, _) {});
    await a(300);
    expect(await albums(), ['From the server']);
    expect(c.read(offlineProvider), isFalse);
  }

  test('changed on another device while this one is open: the copy here shows, and the old one is not tried over and over', () async {
    await start();
    password = 'new';
    asked.clear();
    await albums(); // you open a page
    await a(300);
    expect(c.read(loginRefusedProvider), isTrue);
    expect(await albums(), ['On the device']);
    final tried = asked.length;
    expect(tried, lessThan(6));

    // whatever else asks, the server isn't
    for (var i = 0; i < 20; i++) {
      await expectLater(c.read(clientProvider)!.call('getStarred2'), throwsA(isA<LoginRefused>()));
      await c.read(syncServiceProvider.notifier).syncNow();
    }
    expect(asked.length, tried);

    // not the new one: said so, nothing changes
    await expectLater(c.read(accountProvider.notifier).newPassword('typo'), throwsA(isA<SubsonicException>()));
    expect(stored['pass'], 'old');
    expect(c.read(loginRefusedProvider), isTrue);

    await c.read(accountProvider.notifier).newPassword('new');
    await a(300);
    expect(c.read(loginRefusedProvider), isFalse);
    expect(await albums(), ['From the server']);
    expect(stored['pass'], 'new');
    expect((await savedAccounts()).single.pass, 'new');
  });

  test('opened after the change: known at once; and right again by itself when the server takes it after all', () async {
    password = 'new';
    await c.read(accountProvider.future);
    c.listen(offlineProvider, (_, _) {});
    await a(300);
    expect(c.read(loginRefusedProvider), isTrue);
    password = 'old';
    await c.read(serverReachableProvider.notifier).check();
    expect(c.read(loginRefusedProvider), isFalse);
    expect(await albums(), ['From the server']);
  });

  test("too many wrong passwords (another device's), or a proxy's no, isn't taken for a changed password", () async {
    await start();
    tooMany = true;
    await albums();
    await a(300);
    expect(c.read(loginRefusedProvider), isFalse);
    tooMany = false;
    proxySaysNo = true;
    await albums();
    await a(300);
    expect(c.read(loginRefusedProvider), isFalse);
  });

  testWidgets('a bar says so and takes the new one', (t) async {
    await t.runAsync(() async {
      password = 'new';
      await c.read(accountProvider.future);
      c.listen(offlineProvider, (_, _) {});
      await a(300);
    });
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: Scaffold(bottomNavigationBar: LoginRefusedBar())),
    ));
    expect(find.textContaining("doesn't take your password any more"), findsOneWidget);
    await t.tap(find.text('Type it'));
    await t.pumpAndSettle();
    Future<void> type(String s) async {
      await t.enterText(find.byType(TextField), s);
      await t.tap(find.text('Sign in'));
      for (var i = 0; i < 15; i++) {
        await t.runAsync(() => a(20));
        await t.pump(const Duration(milliseconds: 50));
      }
    }

    await type('typo');
    expect(find.text('Wrong username or password'), findsOneWidget);
    await type('new');
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining("doesn't take your password any more"), findsNothing);
    expect(find.text("You're signed in again"), findsOneWidget);
    expect(stored['pass'], 'new');
    await t.pumpWidget(const SizedBox());
    c.dispose(); // (its next look at the server)
    await t.pump(const Duration(minutes: 1));
  });
}
