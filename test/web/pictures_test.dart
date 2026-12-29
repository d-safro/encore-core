// What a browser does without files: a playlist's picture goes straight to the server; a picture to share and a
// concert for the calendar are downloaded by the browser. In a real browser:
//   CHROME_EXECUTABLE=<chrome> flutter test --platform chrome test/web/pictures_test.dart
@TestOn('browser')
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/concerts.dart';
import 'package:encore_core/data/playlist_covers.dart';
import 'package:encore_core/data/shows.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/ui/share_picture.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _creds = Credentials('https://music.example.test', 'demo', 'demo');

class _Account extends AccountNotifier {
  @override
  Future<Credentials?> build() async => _creds;
}

/// The files the page has had the browser download since [_watch]: name and address (nothing is really saved).
final _saved = <(String, String)>[];

void _watch() {
  _saved.clear();
  final anchor = (globalContext['HTMLAnchorElement'] as JSObject)['prototype'] as JSObject;
  anchor['click'] = ((JSObject self) {
    _saved.add(((self['download'] as JSString).toDart, (self['href'] as JSString).toDart));
  }).toJSCaptureThis;
}

Future<Uint8List> _content(String address) async {
  final r = await globalContext.callMethod<JSPromise<JSObject>>('fetch'.toJS, address.toJS).toDart;
  return (await r.callMethod<JSPromise<JSArrayBuffer>>('arrayBuffer'.toJS).toDart).toDart.asUint8List();
}

void main() {
  test("a playlist's picture is sent to the server; one the server won't keep is said", () async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    final sent = <http.Request>[];
    var answer = 200;
    final c = ProviderContainer(
      overrides: [
        accountProvider.overrideWith(_Account.new),
        clientProvider.overrideWithValue(
          SubsonicClient(
            _creds,
            httpClient: MockClient((r) async {
              if (r.url.path == '/auth/login') return http.Response('{"token":"x"}', 200);
              sent.add(r);
              return http.Response('', answer);
            }),
          ),
        ),
      ],
    );
    addTearDown(c.dispose);
    final covers = c.read(playlistCoversProvider.notifier);
    expect(await covers.set('pl1', 'pl-pl1_old', utf8.encode('picture')), CoverSaved.onServer);
    expect((sent.single.method, sent.single.url.path), ('POST', '/api/playlist/pl1/image'));
    expect(latin1.decode(sent.single.bodyBytes), contains('picture'));
    expect(c.read(playlistCoversProvider), isEmpty, reason: 'nothing is kept in the browser');
    answer = 404;
    await expectLater(covers.set('pl1', 'pl-pl1_old', utf8.encode('picture')), throwsA(isA<CoverRefused>()));
    expect(c.read(playlistCoversProvider), isEmpty);
  });

  testWidgets('a lyric card or the year in review is downloaded as a picture', (t) async {
    _watch();
    final key = GlobalKey();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(child: RepaintBoundary(key: key, child: const SizedBox.square(dimension: 90, child: ColoredBox(color: Colors.red)))),
        ),
      ),
    );
    await t.runAsync(() => sharePicture(t.element(find.byType(Scaffold)), key, 'Encore 2026 story'));
    await t.pump();
    expect(find.textContaining("Couldn't"), findsNothing);
    expect(_saved.single.$1, 'encore-2026-story.png');
    final png = await t.runAsync(() => _content(_saved.single.$2));
    expect(png!.sublist(1, 4), ascii.encode('PNG'));
    await t.pump(const Duration(seconds: 10));
  });

  test('a concert for the calendar is downloaded as an event', () async {
    _watch();
    await addShowToCalendar(const Show(artist: 'Band', date: '2026-12-05', venue: 'Hall'));
    expect(_saved.single.$1, endsWith('.ics'));
    expect(utf8.decode(await _content(_saved.single.$2)), contains('SUMMARY:Band'));
  });
}
