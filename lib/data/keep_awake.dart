import 'dart:async';

import '../core/host.dart';

/// Keeps Encore running while songs and audiobooks download with the app in the background (the phone's "Downloading"
/// notification), like Spotify. Without it Android pauses the app soon after you leave it. The phone is told one number
/// for all of them: the end of one doesn't stop the others.
///
/// Android doesn't let an app in the background start this again, so a short break (no signal, the server restarts, a
/// song that's tried again in a minute) doesn't end it: it ends [patience] after anything last arrived. Not later, as
/// the phone stays awake for it.
class KeepAwake {
  static Duration patience = const Duration(minutes: 10);

  final _what = <String, _Downloading>{};
  Timer? _over;

  /// [left] of [what] still to come (0: done, or called off). [now]: they're downloading at the moment; else [soon]
  /// says whether they carry on by themselves.
  void tell(String what, int left, {bool now = true, bool soon = true}) {
    if (left <= 0) {
      _what.remove(what);
    } else {
      final d = _what[what] ??= _Downloading();
      d.left = left;
      d.now = now;
      d.soon = soon;
    }
    _say();
  }

  /// Some of [what] just arrived.
  void arrived(String what) => _what[what]?.last = DateTime.now();

  void _say() {
    _over?.cancel();
    _over = null;
    var left = 0;
    Duration? wait;
    for (final d in _what.values) {
      if (!d.now) {
        final last = d.last;
        if (!d.soon || last == null) continue;
        final more = patience - DateTime.now().difference(last);
        if (more <= Duration.zero) continue;
        if (wait == null || more < wait) wait = more;
      }
      left += d.left;
    }
    if (wait != null) _over = Timer(wait + const Duration(milliseconds: 100), _say);
    encoreHost.downloading(left);
  }
}

class _Downloading {
  int left = 0;
  bool now = false, soon = false;
  DateTime? last; // when some of it last arrived
}

final keepAwake = KeepAwake();
