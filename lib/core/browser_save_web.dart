import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

@JS('Blob')
extension type _Blob._(JSObject _) implements JSObject {
  external _Blob(JSArray<JSAny> parts, _BlobType type);
}

extension type _BlobType._(JSObject _) implements JSObject {
  external factory _BlobType({String type});
}

extension type _Link(JSObject _) implements JSObject {
  external set href(String to);
  external set download(String name);
  external void click();
}

@JS('document.createElement')
external _Link _element(String kind);
@JS('URL.createObjectURL')
external String _addressOf(_Blob blob);
@JS('URL.revokeObjectURL')
external void _forget(String address);

void saveInBrowser(Uint8List bytes, String name, String type) {
  final address = _addressOf(_Blob([bytes.toJS].toJS, _BlobType(type: type)));
  _element('a')
    ..href = address
    ..download = name
    ..click();
  Timer(const Duration(minutes: 1), () => _forget(address)); // (some browsers read it only after a moment)
}
