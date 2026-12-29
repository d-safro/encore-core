// A tab's number (core/browser_tab.dart) in a real browser, with its own storage and events:
//   CHROME_EXECUTABLE=<chrome> flutter test --platform chrome test/web/browser_tab_test.dart
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:encore_core/core/browser_tab.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final kept = globalContext['localStorage'] as JSObject;
  String? note(int n) => kept.callMethod<JSString?>('getItem'.toJS, 'encore.tab.$n'.toJS)?.toDart;
  void event(String type) {
    final e = (globalContext['Event'] as JSFunction).callAsConstructor<JSObject>(type.toJS);
    globalContext.callMethod<JSAny?>('dispatchEvent'.toJS, e);
  }

  test('beside another tab this one is 2, and gives the number back when it closes', () {
    kept.callMethod<JSAny?>('setItem'.toJS, 'encore.tab.1'.toJS, 'other ${DateTime.now().millisecondsSinceEpoch}'.toJS);
    expect(browserTab(), 2);
    expect(note(2), isNotNull);
    event('pagehide');
    expect(note(2), isNull);
    event('pageshow'); // (back from the browser's page cache)
    expect((note(2) != null, browserTab()), (true, 2));
    expect(note(1), startsWith('other '));
  });
}
