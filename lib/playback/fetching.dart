import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart' show ValueNotifier;

import '../data/models.dart';
import '../data/subsonic.dart';

/// Songs you don't have, being got "on trial" by your server (music-lookup) because you played or queued them,
/// or autoplay / a radio picked them. Each one is asked for once; then how they're going is checked every few
/// seconds until each is there, can't be had, or has taken too long to keep checking (the server carries on,
/// and it turns up in the "On trial" playlist if it comes).
///
/// A server that plays such a song at once while it downloads it (Conductor's instant play) says so in the same
/// answer: then the song isn't waited for at all ([playsAtOnce]), unless the server couldn't find it to play.
class SongFetcher {
  SongFetcher({
    required this.ask,
    this.getReady,
    this.fast = const Duration(seconds: 4),
    this.slow = const Duration(seconds: 15),
    this.fastFor = const Duration(minutes: 1),
    this.giveUpAfter = const Duration(minutes: 10),
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now;

  /// Asks the server about these songs (and to get the ones it hasn't got yet).
  final Future<LookupReport> Function(List<String> ids) ask;

  /// Asks the server to get this song ready to play at once before its turn (the next one in the queue), so it
  /// starts with no wait. None: nothing is got ready.
  final Future<void> Function(String id)? getReady;
  final Duration fast, slow, fastFor, giveUpAfter;
  final DateTime Function() _now;

  /// A song's status changed.
  void Function(FetchInfo f)? onChange;

  /// The server's song finder can't be reached (said once until it answers again).
  void Function()? onUnreachable;

  /// The server couldn't play this song at once after all (said once for each song): it's waited for.
  void Function(String id)? onCantPlayAtOnce;

  /// The server has something of that song to play after all (its download began): its stream is the song now.
  void Function(String id)? onPlaysNow;

  final Map<String, FetchInfo> _info = {};
  final Map<String, DateTime> _since = {}; // when each was first asked for
  final Map<String, DateTime> _heard = {}; // when the server last said how each is going
  final Set<String> _notAtOnce = {}; // songs the server couldn't play at once (it doesn't try again for a while)
  final Set<String> _readied = {}; // songs the server was asked to get ready ahead (once each)
  /// The server's last answer: how long songs stay on trial, the daily limit (null until it has answered).
  final ValueNotifier<LookupReport?> rulesNow = ValueNotifier(null);
  LookupReport? get rules => rulesNow.value;
  bool unreachable = false;
  int _failures = 0;
  Timer? _timer;
  bool _busy = false;

  FetchInfo? operator [](String id) => _info[id];

  /// Whether this song you don't have plays straight away: the server plays such songs at once while it downloads
  /// them, and hasn't said it couldn't for this one. (False until the server has answered once.)
  bool playsAtOnce(String id) => (rules?.instant ?? false) && !_notAtOnce.contains(id);

  /// Still checking on these (asked for, not there yet, not given up on).
  List<String> get watching => [
    for (final id in _since.keys)
      if (_checked(id)) id,
  ];

  bool _checked(String id) => _now().difference(_since[id]!) < giveUpAfter && (_info[id]?.pending ?? true);

  /// What's known of this song is old: it isn't checked on any more, and it may have come since, or can be had now.
  bool outdated(String id) =>
      _since.containsKey(id) &&
      !_checked(id) &&
      _now().difference(_heard[id] ?? _since[id]!) > const Duration(minutes: 1);

  /// [want], for songs whose turn has come: those last heard of a while ago are asked about anew, and how they're
  /// going is said again ([onChange]).
  Future<void> again(Iterable<String> ids) async {
    for (final id in ids.where(outdated).toList()) {
      _since.remove(id);
      _info.remove(id);
    }
    await want(ids);
  }

  /// Start getting these songs you don't have (ids that aren't songs you don't have, or are already being
  /// got, are left alone).
  Future<void> want(Iterable<String> ids) async {
    final fresh = [
      for (final id in ids.toSet())
        if (id.startsWith('dz-t-') && !_since.containsKey(id)) id,
    ];
    if (fresh.isEmpty) return;
    final t = _now();
    for (final id in fresh) {
      _since[id] = t;
    }
    await check();
  }

  /// This song you don't have plays soon (it's next in the queue): the server gets it ready to play at once now,
  /// so it starts with no wait when its turn comes. Asked once for each song; not for one the server said it can't
  /// play at once, nor once it's here.
  void ahead(String id) {
    final f = _info[id];
    if (getReady == null || !id.startsWith('dz-t-') || _notAtOnce.contains(id) || (f != null && !f.pending)) return;
    if (rules != null && !rules!.instant) return;
    if (!_readied.add(id)) return;
    getReady!(id).catchError((_) {});
  }

  /// Ask about every song still being got (also the timer's job).
  Future<void> check() async {
    if (_busy) return;
    final ids = watching;
    if (ids.isEmpty) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _busy = true;
    try {
      // (a server may answer for the first 100 only)
      for (var i = 0; i < ids.length; i += 100) {
        if (i > 0 && _since.isEmpty) break; // forgotten meanwhile
        final r = await ask(ids.sublist(i, min(i + 100, ids.length)));
        rulesNow.value = r;
        _failures = 0;
        unreachable = false;
        final was = {for (final f in r.songs) f.id: _info[f.id]};
        for (final f in r.songs) {
          _info[f.id] = f;
          _heard[f.id] = _now();
        }
        for (final f in r.songs) {
          final before = was[f.id];
          final cant = f.instant == InstantState.failed && _notAtOnce.add(f.id);
          final after = f.instant == InstantState.playing && _notAtOnce.remove(f.id);
          if (before == null || before.status != f.status || before.songId != f.songId || before.instant != f.instant) {
            onChange?.call(f);
          }
          if (cant) onCantPlayAtOnce?.call(f.id);
          if (after) onPlaysNow?.call(f.id);
        }
      }
    } catch (e) {
      _failures++;
      // the server doesn't know the request (music-lookup isn't in front of it) or keeps not answering
      final missing = e is SubsonicException && (e.code == 70 || e.message.contains('404'));
      if ((missing || _failures >= 3) && !unreachable) {
        unreachable = true;
        onUnreachable?.call();
      }
    } finally {
      _busy = false;
    }
    _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    final ids = watching;
    if (ids.isEmpty) return;
    final newest = ids.map((id) => _since[id]!).reduce((a, b) => a.isAfter(b) ? a : b);
    final soon = !unreachable && _now().difference(newest) < fastFor;
    _timer = Timer(unreachable ? const Duration(seconds: 30) : (soon ? fast : slow), check);
  }

  /// Ask the server for its rules about songs on trial (for Settings), once.
  Future<void> loadRules() async {
    if (rules != null) return;
    try {
      rulesNow.value = await ask(const []);
    } catch (_) {}
  }

  /// Forget everything (a new server, or the setting was switched off).
  void reset() {
    _timer?.cancel();
    _timer = null;
    _info.clear();
    _since.clear();
    _heard.clear();
    _notAtOnce.clear();
    _readied.clear();
    rulesNow.value = null; // another server's rules: this one may not play songs at once
    _failures = 0;
    unreachable = false;
  }
}

/// What happens to songs you don't have when they're got automatically, in plain words.
String trialRules(LookupReport? r) {
  final h = r?.trialHours ?? 24, n = r?.perDay ?? 40;
  final hours = h == 24 ? 'a day' : (h == 1 ? 'an hour' : '${h == h.roundToDouble() ? h.toInt() : h} hours');
  return 'Audition: playing or queueing a song you don\'t have gets it into your "On trial" playlist. Heart it (or add it '
      'to a playlist) to keep it for good; the rest are deleted $hours after they arrive. Up to $n new songs a '
      'day. Off: you\'re asked first.';
}
