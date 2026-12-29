import 'dart:async';
import 'dart:js_interop';
import 'dart:math';

import 'browser_tab.dart' show TabNumbers;

extension type _Storage(JSObject _) implements JSObject {
  external String? getItem(String key);
  external void setItem(String key, String value);
  external void removeItem(String key);
}

@JS('localStorage')
external _Storage get _everyTab;
@JS('sessionStorage')
external _Storage get _thisTab; // (kept when the tab is loaded again)
@JS('addEventListener')
external void _on(String event, JSFunction done);

int? _tab;

int browserTab() => _tab ??= _start();

int _start() {
  const key = 'encore.tab';
  try {
    final numbers = TabNumbers(
      read: (n) => _everyTab.getItem('$key.$n'),
      write: (n, note) => note == null ? _everyTab.removeItem('$key.$n') : _everyTab.setItem('$key.$n', note),
      me: Random().nextInt(0x7fffffff).toRadixString(36),
      now: () => DateTime.now().millisecondsSinceEpoch,
      wanted: max(1, int.tryParse(_thisTab.getItem(key) ?? '') ?? 1),
    );
    void renew() {
      try {
        _tab = numbers.take();
        _thisTab.setItem(key, '$_tab');
      } catch (_) {}
    }

    renew();
    Timer(const Duration(seconds: 2), renew); // (two tabs opened at the same moment may both have taken one)
    Timer.periodic(TabNumbers.renewEvery, (_) => renew());
    _on('pagehide', (JSAny? _) {
      try {
        numbers.leave();
      } catch (_) {}
    }.toJS);
    _on('pageshow', (JSAny? _) {
      renew();
    }.toJS);
    return _tab ?? 1;
  } catch (_) {
    return 1; // (a browser that keeps nothing for this page)
  }
}
