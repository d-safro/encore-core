import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;

/// Running as the desktop app (Linux; the same code would serve Windows and macOS).
final bool isDesktop = !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS);

/// What this device is called in "Devices" and on the server ("Encore on" plus the computer's name).
String deviceKind() => isDesktop ? 'computer' : 'phone';

/// "phone" or "computer", for text about where things are kept ("Downloads stay on the phone").
final String deviceWord = isDesktop ? 'computer' : 'phone';

/// "Click" with a mouse, "Tap" on a touch screen, for hints about what to press ("Click Follow on an artist's
/// page"); [tapWordLower] inside a sentence ("click to switch").
final String tapWord = isDesktop ? 'Click' : 'Tap';
final String tapWordLower = tapWord.toLowerCase();
