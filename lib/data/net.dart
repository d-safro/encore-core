import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../core/platform.dart';

/// The HTTP client requests to the server go through. On a phone or a computer it's the system's own, with
/// its time limits; a browser makes the requests itself (dart:io's client can't be made there at all), keeps
/// its own connections, and has no such limits to set.
http.Client newHttpClient({Duration? idleTimeout, Duration? connectionTimeout}) {
  if (isWeb) return http.Client();
  final c = HttpClient();
  if (idleTimeout != null) c.idleTimeout = idleTimeout;
  if (connectionTimeout != null) c.connectionTimeout = connectionTimeout;
  return IOClient(c);
}
