import 'dart:js_interop';

extension type _State(JSObject _) implements JSObject {
  external JSNumber? get serialCount; // (Flutter numbers the entries it makes)
}

extension type _History(JSObject _) implements JSObject {
  external void back();
  external JSAny? get state;
}

@JS('history')
external _History get _history;

void goBack() => _history.back();

int? historyPlace() {
  final s = _history.state;
  return s.isA<JSObject>() ? (s as _State).serialCount?.toDartInt : null;
}
