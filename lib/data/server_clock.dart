import 'dart:math';

/// The server's clock, as this device can tell it. An Ensemble's friends hear the music on their own devices in
/// time with the host because everyone tells positions by one clock, the server's: nobody's own has to be right.
///
/// The server is asked a few times. Each answer is right to within half the time it took to come back, so the one
/// that came back fastest is kept. A kept answer counts for a little less as it ages (5 ms a minute), so a newer
/// one of about the same speed replaces it and the clock follows this device's drift.
class ServerClock {
  /// [local], [wall]: this device's counter and its wall clock (tests); a [local] alone never sleeps.
  ServerClock({int Function()? local, int Function()? wall})
    : _counter = local ?? _monotonic,
      _wall = wall ?? (local == null ? _wallClock : null);

  final int Function() _counter;
  final int Function()? _wall;
  static final _watch = Stopwatch()..start();
  static final _origin = DateTime.now().millisecondsSinceEpoch;

  /// This device's time (ms) on a clock that only goes forward: its wall clock when the app started, plus the
  /// time since (a wall clock set back or forward in the middle of a song would move every position).
  static int _monotonic() => _origin + _watch.elapsedMilliseconds;

  static int _wallClock() => DateTime.now().millisecondsSinceEpoch;

  int? _ahead; // the wall clock before the counter, at the last look
  int _slept = 0, _woke = 0;
  bool _unsure = false; // it slept since the kept answer

  /// The counter, with the time the device slept: on Linux and Android it stands still meanwhile. The wall clock tells:
  /// it's suddenly further ahead. (It may have been set forward by hand too. So the next answer is taken as it comes.)
  int _local() {
    final t = _counter(), wall = _wall?.call();
    if (wall != null) {
      final ahead = wall - t, more = ahead - (_ahead ?? ahead);
      _ahead = ahead;
      if (more > 2000) {
        _slept += more;
        _woke = t + _slept;
        _unsure = true;
      }
    }
    return t + _slept;
  }

  int? _offset;
  int _rtt = 0, _when = 0;

  /// Whether the server has answered yet.
  bool get known => _offset != null;

  /// This device's own time (ms), for [add].
  int get localNow => _local();

  /// The server's time now (ms). Before any answer: this device's own.
  int now() => _local() + (_offset ?? 0);

  /// How long the kept answer took to come back (ms): twice the most the clock can be wrong by.
  int get roundTrip => _rtt;

  /// An answer: asked at [sent] and heard at [heard] (both [localNow]), saying the server's time was [server].
  void add(int sent, int heard, int server) {
    final rtt = heard - sent;
    if (rtt < 0 || _unsure && sent < _woke) return; // (it slept while the answer was on its way)
    if (_offset == null || _unsure || rtt <= _rtt + (heard - _when) * 5 ~/ 60000) {
      _offset = server - (sent + heard) ~/ 2;
      _rtt = rtt;
      _when = heard;
      _unsure = false;
    }
  }
}

/// Where a song is: a position, and the server's time ([ServerClock.now]) at which it was that. From it anyone
/// who knows the server's clock works out where the song is now, however long the word took to reach them.
class Playhead {
  const Playhead({
    required this.id,
    required this.positionMs,
    required this.at,
    required this.playing,
    this.durationMs,
    this.speed = 1,
  });
  final String id;
  final int positionMs, at;
  final int? durationMs;
  final bool playing;
  final double speed;

  /// Where that puts the song at [serverNow].
  int positionAt(int serverNow) => playing ? positionMs + ((serverNow - at) * speed).round() : positionMs;

  /// Whether the player is somewhere else than this says ([slackMs] apart or more: a seek, a stall, a pause),
  /// so that it's worth saying again.
  bool movedFrom({required String id, required int positionMs, required bool playing, required int serverNow, int slackMs = 150}) =>
      id != this.id || playing != this.playing || (positionMs - positionAt(serverNow)).abs() >= slackMs;

  Map<String, dynamic> toJson(int n) => {
    'id': id,
    'positionMs': positionMs,
    'at': at,
    'playing': playing,
    'durationMs': ?durationMs,
    'speed': speed,
    'n': n,
  };
}

/// Someone in your Ensemble through its link: whether they listen on their own device, and where they are.
class JamPerson {
  const JamPerson({required this.name, this.state = 'here', this.songId = '', this.positionMs = 0, this.at = 0, this.diffMs = 0});
  final String name;

  /// here (on the page, not listening), playing, buffering or paused.
  final String state;
  final String songId;
  final int positionMs, at;

  /// How far from your position they measured themselves (ms; + is ahead).
  final int diffMs;

  bool get listening => state != 'here';

  /// Close enough to call it together (the guest page's own measure).
  bool get inSync => state == 'playing' && diffMs.abs() < 150;

  /// Where they are at [serverNow]: what they said, plus the time since while playing.
  int positionAt(int serverNow) => state == 'playing' ? positionMs + max(0, serverNow - at) : positionMs;

  static int _n(Object? v) => v is num ? v.toInt() : 0;

  factory JamPerson.fromJson(Map<String, dynamic> j) {
    final state = '${j['state'] ?? 'here'}';
    return JamPerson(
      name: '${j['name'] ?? ''}'.trim().isEmpty ? 'A guest' : '${j['name']}'.trim(),
      state: const {'playing', 'buffering', 'paused'}.contains(state) ? state : 'here',
      songId: '${j['id'] ?? ''}',
      positionMs: _n(j['positionMs']),
      at: _n(j['at']),
      diffMs: _n(j['diffMs']),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is JamPerson &&
      other.name == name &&
      other.state == state &&
      other.songId == songId &&
      other.positionMs == positionMs &&
      other.at == at &&
      other.diffMs == diffMs;

  @override
  int get hashCode => Object.hash(name, state, songId, positionMs, at, diffMs);
}
