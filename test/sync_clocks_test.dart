// Settings kept the same on all your devices (data/sync.dart) when one device's clock is behind another's: a change made
// there still reaches the others. The pretend server decides as Conductor's syncSet does: the time sent with a change
// decides, and it answers what it kept.
import 'dart:convert';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/devices.dart';
import 'package:encore_core/data/events.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/data/sync.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Devices extends DevicesNotifier {
  @override
  DevicesState build() => const DevicesState(supported: true);
}

class _Server {
  /// How far its clock (and the other device's) is ahead of this device's.
  int ahead = 0;
  int get now => DateTime.now().millisecondsSinceEpoch + ahead;
  final kept = <String, (Object?, int)>{};
  var refused = 0;

  /// Runs once, when this device's next change arrives (another device was a moment sooner).
  void Function()? before;

  void put(String key, Object? value, int at) {
    if (at > now + 60000) at = now + 60000;
    if (at >= (kept[key]?.$2 ?? 0)) {
      kept[key] = (value, at);
    } else {
      refused++;
    }
  }

  Map<String, dynamic> _said(String k) => {'value': kept[k]!.$1, 'at': kept[k]!.$2};

  late final client = MockClient((req) async {
    http.Response ok(Map<String, dynamic> sync) => http.Response(jsonEncode({'subsonic-response': {'status': 'ok', 'sync': sync}}), 200);
    final q = {...req.url.queryParameters, if (req.method == 'POST') ...req.bodyFields};
    switch (req.url.pathSegments.last) {
      case 'syncGet':
        return ok({'values': {for (final k in kept.keys) k: _said(k)}});
      case 'syncSet':
        final first = before;
        before = null;
        first?.call();
        final had = refused;
        put(q['key']!, jsonDecode(q['value']!), int.parse(q['at']!));
        return ok({'value': _said(q['key']!), 'changed': refused == had});
    }
    return ok({});
  });
}

void main() {
  late _Server server;
  late SyncNotifierService sync;
  const picks = 'smartShuffleHidden', done = 'podcastDone';
  Object? here(String key) => jsonDecode(prefs.getString(key)!);

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({'deviceId': 'desktop-0000000001'});
    prefs = await SharedPreferences.getInstance();
    server = _Server();
    final c = ProviderContainer(overrides: [
      clientProvider.overrideWithValue(SubsonicClient(const Credentials('https://music.test', 'ana', 'pw'), httpClient: server.client)),
      liveEventsProvider.overrideWithValue(null),
      devicesProvider.overrideWith(_Devices.new),
    ]);
    addTearDown(c.dispose);
    sync = c.read(syncServiceProvider.notifier);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });

  for (final (name, ahead) in [('agree', 0), ('are half a minute apart', 30000), ('are three hours apart', 3 * 3600 * 1000)]) {
    test('a change made here after one made elsewhere syncs when the clocks $name', () async {
      server.ahead = ahead;
      server.put(picks, ['phone'], server.now);
      server.put(done, ['a'], server.now);
      await sync.syncNow();
      expect((here(picks), here(done)).toString(), "([phone], [a])");

      await prefs.setString(picks, '["desktop"]');
      await prefs.setString(done, '["a","b"]');
      await sync.syncNow();
      expect(server.kept[picks]!.$1, ['desktop']);
      expect(server.kept[done]!.$1, ['a', 'b']);
      // the other device goes on from there
      server.put(done, ['a', 'b', 'c'], server.now + 5000);
      await sync.syncNow();
      expect(here(done), ['a', 'b', 'c'], reason: 'the episode marked played here is no longer marked');
    });
  }

  test('a change the server refuses, as another device was a moment sooner, is not taken as agreed', () async {
    server.put(picks, ['phone'], server.now - 1000);
    server.put(done, ['a'], server.now - 1000);
    await sync.syncNow();
    for (final (key, theirs) in [(picks, ['tablet']), (done, ['a', 'c'])]) {
      await prefs.setString(key, key == picks ? '["desktop"]' : '["a","b"]');
      server.before = () => server.put(key, theirs, server.now + 20000);
      await sync.syncNow();
      expect(server.kept[key]!.$1, theirs);
      await sync.syncNow();
    }
    expect(server.refused, 2);
    expect(here(picks), server.kept[picks]!.$1, reason: 'the devices disagree from then on');
    expect((here(done), server.kept[done]!.$1).toString(), '([a, c, b], [a, c, b])');
  });
}
