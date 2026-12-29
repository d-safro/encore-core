import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;

import '../core/settings.dart';
import '../playback/handler.dart';
import 'account.dart';
import 'devices.dart' show deviceId;
import 'events.dart';
import 'library.dart';
import 'local_files.dart' show shareableCover;
import 'models.dart';
import 'server_clock.dart';
import 'subsonic.dart';

export 'server_clock.dart' show JamPerson;

/// Jam (like Spotify Jam): friends open a link, search your library and change what's playing.
/// Your server (music-lookup) hosts the guest page; this keeps it up to date with the queue and applies what
/// guests do: add (after earlier guest adds, in order), reorder, remove, skip.
///
/// With Conductor's live updates (events.dart) it doesn't long-poll for guests: an event says when one did
/// something, and the queue is sent less often while nothing changes (the guest page moves the position on
/// itself). Without them it long-polls and sends every 15 s, as before.
///
/// Listening along (Conductor 1.14, `encore.jam` 2): with "Friends can listen on their own devices" on, the guest
/// page plays the music itself, in time with this device. For that the queue goes with a playhead: where the
/// song is, and the server's time at which it was there (server_clock.dart). It's said again at once when you
/// pause, seek or change song, and when the player isn't where the last one says (it stalled). Each friend says
/// where they are, which comes back with jamPoll ([JamState.people]). While friends can listen, songs change
/// without a blend (no crossfade, Automix or hand-picked transition): one playhead has to be true for everyone.

/// With the stream up: jamPoll at least this often anyway (it also keeps the Jam "online", 60 s on the server),
/// and the queue sent again after this long with no change.
const jamSafetyNet = Duration(seconds: 45);
const jamHeartbeatLive = Duration(seconds: 40);

/// How far the player may be from what the last playhead says before it's said again.
const jamPlayheadSlack = 150;

class JamState {
  const JamState({
    this.active = false,
    this.busy = false,
    this.url,
    this.guests = 0,
    this.error,
    this.listen = true,
    this.canListen = false,
    this.people = const [],
  });
  final bool active, busy;
  final String? url, error;
  final int guests;

  /// Friends can hear the music on their own devices (your choice, kept for the next Ensemble too).
  final bool listen;

  /// The server can do that (Conductor 1.14 or newer). Known once an Ensemble has started.
  final bool canListen;

  /// Who is here, and where each one who listens is.
  final List<JamPerson> people;

  /// Friends are listening along right now, or may be at any moment.
  bool get shared => active && listen && canListen;

  JamState copyWith({int? guests, bool? listen, bool? canListen, List<JamPerson>? people}) => JamState(
    active: active,
    busy: busy,
    url: url,
    error: error,
    guests: guests ?? this.guests,
    listen: listen ?? this.listen,
    canListen: canListen ?? this.canListen,
    people: people ?? this.people,
  );
}

class JamNotifier extends Notifier<JamState> {
  String? _token;
  int _ack = 0;
  int _run = 0; // bumps when a Jam starts or ends, so old loops stop
  Timer? _pushTimer, _heartbeat, _watch;
  DateTime _pushDue = DateTime(2000);

  /// The server's clock, for the playhead and for where friends are.
  final clock = ServerClock();
  Playhead? _said; // the playhead as last sent
  int _playN = 0, _peopleRev = 0;
  DateTime _clockAsked = DateTime(2000);
  final _subs = <StreamSubscription>[];
  final _wake = LiveWake();
  final _liveSubs = <StreamSubscription>[];
  DateTime _pushedAt = DateTime(2000);

  /// Hear the live updates of the server as it is now (a new one when the way there changes: home, USB).
  void _bindLive(LiveEvents? live) {
    for (final s in _liveSubs) {
      s.cancel();
    }
    _liveSubs.clear();
    if (live == null) return;
    _liveSubs
      ..add(live.events.where((e) => e.type == 'jam' || e.type == 'resync').listen((e) {
        _wake.wake();
        if (e.type == 'resync' && _token != null) _pushSoon(); // (as after a failed poll)
      }))
      ..add(live.healthChanges.listen((_) => _wake.wake()));
    _wake.wake();
  }

  bool get _live => ref.read(liveEventsProvider)?.healthy == true;
  final addedBy = <String, String>{}; // song id -> guest name

  @override
  JamState build() {
    // another server now (or signed out): this Jam's loops stop and its token isn't used with that server
    // (its token stays saved with the server it belongs to)
    ref.listen(liveEventsProvider, (_, live) => _bindLive(live), fireImmediately: true);
    ref.onDispose(() {
      _run++;
      _bindLive(null);
      _stopLoops();
      _token = null;
      _ack = 0;
      addedBy.clear();
      friendsListening = false;
    });
    final listen = prefs.getBool('jamListen') ?? true;
    final token = prefs.getString('jamToken'), url = prefs.getString('jamUrl');
    // (in a browser the tabs share what's saved: an Ensemble another tab started is that tab's)
    if (token != null && url != null && (prefs.getString('jamDevice') ?? deviceId()) == deviceId()) {
      // the app was closed during a Jam: pick it up again (and ask the server whether friends may listen: it
      // may have restarted too)
      Future.microtask(() {
        _begin(token, url, listen: listen, canListen: false);
        _tellListen();
      });
      return JamState(active: true, url: url, listen: listen);
    }
    return JamState(listen: listen);
  }

  SubsonicClient? get _client => ref.read(clientProvider);

  Future<void> start() async {
    final c = _client;
    if (c == null || state.active) return;
    final listen = state.listen;
    state = JamState(busy: true, listen: listen);
    try {
      final r = await c.call('jamStart', {'name': _hostName(), 'listen': '$listen', 'id': deviceId()});
      final j = (r['jam'] as Map).cast<String, dynamic>();
      // (a server from before listening along doesn't say `listen`)
      _begin('${j['token']}', '${j['url']}', listen: listen, canListen: j['listen'] is bool);
    } on SubsonicException catch (e) {
      state = JamState(error: e.message, listen: listen);
    } catch (e) {
      state = JamState(error: "Couldn't start the Ensemble: $e", listen: listen);
    }
  }

  /// Friends can hear the music on their own devices, or only add to the queue. Kept for the next Ensemble.
  Future<void> setListen(bool on) async {
    prefs.setBool('jamListen', on);
    state = state.copyWith(listen: on);
    if (state.active) await _tellListen();
  }

  /// Tell the server whether friends may listen (asking for the Jam again is how: it's the same one), and learn
  /// whether it can do that at all.
  Future<void> _tellListen() async {
    final c = _client, token = _token;
    if (c == null || token == null) return;
    try {
      // ([token]: it's about this Ensemble, not a start that would take one back from the device it went on on)
      final r = await c.call('jamStart', {'name': _hostName(), 'listen': '${state.listen}', 'id': deviceId(), 'token': token});
      final j = (r['jam'] as Map).cast<String, dynamic>();
      if (token != _token || '${j['token']}' != token) return;
      final can = j['listen'] is bool;
      if (can != state.canListen) state = state.copyWith(canListen: can);
    } on SubsonicException catch (e) {
      if (e.code == 70 && token == _token) _finish(); // over, or it went on on another of your devices
    } catch (_) {}
    if (token != _token) return;
    _shareChanged();
  }

  /// Whether friends listen along changed: the player holds back its blends for them, and the playhead goes out.
  void _shareChanged() {
    friendsListening = state.shared;
    if (state.shared && !clock.known) _askClock(_run, times: 5);
    if (!state.shared && state.people.any((p) => p.listening)) {
      state = state.copyWith(people: [for (final p in state.people) JamPerson(name: p.name)]);
    }
    _pushNow();
  }

  /// Ask the server for its clock (server_clock.dart): [times] answers to choose from.
  Future<void> _askClock(int run, {int times = 1}) async {
    _clockAsked = DateTime.now();
    for (var i = 0; i < times; i++) {
      final c = _client;
      if (c == null || run != _run || ref.read(offlineProvider)) return;
      try {
        final sent = clock.localNow;
        final r = await c.call('jamTime', const {}, null, const Duration(seconds: 6));
        final heard = clock.localNow;
        final now = (r['jam'] as Map?)?['now'];
        if (now is num) clock.add(sent, heard, now.toInt());
      } catch (_) {
        return; // (a server without it, or no connection: the next state's answer is tried instead)
      }
      if (i + 1 < times) await Future.delayed(const Duration(milliseconds: 250));
    }
    if (run == _run && state.shared) _pushNow(); // the playhead in the server's time, now that it's known
  }

  Future<void> end() async {
    final c = _client, token = _token;
    _finish();
    if (c != null && token != null) {
      try {
        await c.call('jamEnd', {'token': token, 'id': deviceId()});
      } catch (_) {}
    }
  }

  String _hostName() {
    final u = ref.read(accountProvider).value?.username ?? '';
    return u.isEmpty ? 'Encore' : '${u[0].toUpperCase()}${u.substring(1)}';
  }

  void _begin(String token, String url, {required bool listen, required bool canListen}) {
    _token = token;
    _ack = 0;
    _peopleRev = 0;
    _said = null;
    prefs.setString('jamToken', token);
    prefs.setString('jamUrl', url);
    prefs.setString('jamDevice', deviceId());
    state = JamState(active: true, url: url, listen: listen, canListen: canListen);
    final run = ++_run;
    _stopLoops();
    friendsListening = state.shared;
    // a pause, a seek, another song or a stall is heard by friends who listen at once; the queue can wait a moment
    void changed() => state.shared ? _pushNow() : _pushSoon();
    _subs
      ..add(audioHandler.queue.listen((_) => _pushSoon()))
      ..add(audioHandler.mediaItem.listen((_) => changed()))
      ..add(audioHandler.playbackState.map((s) => (s.playing, s.processingState)).distinct().listen((_) => changed()));
    _heartbeat = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!_live || DateTime.now().difference(_pushedAt) >= jamHeartbeatLive) _pushSoon();
      if (state.shared && DateTime.now().difference(_clockAsked) >= const Duration(seconds: 60)) _askClock(run);
    });
    // the player somewhere else than the last playhead says (a seek, a stall): said again
    _watch = Timer.periodic(const Duration(seconds: 1), (_) {
      final said = _said;
      if (said == null || !state.shared || state.guests == 0) return;
      final (id, pos, moving) = _where();
      if (said.movedFrom(id: id, positionMs: pos, playing: moving, serverNow: clock.now(), slackMs: jamPlayheadSlack)) _pushNow();
    });
    if (state.shared) _askClock(run, times: 5);
    _pushSoon();
    _wake.wake(); // the first look at once
    _poll(run);
  }

  void _finish() {
    _run++;
    _stopLoops();
    _token = null;
    addedBy.clear();
    prefs.remove('jamToken');
    prefs.remove('jamUrl');
    prefs.remove('jamDevice');
    friendsListening = false;
    _said = null;
    state = JamState(listen: state.listen);
  }

  void _stopLoops() {
    _pushTimer?.cancel();
    _heartbeat?.cancel();
    _watch?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
  }

  // ── Sending the queue to the guest page ──
  void _pushSoon() => _pushIn(const Duration(milliseconds: 400));

  /// At once (a moment later, so what changes together goes as one: a new song is a new queue place too).
  void _pushNow() => _pushIn(const Duration(milliseconds: 30));

  void _pushIn(Duration d) {
    final due = DateTime.now().add(d);
    if (_pushTimer?.isActive == true && !due.isBefore(_pushDue)) return; // one is on its way sooner
    _pushTimer?.cancel();
    _pushDue = due;
    _pushTimer = Timer(d, _push);
  }

  /// The song playing here, for telling which friends are on it ("" when none is).
  String get playingId => _where().$1;

  /// The playing song, where the player is in it, and whether it's moving (playing, and not waiting for data).
  (String, int, bool) _where() {
    final p = audioHandler.player;
    final song = audioHandler.radioStation == null ? audioHandler.currentSong : null;
    return (song?.id ?? '', p.position.inMilliseconds, p.playing && p.processingState == ProcessingState.ready);
  }

  Map<String, dynamic> _item(Song s, [int? i]) => {
    'i': ?i,
    'id': s.id,
    'title': s.title,
    'artist': s.artist,
    'album': s.album,
    'cover': shareableCover(s.coverArt), // not a path on this device (guests are on the internet)
    'duration': s.duration ?? 0,
    'by': addedBy[s.id] ?? '',
  };

  Future<void> _push() async {
    final c = _client, token = _token;
    if (c == null || token == null || ref.read(offlineProvider)) return;
    final songs = audioHandler.songs;
    final st = audioHandler.playbackState.value;
    final cur = audioHandler.player.currentIndex ?? 0;
    final now = audioHandler.radioStation == null ? audioHandler.currentSong : null;
    // the playhead, for friends who listen along: the position and the server's time, read together
    Playhead? head;
    if (state.shared && clock.known && now != null) {
      final (id, pos, moving) = _where();
      head = Playhead(
        id: id,
        positionMs: pos,
        at: clock.now(),
        playing: moving,
        durationMs: audioHandler.player.duration?.inMilliseconds,
        speed: audioHandler.player.speed,
      );
    }
    final state_ = {
      'sentAt': DateTime.now().millisecondsSinceEpoch,
      if (state.canListen) 'listen': state.listen,
      'play': ?head?.toJson(++_playN),
      'now': now == null ? null : _item(now),
      'radio': audioHandler.radioStation?.name,
      'positionMs': audioHandler.player.position.inMilliseconds,
      'playing': st.playing,
      'index': cur,
      'total': songs.length,
      'queue': [for (var i = cur + 1; i < songs.length && i <= cur + 60; i++) _item(songs[i], i)],
    };
    _pushedAt = DateTime.now();
    _said = head;
    try {
      final sent = clock.localNow;
      final r = await c.call('jamState', {'token': token, 'id': deviceId(), 'state': jsonEncode(state_)});
      // (its answer says the server's time: one more answer for the clock to choose from)
      final at = (r['jam'] as Map?)?['now'];
      if (at is num) clock.add(sent, clock.localNow, at.toInt());
    } on SubsonicException catch (e) {
      if (e.code == 70 && token == _token) _finish(); // ended (or the server forgot it)
    } catch (_) {}
  }

  // ── Guest actions ──
  Future<void> _poll(int run) async {
    var failures = 0;
    while (run == _run && _token != null) {
      final c = _client;
      if (c == null || ref.read(offlineProvider)) {
        await Future.delayed(const Duration(seconds: 5));
        continue;
      }
      if (_live) {
        await _wake.wait(jamSafetyNet); // an event: a guest did something
        if (run != _run) return;
      }
      try {
        final r = await c.call(
          'jamPoll',
          {
            'token': _token,
            'id': deviceId(),
            'ack': '$_ack',
            'wait': _live ? '0' : '20',
            // (the wait also ends when the people change: who came, who listens, who fell behind)
            if (state.canListen) 'people': '$_peopleRev',
          },
          null,
          const Duration(seconds: 35),
        );
        if (run != _run) return;
        final j = (r['jam'] as Map).cast<String, dynamic>();
        final guests = (j['guests'] as num?)?.toInt() ?? 0;
        _peopleRev = (j['peopleRev'] as num?)?.toInt() ?? _peopleRev;
        final people = [
          for (final p in (j['people'] as List? ?? const []))
            if (p is Map) JamPerson.fromJson(p.cast<String, dynamic>()),
        ];
        if (guests != state.guests || !const ListEquality<JamPerson>().equals(people, state.people)) {
          state = state.copyWith(guests: guests, people: people);
        }
        for (final cmd in (j['commands'] as List? ?? const [])) {
          if (run != _run) return;
          if (cmd is! Map) continue;
          _ack = max(_ack, (cmd['seq'] as num?)?.toInt() ?? _ack);
          try {
            await _apply(cmd.cast<String, dynamic>());
          } catch (_) {}
        }
        failures = 0;
      } on SubsonicException catch (e) {
        if (run != _run) return;
        if (e.code == 70) return _finish();
        failures++;
      } catch (_) {
        failures++;
      }
      if (failures > 0) {
        await Future.delayed(Duration(seconds: min(30, 2 * failures)));
        // a server that restarted knows of the Ensemble but not what's playing: it's told as soon as it answers
        if (run == _run) _pushSoon();
      }
    }
  }

  int _find(String id, int hint) {
    final songs = audioHandler.songs;
    if (hint >= 0 && hint < songs.length && songs[hint].id == id) return hint;
    // the queue moved since the guest looked: the nearest copy of that song after the playing one
    final cur = audioHandler.player.currentIndex ?? 0;
    for (var i = cur; i < songs.length; i++) {
      if (songs[i].id == id) return i;
    }
    return songs.indexWhere((s) => s.id == id);
  }

  Future<void> _apply(Map<String, dynamic> cmd) async {
    final id = '${cmd['id'] ?? ''}';
    final by = '${cmd['by'] ?? ''}';
    final cur = audioHandler.player.currentIndex ?? 0;
    switch (cmd['type']) {
      case 'add':
        final songs = await ref.read(repoProvider).resolveSongs([id]);
        if (songs.isEmpty) return;
        if (by.isNotEmpty) addedBy[id] = by;
        // into Next in queue, after the songs added before (by guests or by you) still to come, like Spotify Jam
        await audioHandler.addLast(songs);
        if (!audioHandler.player.playing && audioHandler.songs.length == 1) await audioHandler.startPlaying();
      case 'move':
        final from = _find(id, (cmd['from'] as num?)?.toInt() ?? -1);
        final to = ((cmd['to'] as num?)?.toInt() ?? from)
            .clamp(cur + 1, max(cur + 1, audioHandler.songs.length - 1))
            .toInt();
        if (from > cur && from != to) await audioHandler.moveQueueItem(from, to);
      case 'remove':
        final i = _find(id, (cmd['from'] as num?)?.toInt() ?? (cmd['index'] as num?)?.toInt() ?? -1);
        if (i < 0) return;
        if (i == cur) {
          if (audioHandler.player.hasNext) await audioHandler.skipToNext();
          await audioHandler.removeQueueItemAt(i);
        } else {
          await audioHandler.removeQueueItemAt(i);
        }
      case 'skip':
        if (id.isEmpty || audioHandler.currentSong?.id == id) await audioHandler.skipToNext();
    }
    _pushSoon();
  }
}

final jamProvider = NotifierProvider<JamNotifier, JamState>(JamNotifier.new);
