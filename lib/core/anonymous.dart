import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'settings.dart';

/// Anonymous mode, the part everything can ask: whether it's on, and where what's kept meanwhile goes. Turning it on
/// and off is data/anonymous_mode.dart.
///
/// While it's on, nothing that's saved reaches the disk: [prefs] is an [AnonymousPrefs], which holds every change in
/// memory and is thrown away at the end. So a new "remember this" somewhere in the app is forgotten by itself, and the
/// app being closed (or crashing) in the middle forgets it too.
bool get anonymous => _on.value;
final _on = ValueNotifier(false);

/// The same, told the moment it changes (what the system is shown goes by it: playback/quiet_handler.dart).
ValueListenable<bool> get anonymousNow => _on;

/// Where songs and books downloaded in anonymous mode go: a folder of its own, deleted whole when it ends. null until
/// it was on once in this run (a browser has none).
String? anonymousFolder;

/// Whether the file at [path] was downloaded in anonymous mode.
bool isAnonymousFile(String path) => anonymousFolder != null && p.isWithin(anonymousFolder!, path);

/// The settings on the disk, also while anonymous mode is on: for what has to last although it's on (taking a download
/// off the device, clearing the search history).
SharedPreferences get keptPrefs => switch (prefs) {
  final AnonymousPrefs a => a.kept,
  final own => own,
};

/// From now on nothing is saved.
void beginAnonymous() {
  if (anonymous) return;
  prefs = AnonymousPrefs(prefs);
  _on.value = true;
}

/// What was held in memory is gone; changes are saved again.
void endAnonymous() {
  if (!anonymous) return;
  prefs = keptPrefs;
  _on.value = false;
}

/// Said by what would save or share something while anonymous mode is on. Shown as it reads.
const anonymousRefusal = 'Anonymous mode is on: nothing is saved or shared. Turn it off first';

/// Anonymous mode doesn't allow it. Shown as it reads.
class AnonymousRefused implements Exception {
  const AnonymousRefused();
  @override
  String toString() => anonymousRefusal;
}

/// What the device itself needs and says nothing of what you do: saved as always.
const _deviceKeys = {
  'deviceId', 'localAddress', 'updateCheckedAt', 'updateSkipped', 'oldCoverCacheDropped', 'podcastSeen', //
  // the computer's window and sound
  'windowMaximized', 'windowBounds', 'windowPixels', 'sidebarWidth', 'sidebarCollapsed', 'panelWidth',
  'desktopVolume', 'desktopDevice', 'closeToTray', 'trayHintShown',
};

/// The saved settings with changes on top that are only in memory.
class AnonymousPrefs implements SharedPreferences {
  AnonymousPrefs(this.kept);

  /// What's on the disk: read, and left as it is.
  final SharedPreferences kept;
  final _now = <String, Object?>{}; // changed meanwhile (null: taken away)

  bool _device(String key) => _deviceKeys.contains(key);

  @override
  Object? get(String key) => _now.containsKey(key) ? _now[key] : kept.get(key);
  @override
  bool containsKey(String key) => _now.containsKey(key) ? _now[key] != null : kept.containsKey(key);
  @override
  Set<String> getKeys() => {...kept.getKeys(), ..._now.keys}.where(containsKey).toSet();
  @override
  bool? getBool(String key) => get(key) as bool?;
  @override
  int? getInt(String key) => get(key) as int?;
  @override
  double? getDouble(String key) => get(key) as double?;
  @override
  String? getString(String key) => get(key) as String?;
  @override
  List<String>? getStringList(String key) => (get(key) as List?)?.cast<String>().toList();

  Future<bool> _set(String key, Object value) async {
    _now[key] = value;
    return true;
  }

  @override
  Future<bool> setBool(String key, bool value) => _device(key) ? kept.setBool(key, value) : _set(key, value);
  @override
  Future<bool> setInt(String key, int value) => _device(key) ? kept.setInt(key, value) : _set(key, value);
  @override
  Future<bool> setDouble(String key, double value) => _device(key) ? kept.setDouble(key, value) : _set(key, value);
  @override
  Future<bool> setString(String key, String value) => _device(key) ? kept.setString(key, value) : _set(key, value);
  @override
  Future<bool> setStringList(String key, List<String> value) =>
      _device(key) ? kept.setStringList(key, value) : _set(key, [...value]);

  @override
  Future<bool> remove(String key) async {
    if (_device(key)) return kept.remove(key);
    _now[key] = null;
    return true;
  }

  @override
  Future<bool> clear() async {
    for (final k in getKeys()) {
      await remove(k);
    }
    return true;
  }

  @override
  Future<bool> commit() async => true;
  @override
  Future<void> reload() => kept.reload();
}
