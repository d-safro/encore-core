// Two people's accounts on one device, on a server that keeps small things the same on all your devices
// (data/sync.dart): switching between them (data/account.dart) leaves each one's Home, skip buttons and "Not for
// me" as they were, here and on the server.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/devices.dart';
import 'package:encore_core/data/events.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/data/sync.dart';
import 'package:encore_core/playback/not_for_me.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _server = 'https://music.test';

class _NoSync extends SyncNotifier {
  @override
  Future<void> sync() async {}
}

class _Devices extends DevicesNotifier {
  _Devices(this.supported);
  final bool supported;
  @override
  DevicesState build() => DevicesState(supported: supported);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final ann = SavedAccount(_server, 'ann', 'pw', 'encore.db'), bob = SavedAccount(_server, 'bob', 'pw', 'encore-bob.db');
  late Directory tmp;
  late Map<String, Map<String, (Object?, int)>> kept; // the server's: user → key → (value, when)
  Completer<void>? hold; // the server answers syncGet only once this is done
  var clock = 1000;

  void put(String user, String key, Object value) => (kept[user] ??= {})[key] = (value, ++clock);
  Object? has(String user, String key) => kept[user]?[key]?.$1;

  final client = MockClient((req) async {
    final q = {...req.url.queryParameters, if (req.method == 'POST') ...req.bodyFields};
    final user = q['u']!;
    http.Response ok(Map<String, dynamic> sync) =>
        http.Response.bytes(utf8.encode(jsonEncode({'subsonic-response': {'status': 'ok', 'sync': sync}})), 200);
    switch (req.url.pathSegments.last) {
      case 'syncGet':
        final values = {for (final e in (kept[user] ?? const {}).entries) e.key: {'value': e.value.$1, 'at': e.value.$2}};
        await hold?.future;
        return ok({'values': values});
      case 'syncSet':
        put(user, q['key']!, jsonDecode(q['value']!) as Object);
        return ok({'value': {'at': clock}});
    }
    return ok({});
  });

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('account-sync');
    await databaseFactory.setDatabasesPath(tmp.path);
    libraryDb = await LibraryDb.open();
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    kept = {};
    hold = null;
    final stored = {
      'server': _server, 'user': 'ann', 'pass': 'pw',
      'accounts': jsonEncode([ann.toJson(), bob.toJson()]),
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
  });
  tearDown(() async {
    await libraryDb.close();
    await tmp.delete(recursive: true);
  });

  /// The device, signed in as ann. [synced]: the server has sync (Conductor), or not (Navidrome).
  Future<ProviderContainer> device({bool synced = true}) async {
    final c = ProviderContainer(overrides: [
      syncProvider.overrideWith(_NoSync.new),
      devicesProvider.overrideWith(() => _Devices(synced)),
      liveEventsProvider.overrideWithValue(null),
      offlineProvider.overrideWithValue(false),
      clientProvider.overrideWith((ref) => SubsonicClient(ref.watch(accountProvider).value!, httpClient: client)),
    ]);
    addTearDown(c.dispose);
    await c.read(accountProvider.future);
    if (synced) c.listen(syncServiceProvider, (_, _) {});
    return c;
  }

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 80));
  Future<void> to(ProviderContainer c, SavedAccount a) async {
    await c.read(accountProvider.notifier).switchTo(a);
    await settle();
  }

  const annHome = ['yourMixes', 'newest'], bobHome = ['playlists', 'random'];
  Map<String, Object> hides(String artist) => {'songs': [], 'artists': [artist]};
  Map<String, Object> skip(int n) => {'back': n, 'forward': n, 'for': 'everything'};
  void everyoneHasTheirOwn() {
    put('ann', 'homeSections', annHome);
    put('bob', 'homeSections', bobHome);
    put('ann', 'notForMe', hides('Ann hides'));
    put('bob', 'notForMe', hides('Bob hides'));
    put('ann', 'playerSkip', skip(5));
    put('bob', 'playerSkip', skip(60));
  }

  void expectOwn(String user, List<String> home, String hidden, int seconds) => expect(
    (has(user, 'homeSections'), jsonEncode(has(user, 'notForMe')), jsonEncode(has(user, 'playerSkip'))).toString(),
    (home, jsonEncode(hides(hidden)), jsonEncode(skip(seconds))).toString(),
    reason: '$user on the server',
  );

  test("each account's Home, skip buttons and \"Not for me\" stay its own, however often you switch", () async {
    everyoneHasTheirOwn();
    final c = await device();
    await settle();
    Settings set() => c.read(settingsProvider);
    for (var i = 0; i < 3; i++) {
      expect((set().homeSections, set().skipBack, notForMe().artists).toString(), (annHome, 5, ['Ann hides']).toString());
      await to(c, bob);
      expect((set().homeSections, set().skipBack, notForMe().artists).toString(), (bobHome, 60, ['Bob hides']).toString());
      await to(c, ann);
      expectOwn('ann', annHome, 'Ann hides', 5);
      expectOwn('bob', bobHome, 'Bob hides', 60);
    }
    // a change is still sent, for the one who made it
    c.read(settingsProvider.notifier).update({'homeSections': ['starred']});
    await blockArtist('Ann too');
    await to(c, bob);
    await to(c, ann);
    expect((set().homeSections, notForMe().artists).toString(), (['starred'], ['Ann hides', 'Ann too']).toString());
    expect(has('ann', 'homeSections'), ['starred']);
    expectOwn('bob', bobHome, 'Bob hides', 60);
  });

  test("a device from before (one Home and list for all): the other account's come from its server", () async {
    everyoneHasTheirOwn();
    // both have been here: what was agreed with the server is noted for each, the values themselves are ann's
    await prefs.setString('notForMe', jsonEncode(hides('Ann hides')));
    await prefs.setString('syncLast:notForMe@${bob.id}', jsonEncode(hides('Bob hides')));
    await prefs.setInt('syncAt:notForMe@${bob.id}', 1 << 40);
    await prefs.setString('syncLast:homeSections@${bob.id}', jsonEncode(bobHome));
    await prefs.setInt('syncAt:homeSections@${bob.id}', 1 << 40);
    await prefs.setString('syncLast:playerSkip@${bob.id}', jsonEncode(skip(60)));
    await prefs.setInt('syncAt:playerSkip@${bob.id}', 1 << 40);
    final c = await device();
    await settle();
    await to(c, bob);
    expectOwn('bob', bobHome, 'Bob hides', 60);
    expect(c.read(settingsProvider).homeSections, bobHome);
    expect(notForMe().artists, ['Bob hides']);
    await to(c, ann);
    expectOwn('ann', annHome, 'Ann hides', 5);
  });

  test('a server without sync: the list shared until now stays with both accounts, then each has its own', () async {
    await prefs.setString('notForMe', jsonEncode(hides('Shared')));
    await prefs.setString('queue@${bob.id}', 'queue of bob'); // bob has been here
    final c = await device(synced: false);
    await to(c, bob);
    expect(notForMe().artists, ['Shared']);
    await blockArtist('Bob hides');
    await to(c, ann);
    expect(notForMe().artists, ['Shared']);
    await unblockArtist('Shared');
    await to(c, bob);
    expect(notForMe().artists, ['Shared', 'Bob hides']);
  });

  test('a sync still waiting for the server when you switch puts nothing of one account in the other', () async {
    everyoneHasTheirOwn();
    final c = await device();
    await settle();
    await to(c, bob);
    await to(c, ann);
    c.read(settingsProvider.notifier).update({'homeSections': ['starred']});
    hold = Completer<void>();
    unawaited(c.read(syncServiceProvider.notifier).syncNow());
    await settle();
    await to(c, bob);
    hold!.complete();
    hold = null;
    await settle();
    expectOwn('bob', bobHome, 'Bob hides', 60);
    expect(has('ann', 'homeSections'), annHome, reason: "not bob's");
    await to(c, ann);
    expect(has('ann', 'homeSections'), ['starred']);
  });

  test("what another device changed is taken, not sent back: the server gives an object's keys in its own order", () async {
    put('ann', 'playerSkip', {'back': 5, 'for': 'everything', 'forward': 5}); // (Conductor: by the alphabet)
    put('ann', 'lyricsPicks', {'s1': {'a': 1, 'b': 2}});
    await prefs.setString('lyricsPicks', jsonEncode({'s1': {'b': 2, 'a': 1}}));
    final c = await device();
    await settle();
    final sent = clock;
    final sync = c.read(syncServiceProvider.notifier);
    await sync.syncNow();
    await sync.syncNow();
    expect(clock, sent, reason: 'nobody changed anything: nothing is sent');
    // changed here: sent once
    c.read(settingsProvider.notifier).update({'skipBack': 30});
    await sync.syncNow();
    expect((has('ann', 'playerSkip') as Map)['back'], 30);
    expect(clock, sent + 1);
    // the server gives it back in its order, and later as another device changed it
    put('ann', 'playerSkip', {'back': 60, 'for': 'everything', 'forward': 5});
    await sync.syncNow();
    await sync.syncNow();
    expect(c.read(settingsProvider).skipBack, 60);
    expect(clock, sent + 2, reason: 'only the change made elsewhere');
  });
}
