// What the app sends in a request's body rather than its address (data/subsonic.dart): a password, which logs and
// proxies would keep.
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
}
