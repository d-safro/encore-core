// Encore's page opened on a plain http:// address: the browser has no safe place for a password there
// (data/safe_store.dart), so signing in works, nothing of it is written anywhere, and the page says so.
import 'dart:convert';
import 'dart:io';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/audiobooks.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/safe_store.dart';
import 'package:encore_core/ui/screens/login.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The browser's store on a page that isn't on https, or [error]s in another way.
class _Refuses implements FlutterSecureStorage {
  _Refuses([this.error]);
  final Object? error;
  @override
  dynamic noSuchMethod(Invocation i) => throw error ?? UnsupportedError('FlutterSecureStorageWeb only works in secure contexts');
}

class _NoSync extends SyncNotifier {
  @override
  Future<void> sync() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late HttpServer music;
  late Map<String, String> stored; // the device's password store
  late String server;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    HttpOverrides.global = null;
    tmp = await Directory.systemTemp.createTemp('safe-store');
    await databaseFactory.setDatabasesPath(tmp.path);
    libraryDb = await LibraryDb.open();
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    stored = {};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        final args = (call.arguments as Map?) ?? const {};
        switch (call.method) {
          case 'read':
            return stored[args['key']];
          case 'write':
            stored[args['key'] as String] = args['value'] as String;
          case 'delete':
            stored.remove(args['key']);
        }
        return null;
      },
    );
    music = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server = 'http://127.0.0.1:${music.port}';
    music.listen((r) {
      r.response.write(jsonEncode({'subsonic-response': {'status': 'ok'}}));
      r.response.close();
    });
  });
  tearDown(() async {
    await music.close(force: true);
    await libraryDb.close();
    await tmp.delete(recursive: true);
    await SafeStore.check(); // the device's again
  });

  ProviderContainer open() {
    final c = ProviderContainer(overrides: [syncProvider.overrideWith(_NoSync.new)]);
    addTearDown(c.dispose);
    return c;
  }

  test('signing in works, nothing of it is saved, and it ends with the page', () async {
    await SafeStore.check(device: _Refuses());
    expect(SafeStore.keeps, isFalse);
    final c = open();
    await c.read(accountProvider.future);
    await c.read(accountProvider.notifier).signIn(server, 'ann', 'geheim-ann');
    expect(c.read(accountProvider).value?.username, 'ann');
    await c.read(accountProvider.notifier).signIn(server, 'bob', 'geheim-bob'); // a second one, and back
    expect(await savedAccounts(), hasLength(2));
    await c.read(accountProvider.notifier).switchTo((await savedAccounts()).first);
    expect(c.read(accountProvider).value?.username, 'ann');
    await c.read(absAccountProvider.notifier).signIn(const AbsAccount('http://books', 'geheim-token', user: 'ann'));

    expect(stored, isEmpty);
    expect([for (final k in prefs.getKeys()) '$k=${prefs.get(k)}'].join('\n'), isNot(contains('geheim')));

    await SafeStore.check(device: _Refuses()); // loaded again
    expect(await open().read(accountProvider.future), isNull);
  });

  test('signing in again after that: your queue is there; somebody else gets theirs, not yours', () async {
    Future<void> page(String user, {required String? finds, String? leaves}) async {
      await SafeStore.check(device: _Refuses());
      final c = open();
      await c.read(accountProvider.future);
      await c.read(accountProvider.notifier).signIn(server, user, 'pw');
      expect(prefs.getString('queue'), finds, reason: user);
      if (leaves != null) await prefs.setString('queue', leaves);
    }

    await page('ann', finds: null, leaves: "ann's");
    await page('ann', finds: "ann's");
    await page('bob', finds: null, leaves: "bob's");
    await page('ann', finds: "ann's");
    await page('bob', finds: "bob's");
  });

  test('a store that works, or has a problem of its own, is used as before', () async {
    await SafeStore.check(device: _Refuses(PlatformException(code: 'KeyringLocked')));
    expect(SafeStore.keeps, isTrue);
    await SafeStore.check();
    expect(SafeStore.keeps, isTrue);
    expect(stored, isEmpty); // what it was asked with is gone
    final c = open();
    await c.read(accountProvider.future);
    await c.read(accountProvider.notifier).signIn(server, 'ann', 'pw');
    expect(stored['pass'], 'pw');
    expect(prefs.containsKey('pageAccount'), isFalse);
  });

  testWidgets('the sign-in page says it before you sign in, and only there', (t) async {
    for (final plain in [true, false]) {
      await SafeStore.check(device: plain ? _Refuses() : const FlutterSecureStorage());
      await t.pumpWidget(ProviderScope(key: UniqueKey(), child: const MaterialApp(home: LoginScreen())));
      expect(find.textContaining("doesn't save it"), plain ? findsOneWidget : findsNothing);
    }
  });
}
