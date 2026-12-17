import 'dart:convert';

import 'package:encore_core/data/subsonic.dart';
import 'package:flutter_test/flutter_test.dart';

/// [jsonFromBytes] reads an answer in one pass. It must give what the two steps it replaced gave, and refuse what
/// they refused: the client tells a server's JSON from "something else answered" by the [FormatException].
void main() {
  Object? twoSteps(List<int> b) => jsonDecode(utf8.decode(b));

  test('the same values as decoding the text first', () {
    for (final text in [
      '{"subsonic-response":{"status":"ok","song":[{"title":"Für Elise","artist":"Бетховен","n":1.5,"x":null}]}}',
      '[]',
      '{"a":"日本語 \\u00e9 \\"quoted\\""}\n',
      '\uFEFF{"a":1}', // a byte order mark in front
    ]) {
      final bytes = utf8.encode(text);
      expect(jsonFromBytes(bytes), twoSteps(bytes), reason: text);
    }
  });

  test('what is not JSON, or not UTF-8, is a FormatException', () {
    for (final bytes in [
      <int>[],
      utf8.encode('<html>502 Bad Gateway</html>'),
      utf8.encode('{"a":[1,2'),
      [0x7b, 0x22, 0xff, 0x22, 0x3a, 0x31, 0x7d], // {"\xff":1}
    ]) {
      expect(() => twoSteps(bytes), throwsFormatException);
      expect(() => jsonFromBytes(bytes), throwsFormatException);
    }
  });
}
