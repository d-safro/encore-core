// The app opened (or switched to an account) while its server couldn't be reached: what it asks the server once for
// comes when the server answers, without the app being started again, and nothing of the account before is shown.
import 'dart:convert';
import 'dart:io';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/accounts.dart';
import 'package:encore_core/data/events.dart';
import 'package:encore_core/data/my_library.dart';
import 'package:encore_core/data/song_details.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _ann = Credentials('https://home.test', 'ann', 'pw'), _kids = Credentials('https://friend.test', 'kids', 'pw');

class _Account extends AccountNotifier {
  @override
  Future<Credentials?> build() async => _ann;
  void use(Credentials c) => state = AsyncData(c);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final down = <String>{};
  http.Response? Function(http.Request)? instead;
  late List<String> asked;

  http.Response ok(Map b) => http.Response(jsonEncode({'subsonic-response': {'status': 'ok', 'type': 'conductor', ...b}}), 200);
  final server = MockClient((req) async {
    final m = req.url.pathSegments.last;
    asked.add(m);
    if (down.contains(req.url.host)) throw const SocketException('no route');
    final other = instead?.call(req);
    if (other != null) return other;
    return switch (m) {
      'getOpenSubsonicExtensions' => ok({
        'openSubsonicExtensions': [for (final n in ['encore.events', 'encore.account', 'encore.tags']) {'name': n, 'versions': [1]}],
      }),
      'getUser' => ok({
        'user': {'username': req.url.queryParameters['username'], 'adminRole': true, if (req.url.host == 'home.test') 'displayName': 'Ann'},
      }),
      'eventStream' => http.Response(
        'id: a-1\nevent: hello\ndata: {"resumed":false,"events":[]}\n\n', 200, headers: {'content-type': 'text/event-stream'},
      ),
      _ => ok({}),
    };
  });

  setUp(() async {
    down.clear();
    instead = null;
    asked = [];
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    final saved = jsonEncode([for (final c in [_ann, _kids]) SavedAccount(c.server, c.username, c.password, '${c.username}.db').toJson()]);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => call.method == 'read' && (call.arguments as Map)['key'] == 'accounts' ? saved : null,
    );
  });

  ProviderContainer app() => ProviderContainer(overrides: [
    accountProvider.overrideWith(_Account.new),
    clientProvider.overrideWith((ref) {
      final cr = ref.watch(accountProvider).value;
      return cr == null ? null : SubsonicClient(cr, httpClient: server);
    }),
  ]);

  test("an admin's tools and your picture and name come once the server answers", () {
    fakeAsync((t) {
      down.add('home.test');
      final c = app();
      c.listen(canFixDetailsProvider, (_, _) {});
      c.listen(accountExtensionProvider, (_, _) {});
      t.elapse(const Duration(seconds: 10));
      expect((c.read(meProvider).value, c.read(accountExtensionProvider).value), (null, false));
      down.clear();
      t.elapse(const Duration(seconds: 31));
      expect(c.read(meProvider).value?.admin, isTrue);
      expect(c.read(canFixDetailsProvider), isTrue);
      expect(c.read(accountExtensionProvider).value, isTrue);
      // and it's not asked over and over
      asked.clear();
      t.elapse(const Duration(minutes: 10));
      expect(asked, isEmpty);
      c.dispose();
    });
  });

  test('live updates start once the server answers', () {
    fakeAsync((t) {
      down.add('home.test');
      final c = app();
      c.listen(accountProvider, (_, _) {});
      t.flushMicrotasks();
      final live = c.read(liveEventsProvider)!;
      t.elapse(const Duration(minutes: 5));
      expect(asked.length, inInclusiveRange(5, 12), reason: 'the pause between tries grows to a minute');
      down.clear();
      live.retryNow(); // the app comes to the front
      t.flushMicrotasks();
      expect((live.supported, live.connects), (true, 1));
      c.dispose();
      t.elapse(const Duration(minutes: 2));
    });
  });

  test("a server that says it doesn't have the calls isn't asked again", () {
    fakeAsync((t) {
      instead = (req) => req.url.path.endsWith('getUser')
          ? http.Response(jsonEncode({'subsonic-response': {'status': 'failed', 'error': {'code': 50, 'message': 'no'}}}), 200)
          : http.Response('not found', 404);
      final c = app();
      c.listen(meProvider, (_, _) {});
      c.listen(accountExtensionProvider, (_, _) {});
      t.flushMicrotasks();
      final live = c.read(liveEventsProvider)!;
      t.elapse(const Duration(minutes: 10));
      expect(live.supported, isFalse);
      expect(asked, hasLength(3));
      c.dispose();
    });
  });

  test("switching to an account whose server doesn't answer doesn't give it the name of the one before", () {
    fakeAsync((t) {
      final c = app();
      c.listen(currentAccountProvider, (_, _) {});
      t.elapse(const Duration(seconds: 1));
      expect(c.read(currentAccountProvider)!.name, 'Ann');
      down.add('friend.test');
      (c.read(accountProvider.notifier) as _Account).use(_kids);
      t.elapse(const Duration(seconds: 5));
      expect(c.read(currentAccountProvider)!.name, 'kids');
      (c.read(accountProvider.notifier) as _Account).use(_ann);
      t.elapse(const Duration(seconds: 5));
      expect([for (final e in c.read(accountsProvider).value!) e.name], ['Ann', 'kids']);
      c.dispose();
    });
  });
}
