// What the app sends in a request's body rather than its address or headers (data/subsonic.dart): a password, which logs
// and proxies would keep, and the place to resume the live updates at, which a browser may not be let send as a header.
import 'dart:convert';

import 'package:encore_core/data/pairing.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  (SubsonicClient, List<http.Request>) server(http.Response answer) {
    final asked = <http.Request>[];
    final client = MockClient((r) async {
      asked.add(r);
      return answer;
    });
    return (SubsonicClient(const Credentials('https://music.test', 'ana', 'S3cret'), httpClient: client), asked);
  }

  test('signing in a computer with a code: your password', () async {
    final (c, asked) = server(http.Response(jsonEncode({'subsonic-response': {'status': 'ok', 'pair': {'name': 'Laptop'}}}), 200));
    expect(await approvePairing(c, '123 456'), 'Laptop');
    expect((asked.single.method, asked.single.url.query), ('POST', ''));
    expect((jsonDecode(asked.single.bodyFields['login']!) as Map)['pass'], 'S3cret');
    expect(asked.single.bodyFields['code'], '123456');
  });

  test('live updates that broke off: where to go on', () async {
    final (c, asked) = server(http.Response('retry: 5000\n\n', 200, headers: {'content-type': 'text/event-stream'}));
    await c.openEvents(device: 'phone-0000000001', lastEventId: 'abc-7');
    await c.openEvents(device: 'phone-0000000001');
    expect(asked.first.bodyFields['lastEventId'], 'abc-7');
    expect(asked.last.bodyFields.keys, isNot(contains('lastEventId')));
    // a page on another address may send only the headers the server names, and it named no Last-Event-ID
    expect(asked.expand((r) => r.headers.keys).map((h) => h.toLowerCase()).toSet(), {'content-type', 'accept'});
  });
}
