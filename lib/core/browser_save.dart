import 'dart:typed_data';

import 'browser_save_none.dart' if (dart.library.js_interop) 'browser_save_web.dart' as impl;

/// Has the browser download [bytes] as a file called [name]: how a web page saves a picture or a calendar event, as it
/// has no files of its own to write. (Nothing in the apps.)
void saveInBrowser(Uint8List bytes, String name, String type) => impl.saveInBrowser(bytes, name, type);
