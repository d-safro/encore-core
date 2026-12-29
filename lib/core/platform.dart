import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;

/// `--dart-define=ENCORE_FORM=phone` lays the app out as the phone's on a computer, so the phone's screens can be
/// run, tested and looked at without a phone (test/phone; `flutter test --dart-define=ENCORE_FORM=phone`).
const _form = String.fromEnvironment('ENCORE_FORM');

/// Running in a browser (d-safro/encore-web). There are no files, folders or sockets there, so what needs them
/// (downloads, music on this device, casting, the update installer) is left out, and the server is the only
/// place music comes from.
const bool isWeb = kIsWeb;

/// Running as the desktop app (Linux; the same code would serve Windows and macOS).
final bool isDesktop = _form != 'phone' && !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS);

/// What this device is called in "Devices" and on the server ("Encore on" plus the computer's name). A browser
/// counts as a computer: the server and the other apps know these two kinds.
String deviceKind() => isDesktop || isWeb ? 'computer' : 'phone';

/// "phone", "computer" or "browser", for text about where things are kept ("Downloads stay on the phone").
final String deviceWord = isWeb ? 'browser' : (isDesktop ? 'computer' : 'phone');

/// What this kind of device can do. Screens ask this, not which platform they're on, so a button for something
/// the device can't do isn't drawn at all. A browser has no files, folders or sockets: nothing is kept for
/// offline, nothing is cast, there's no cable and no installer.
class Capabilities {
  const Capabilities({
    this.downloads = true,
    this.casting = true,
    this.localFiles = true,
    this.homeAddress = true,
    this.updates = true,
    this.deviceSound = true,
    this.notifications = true,
    this.recording = true,
    this.homeWidget = true,
  });

  /// Keeping songs, episodes and books on the device, and so offline mode.
  final bool downloads;

  /// Sending the music to a speaker or TV on the network.
  final bool casting;

  /// Music files on the device that aren't on the server.
  final bool localFiles;

  /// A second address for the home network, and the USB cable.
  final bool homeAddress;

  /// Looking for a newer version and installing it. (A web page is whatever the server serves.)
  final bool updates;

  /// The device's own volume and where it plays, and what's done to the sound: equalizer, pitch, skipping silence.
  /// (A page only sets how fast and how loud its own songs play.)
  final bool deviceSound;

  /// Telling you about something while you're elsewhere.
  final bool notifications;

  /// Recording what's playing, to find out which song it is.
  final bool recording;

  /// A widget on the home screen.
  final bool homeWidget;

  static const everything = Capabilities();
  static const browser = Capabilities(
    downloads: false,
    casting: false,
    localFiles: false,
    homeAddress: false,
    updates: false,
    deviceSound: false,
    notifications: false,
    recording: false,
    homeWidget: false,
  );
}

/// Tests: what the device can do, whatever it is (null: what it really can).
Capabilities? debugCapabilities;

/// What this device can do.
Capabilities get can => debugCapabilities ?? (isWeb ? Capabilities.browser : Capabilities.everything);

/// "Click" with a mouse, "Tap" on a touch screen, for hints about what to press ("Click Follow on an artist's
/// page"); [tapWordLower] inside a sentence ("click to switch").
final String tapWord = isDesktop || isWeb ? 'Click' : 'Tap';
final String tapWordLower = tapWord.toLowerCase();
