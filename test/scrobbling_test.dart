import 'dart:async';
import 'dart:convert';
import 'dart:io';


import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/scrobbling.dart';
import 'package:encore_core/ui/screens/settings.dart' show ScrobblingSettings;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

http.Response _ok(Map<String, dynamic> body) =>
    http.Response(jsonEncode({'subsonic-response': {'status': 'ok', ...body}}), 200);

void main() {
  test('sign-in errors read plainly, without the system\'s text', () {
    expect(friendlyError(const SocketException('Connection refused')), startsWith('Can\'t reach the server'));
    expect(friendlyError(TimeoutException('slow')), startsWith('The server didn\'t answer in time'));
    expect(friendlyError(SubsonicException(40, 'Wrong username or password')), 'Wrong username or password');
    expect(friendlyError(Exception('Something odd')), 'Something odd');
    // as Dart words a self-signed certificate; any other failure is about http:// or https:// as before
    const refused = OSError('CERTIFICATE_VERIFY_FAILED: self signed certificate(handshake.cc:393)');
    expect(friendlyError(const HandshakeException('Handshake error in client', refused)), contains('doesn\'t trust the server\'s security certificate'));
    expect(friendlyError(const HandshakeException('Connection terminated')), contains('http:// or https://'));
  });
  test('reads what is linked', () {
    final s = Scrobbling.fromResponse({
      'scrobbling': {
        'listenbrainz': {'linked': true, 'name': 'me_lb', 'fromSettings': false, 'broken': false},
        'lastfm': {'available': false, 'linked': false, 'name': '', 'broken': false},
      },
    });
    expect((s.supported, s.listenBrainz.linked, s.listenBrainz.name), (true, true, 'me_lb'));
    expect((s.lastfm.available, s.lastfm.linked), (false, false));
  });

  test('the ListenBrainz token goes in the body, never in the address', () async {
    late http.Request seen;
    final c = SubsonicClient(const Credentials('http://server', 'me', 'pw'), httpClient: MockClient((req) async {
      seen = req;
      return _ok({
        'scrobbling': {
          'listenbrainz': {'linked': true, 'name': 'me_lb'},
          'lastfm': {'available': true},
        },
      });
    }));
    final s = await c.setListenBrainz('  secret-token ');
    expect(seen.method, 'POST');
    expect(seen.url.toString(), isNot(contains('secret-token')));
    expect(Uri.splitQueryString(seen.body)['token'], 'secret-token');
    expect(Uri.splitQueryString(seen.body)['f'], 'json');
    expect(s.listenBrainz.name, 'me_lb');
  });

  test('linking Last.fm: the approval page, then waiting until it is approved', () async {
    var approved = false;
    final c = SubsonicClient(const Credentials('http://server', 'me', 'pw'), httpClient: MockClient((req) async {
      final method = req.url.pathSegments.last.replaceAll('.view', '');
      return switch (method) {
        'lastfmLinkStart' => _ok({
          'lastfmLink': {'url': 'https://www.last.fm/api/auth/?api_key=k&token=t1', 'token': 't1'},
        }),
        'lastfmLinkFinish' => _ok({
          'lastfmLink': {'status': approved ? 'linked' : 'waiting', 'name': approved ? 'me_fm' : ''},
        }),
        _ => http.Response('', 404),
      };
    }));
    final link = await c.lastfmLinkStart();
    expect((link.url, link.token), ('https://www.last.fm/api/auth/?api_key=k&token=t1', 't1'));
    expect(await c.lastfmLinkFinish('t1'), 'waiting');
    approved = true;
    expect(await c.lastfmLinkFinish('t1'), 'linked');
  });

  test('a server without it (Navidrome, an older Conductor) says so: nothing is shown', () async {
    final c = SubsonicClient(const Credentials('http://server', 'me', 'pw'), httpClient: MockClient((req) async => http.Response('', 404)));
    expect(() => c.scrobbling(), throwsA(isA<SubsonicException>().having((e) => e.message, 'message', contains(' 404'))));
  });

  test("a server that can't be reached: the error shown and logged doesn't carry the login", () async {
    for (final fail in <Exception Function(Uri)>[
      (u) => http.ClientException('Connection refused', u),
      (u) => _Refused(u), // how http's IOClient reports it: a SocketException too
    ]) {
      final c = SubsonicClient(const Credentials('http://server', 'me', 'pw'), httpClient: MockClient((req) async => throw fail(req.url)));
      Object? got;
      try {
        await c.lastfmLinkStart();
      } catch (e) {
        got = e;
      }
      expect(got, isA<http.ClientException>());
      expect('$got', allOf(contains('http://server/rest/lastfmLinkStart'), isNot(contains('t=')), isNot(contains('s='))));
      if (fail(Uri()) is SocketException) expect(got, isA<SocketException>()); // still counts as no network
    }
  });

  testWidgets('Settings closed before ListenBrainz answers: no error, and what is linked is asked again', (tester) async {
    final answer = Completer<http.Response>();
    var asked = 0;
    final c = SubsonicClient(const Credentials('http://server', 'me', 'pw'), httpClient: MockClient((req) async {
      if (req.url.path.endsWith('setListenBrainz')) return answer.future;
      asked++;
      return _ok({
        'scrobbling': {
          'listenbrainz': {'linked': false},
          'lastfm': {'available': false},
        },
      });
    }));
    final container = ProviderContainer(overrides: [clientProvider.overrideWithValue(c)]);
    addTearDown(container.dispose);
    container.listen(scrobblingProvider, (_, _) {});
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: ScrobblingSettings())),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ListenBrainz'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'made-up-token');
    await tester.tap(find.text('Link'));
    await tester.pump();
    // Settings closes while the server is still checking the token
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const SizedBox()));
    answer.complete(_ok({
      'scrobbling': {
        'listenbrainz': {'linked': true, 'name': 'me_lb'},
        'lastfm': {'available': false},
      },
    }));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await container.read(scrobblingProvider.future);
    expect(asked, 2);
  });
}

class _Refused extends http.ClientException implements SocketException {
  _Refused(Uri u) : super('Connection refused', u);
  @override
  InternetAddress? get address => null;
  @override
  OSError? get osError => null;
  @override
  int? get port => null;

}
