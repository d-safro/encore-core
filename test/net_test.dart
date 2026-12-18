import 'package:encore_core/core/platform.dart';
import 'package:encore_core/data/net.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';

void main() {
  test('the phone and the desktop get the system\'s own HTTP client', () {
    // (in a browser it's the browser's: dart:io's can't be made there. encore-web's browser test covers that.)
    expect(isWeb, isFalse);
    final c = newHttpClient(idleTimeout: const Duration(minutes: 2), connectionTimeout: const Duration(seconds: 10));
    expect(c, isA<IOClient>());
    c.close();
  });
}
