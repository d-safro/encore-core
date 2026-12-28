import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Where sign-ins are kept: the device's own password store, encrypted. A browser has one only on `https://` pages
/// and on this computer's own address. On any other `http://` page nothing is saved at all, rather than a password
/// anybody could read: a sign-in is known until the page is closed or loaded again ([keeps] is false then, and
/// [notKept] says so where you sign in).
class SafeStore {
  const SafeStore();
  static const _device = FlutterSecureStorage();

  /// A sign-in is still here the next time Encore opens.
  static bool get keeps => _page == null;
  static Map<String, String>? _page; // instead of the device's

  static const notKept = "This page isn't on https://, so your browser has no safe place for your password and Encore "
      "doesn't save it. You stay signed in until you close or reload the page.";

  /// Asks the browser, before anything is read (run.dart).
  static Future<void> check({FlutterSecureStorage device = _device}) async {
    _page = null;
    try {
      await device.write(key: 'check', value: '');
      await device.delete(key: 'check');
    } on UnsupportedError {
      _page = {};
    } catch (_) {} // (it's there, but it can't be used right now: said where that matters)
  }

  Future<String?> read({required String key}) async => _page != null ? _page![key] : await _device.read(key: key);

  Future<void> write({required String key, required String value}) async =>
      _page != null ? _page![key] = value : await _device.write(key: key, value: value);

  Future<void> delete({required String key}) async => _page != null ? _page!.remove(key) : await _device.delete(key: key);

  Future<void> deleteAll() async => _page != null ? _page!.clear() : await _device.deleteAll();
}
