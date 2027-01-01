import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../core/anonymous.dart';
import '../core/browser_tab.dart';
import '../core/platform.dart';
import '../core/settings.dart';
import '../playback/audio_device.dart';
import '../playback/handler.dart';
import 'account.dart';
import 'anonymous_mode.dart';
import 'events.dart';
import 'library.dart';
import 'local_files.dart' show isLocalFileId, serverQueueAround, shareableCover;
import 'subsonic.dart';

/// Your devices running Encore (the phone, the desktop app) see each other through the server (music-lookup's
/// devices.py): each says hello, tells the others what it's playing, and waits for commands. So one can pause,
/// skip or turn down the other, and playback can move from one to the other ("Play here" / "Play on …").
/// Servers without the extras don't have this; then the list just stays empty.
///
/// With Conductor's live updates (events.dart) the device doesn't long-poll: an event says when a command or
/// another device's news is waiting, and it asks then (and once a minute anyway). Without them, or while the
/// stream is down, it long-polls as before.

/// How long devicePoll waits on the server: not at all when an event said there's something (the stream is up),
/// else a long-poll.
int devicePollWait({required bool live}) => live ? 0 : 20;

/// With the stream up, devicePoll is asked at least this often anyway (also the device's sign of life).
const devicesSafetyNet = Duration(seconds: 60);

/// This install's own id (the same for every server) and name. In a browser each open tab has its own: the first has
/// the browser's, so "Play on Web browser" starts the music in one tab, not in all of them.
String deviceId() {
  var id = prefs.getString('deviceId');
  if (id == null) {
    id = const Uuid().v4().replaceAll('-', '');
    prefs.setString('deviceId', id);
  }
  final tab = browserTab();
  return tab > 1 ? '$id-$tab' : id;
}

String _model = '';

/// What this device is called on your other devices: your own name for it, else the phone's model or the
/// computer's name.
String deviceName() {
  final own = prefs.getString('deviceName')?.trim() ?? '';
  if (own.isNotEmpty) return own;
  if (isWeb) return 'Web browser'; // a page isn't told the computer's name
  if (isDesktop) {
    final host = Platform.localHostname.split('.').first;
    return host.isEmpty ? 'Computer' : '${host[0].toUpperCase()}${host.substring(1)}';
  }
  return _model.isEmpty ? 'Phone' : _model;
}

Future<void> loadDeviceModel() async {
  if (isDesktop || isWeb) return;
  try {
    _model = await const MethodChannel('encore/system').invokeMethod<String>('model') ?? '';
  } catch (_) {}
}

/// What a device is playing, as it last said.
class RemoteState {
  const RemoteState({
    this.songId = '',
    this.title = '',
    this.artist = '',
    this.album = '',
    this.coverArt = '',
    this.durationMs = 0,
    this.positionMs = 0,
    this.playing = false,
    this.volume = 1,
    this.queue = const [],
    this.index = 0,
    this.at = 0,
  });
  final String songId, title, artist, album, coverArt;
  final int durationMs, positionMs, index, at; // at: when it said this (server time, ms)
  final bool playing;
  final double volume; // 0..1
  final List<String> queue; // song ids

  bool get hasSong => songId.isNotEmpty;

  /// Where it is now: what it said, plus the time since while playing.
  int positionAt(int serverNow) {
    if (!playing || at == 0) return positionMs;
    final int p = positionMs + max(0, serverNow - at);
    return durationMs > 0 ? min(p, durationMs) : p;
  }

  Map<String, dynamic> toJson() => {
    'songId': songId,
    'title': title,
    'artist': artist,
    'album': album,
    'coverArt': coverArt,
    'duration': durationMs,
    'position': positionMs,
    'playing': playing,
    'volume': volume,
    'queue': queue,
    'index': index,
  };

  static RemoteState fromJson(Object? j) {
    if (j is! Map) return const RemoteState();
    int n(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
    return RemoteState(
      songId: '${j['songId'] ?? ''}',
      title: '${j['title'] ?? ''}',
      artist: '${j['artist'] ?? ''}',
      album: '${j['album'] ?? ''}',
      coverArt: '${j['coverArt'] ?? ''}',
      durationMs: n(j['duration']),
      positionMs: n(j['position']),
      playing: j['playing'] == true,
      volume: (j['volume'] is num ? (j['volume'] as num).toDouble() : 1.0).clamp(0.0, 1.0),
      queue: [for (final x in (j['queue'] is List ? j['queue'] as List : const [])) '$x'],
      index: n(j['index']),
      at: n(j['at']),
    );
  }
}

class RemoteDevice {
  const RemoteDevice(this.id, this.name, this.kind, this.online, this.state);
  final String id, name, kind; // kind: phone, computer, tablet
  final bool online;
  final RemoteState state;

  static RemoteDevice? fromJson(Object? j) {
    if (j is! Map || j['id'] == null) return null;
    return RemoteDevice('${j['id']}', '${j['name'] ?? 'Encore'}', '${j['kind'] ?? 'phone'}', j['online'] == true,
        RemoteState.fromJson(j['state']));
  }
}

class DevicesState {
  const DevicesState({this.supported, this.devices = const [], this.serverNow = 0, this.clockSkew = 0});

  /// null: not known yet; false: the server doesn't have the extras.
  final bool? supported;

  /// Your other devices (not this one), online first.
  final List<RemoteDevice> devices;
  final int serverNow; // the server's clock at the last answer (ms)
  final int clockSkew; // server clock minus this device's clock (ms)

  List<RemoteDevice> get online => devices.where((d) => d.online).toList();
  int get now => DateTime.now().millisecondsSinceEpoch + clockSkew;
  RemoteDevice? byId(String id) => devices.where((d) => d.id == id).firstOrNull;
}

/// The commands a device understands (the others send them with [DevicesNotifier.send]).
abstract final class DeviceCommand {
  static const play = 'play', pause = 'pause', toggle = 'toggle', next = 'next', previous = 'previous';
  static const seek = 'seek'; // {position: ms}
  static const volume = 'volume'; // {volume: 0..1}
  static const playQueue = 'playQueue'; // {ids, index, position, play}: play these (playback moves here)
  static const skipTo = 'skipTo'; // {index}
}

/// The last command done here: its number and its time (see [DevicesNotifier]). Kept per account (account.dart).
const _doneKey = 'remoteDone';

class DevicesNotifier extends Notifier<DevicesState> {
  SubsonicClient? _client;
  int _run = 0; // bumps when the server changes, so an old loop stops
  int _ack = 0, _since = 0;
  Timer? _publishSoon, _watch;
  final _subs = <StreamSubscription>[], _liveSubs = <StreamSubscription>[];
  String _lastPublished = '';
  int _expectPos = 0;
  DateTime _expectAt = DateTime.now();
  LiveEvents? _live;
  final _wake = LiveWake();

  @override
  DevicesState build() {
    final c = ref.watch(clientProvider);
    _live = ref.watch(liveEventsProvider);
    ref.onDispose(_stop);
    _client = c;
    final live = _live;
    if (live != null) {
      _liveSubs.add(live.events.listen((e) {
        final mine = e.data['device'] == deviceId();
        if ((e.type == 'command' && mine) || (e.type == 'devices' && !mine) || e.type == 'resync') _wake.wake();
      }));
      _liveSubs.add(live.healthChanges.listen((_) => _wake.wake()));
    }
    // (anonymous mode: the others don't see this device, and it doesn't ask about them)
    if (c != null && !ref.watch(anonymousProvider) && (prefs.getBool('connectDevices') ?? true)) {
      final run = ++_run;
      Future.microtask(() => _loop(run));
    }
    return const DevicesState();
  }

  void _stop() {
    _run++;
    _publishSoon?.cancel();
    _watch?.cancel();
    for (final s in [..._subs, ..._liveSubs]) {
      s.cancel();
    }
    _subs.clear();
    _liveSubs.clear();
  }

  Map<String, dynamic> _me() {
    final tab = browserTab();
    return {'id': deviceId(), 'name': '${deviceName()}${tab > 1 ? ' (tab $tab)' : ''}', 'kind': deviceKind()};
  }

  Future<void> _loop(int run) async {
    final c = _client;
    if (c == null) return;
    await loadDeviceModel();
    var wait = const Duration(seconds: 5);
    while (run == _run) {
      try {
        final r = await c.call('deviceHello', {..._me(), 'state': jsonEncode(await _myState())});
        _take(r['devices'], null);
        state = DevicesState(supported: true, devices: state.devices, serverNow: state.serverNow, clockSkew: state.clockSkew);
        _startPublishing();
        // said again also when nothing changed: an older server keeps the hello's place without its time
        _lastPublished = '';
        _soon();
        _ack = 0; // what waits there is asked for anew: a server that started again may number from 1 again
        wait = const Duration(seconds: 5);
        _wake.wake(); // the first look at once (commands sent while this device was away)
        while (run == _run) {
          if (_live?.healthy == true) {
            await _wake.wait(devicesSafetyNet); // an event: a command or another device's news
            if (run != _run) return;
          }
          final p = await c.call(
            'devicePoll',
            {'id': deviceId(), 'ack': _ack, 'since': _since, 'wait': devicePollWait(live: _live?.healthy == true)},
            null,
            const Duration(seconds: 35),
          );
          if (run != _run) return;
          final poll = (p['devicePoll'] as Map?)?.cast<String, dynamic>() ?? const {};
          final now = (poll['now'] as num?)?.toInt() ?? 0;
          _take(poll['devices'], now);
          for (final cmd in (poll['commands'] as List? ?? const [])) {
            if (cmd is! Map) continue;
            final seq = (cmd['seq'] as num?)?.toInt() ?? 0;
            _ack = max(_ack, seq);
            if (_doneBefore(seq, (cmd['at'] as num?)?.toInt() ?? 0)) continue;
            await _run1(cmd.cast<String, dynamic>());
          }
        }
      } on SubsonicException catch (e) {
        if (run != _run) return;
        // Navidrome alone: "unknown" call (or not found). Look again now and then (the extras may come later).
        final unknown = e is! ServerAway && (e.code == 0 || e.code == 70 || e.message.contains('404'));
        if (unknown && state.supported != true) {
          state = const DevicesState(supported: false);
          wait = const Duration(minutes: 10);
        }
      } catch (_) {
        // offline or the server restarting: try again soon
      }
      if (run != _run) return;
      await Future.delayed(wait);
      if (wait < const Duration(minutes: 1)) wait *= 2;
    }
  }

  /// Whether this command was done already, by the app before it was closed and opened again too: an older server
  /// gives out again what it was told is done. If not, it's noted as done now. Its number alone doesn't tell (a
  /// server that started again may count from 1 again), so the server's time it was sent at goes with it
  /// (0: it didn't say, so there's no telling, and it's done).
  bool _doneBefore(int seq, int at) {
    final last = [for (final x in prefs.getStringList(_doneKey) ?? const <String>[]) int.tryParse(x) ?? 0];
    if (at > 0 && last.length == 2 && seq <= last[0] && at <= last[1]) return true;
    prefs.setStringList(_doneKey, ['$seq', '$at']);
    return false;
  }

  void _take(Object? raw, int? serverNow) {
    final list = raw is Map ? raw['device'] : raw;
    final all = [for (final j in (list is List ? list : const [])) ?RemoteDevice.fromJson(j)];
    final others = all.where((d) => d.id != deviceId()).toList();
    for (final d in others) {
      _since = max(_since, d.state.at);
    }
    final skew = serverNow != null ? serverNow - DateTime.now().millisecondsSinceEpoch : state.clockSkew;
    state = DevicesState(supported: true, devices: others, serverNow: serverNow ?? state.serverNow, clockSkew: skew);
  }

  // ── Telling the others what's playing here ──
  Future<Map<String, dynamic>> _myState() async {
    final h = audioHandler;
    final s = h.currentSong;
    final st = h.playbackState.value;
    double volume = 1;
    try {
      final (v, m) = await AudioDevice.volume();
      volume = m > 0 ? v / m : 1;
    } catch (_) {}
    // the others can only play server songs (files on this device stay here)
    final (queue, index) = serverQueueAround(h.songs, st.queueIndex ?? 0);
    return RemoteState(
      songId: s?.id ?? '',
      title: s?.title ?? h.mediaItem.value?.title ?? '',
      artist: s?.artist ?? h.mediaItem.value?.artist ?? '',
      album: s?.album ?? '',
      coverArt: shareableCover(s?.coverArt ?? ''), // a file on this device: its picture is only here
      durationMs: (s?.duration ?? 0) * 1000,
      positionMs: h.player.position.inMilliseconds,
      playing: st.playing,
      volume: volume,
      queue: queue,
      index: index,
    ).toJson();
  }

  void _startPublishing() {
    if (_subs.isNotEmpty) return;
    final h = audioHandler;
    _subs.add(h.mediaItem.listen((_) => _soon()));
    _subs.add(h.playbackState.map((s) => (s.playing, s.queueIndex, s.processingState)).distinct().listen((_) => _soon()));
    _subs.add(h.queue.listen((_) => _soon()));
    // a seek: the position jumped from where it should be by now
    _watch = Timer.periodic(const Duration(seconds: 2), (_) {
      final p = h.player.position.inMilliseconds;
      final expected = _expectPos + (h.player.playing ? DateTime.now().difference(_expectAt).inMilliseconds : 0);
      if ((p - expected).abs() > 2500) _soon();
      _expectPos = p;
      _expectAt = DateTime.now();
    });
  }

  void _soon() {
    _publishSoon?.cancel();
    _publishSoon = Timer(const Duration(milliseconds: 600), publish);
  }

  /// Send what's playing here now (also after a volume change).
  Future<void> publish() async {
    final c = _client;
    if (c == null || state.supported != true || anonymous) return;
    final me = await _myState();
    final text = jsonEncode(me);
    final key = jsonEncode({...me, 'position': 0});
    // the position alone moving on (playing normally) isn't news; anything else is
    if (key == _lastPublished && !_positionJumped(me)) return;
    _lastPublished = key;
    try {
      await c.call('deviceState', {'id': deviceId(), 'state': text});
    } catch (_) {}
  }

  int _publishedPos = 0;
  DateTime _publishedAt = DateTime.now();
  bool _positionJumped(Map<String, dynamic> me) {
    final p = (me['position'] as num?)?.toInt() ?? 0;
    final expected = _publishedPos + DateTime.now().difference(_publishedAt).inMilliseconds;
    _publishedPos = p;
    _publishedAt = DateTime.now();
    return (p - expected).abs() > 2500;
  }

  // ── Commands from the other devices ──
  Future<void> _run1(Map<String, dynamic> cmd) async {
    final h = audioHandler;
    int n(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
    try {
      switch (cmd['type']) {
        case DeviceCommand.play:
          await h.startPlaying();
        case DeviceCommand.pause:
          await h.pause();
        case DeviceCommand.toggle:
          h.playbackState.value.playing ? await h.pause() : await h.startPlaying();
        case DeviceCommand.next:
          await h.skipToNext();
        case DeviceCommand.previous:
          await h.skipToPrevious();
        case DeviceCommand.seek:
          await h.seek(Duration(milliseconds: n(cmd['position'])));
        case DeviceCommand.skipTo:
          await h.skipToQueueItem(n(cmd['index']));
        case DeviceCommand.volume:
          final v = ((cmd['volume'] as num?)?.toDouble() ?? 1).clamp(0.0, 1.0);
          final (_, m) = await AudioDevice.volume();
          await AudioDevice.setVolume((v * m).round());
          _soon();
        case DeviceCommand.playQueue:
          final ids = [for (final x in (cmd['ids'] as List? ?? const [])) '$x'];
          await playIds(ids, n(cmd['index']), n(cmd['position']), play: cmd['play'] != false);
      }
    } catch (_) {}
  }

  /// Play these songs here, from [index] at [positionMs].
  Future<bool> playIds(List<String> ids, int index, int positionMs, {bool play = true}) async {
    if (ids.isEmpty) return false;
    final songs = await ref.read(repoProvider).resolveSongs(ids);
    if (songs.isEmpty) return false;
    final want = index >= 0 && index < ids.length ? ids[index] : null;
    final at = max(0, songs.indexWhere((s) => s.id == want));
    await audioHandler.playSongs(
      songs,
      index: at,
      keepQueued: false, // the other device's queue as it is
      position: positionMs > 1000 && songs[at].id == want ? Duration(milliseconds: positionMs) : null,
    );
    if (!play) await audioHandler.pause();
    return true;
  }

  // ── What you do from here ──

  /// Send a command to another device. False when the server didn't take it.
  Future<bool> send(String target, String type, [Map<String, dynamic> args = const {}]) async {
    final c = _client;
    if (c == null) return false;
    try {
      await c.call('deviceCommand', {'id': deviceId(), 'target': target, 'command': jsonEncode({'type': type, ...args})});
      return true;
    } catch (_) {
      return false;
    }
  }

  /// "Play here": take over what [d] is playing, where it is, and pause it there.
  Future<bool> playHere(RemoteDevice d) async {
    final s = d.state;
    if (s.queue.isEmpty && s.songId.isEmpty) return false;
    final ids = s.queue.isNotEmpty ? s.queue : [s.songId];
    final index = s.queue.isNotEmpty ? s.index : 0;
    final ok = await playIds(ids, index, s.positionAt(state.now));
    if (ok) await send(d.id, DeviceCommand.pause);
    return ok;
  }

  /// "Play on …": hand what's playing here to [d] (it starts where this is) and pause here.
  Future<bool> playThere(RemoteDevice d) async {
    final h = audioHandler;
    final songs = h.songs;
    if (songs.isEmpty) return false;
    // files on this device can't play there: the server songs go, from the one playing (or the next)
    final (ids, index) = serverQueueAround(songs, h.playbackState.value.queueIndex ?? 0);
    if (ids.isEmpty) return false;
    final current = h.currentSong;
    final ok = await send(d.id, DeviceCommand.playQueue, {
      'ids': ids,
      'index': index,
      'position': current != null && isLocalFileId(current.id) ? 0 : h.player.position.inMilliseconds,
      'play': true,
    });
    if (ok) await h.pause();
    return ok;
  }

  /// Say goodbye (quitting), so the others drop this device at once.
  Future<void> bye() async {
    try {
      await _client?.call('deviceBye', {'id': deviceId()}, null, const Duration(seconds: 3));
    } catch (_) {}
  }
}

final devicesProvider = NotifierProvider<DevicesNotifier, DevicesState>(DevicesNotifier.new);
