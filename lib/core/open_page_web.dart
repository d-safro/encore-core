import 'dart:js_interop';

extension type _Window(JSObject _) implements JSObject {
  external set opener(JSAny? value);
}

@JS('open')
external _Window? _open(String url, String target);

/// Opens [url] in a new tab, which can't reach back into this one. False when the browser didn't let it.
bool openPage(String url) {
  final tab = _open(url, '_blank');
  if (tab == null) return false;
  tab.opener = null;
  return true;
}
