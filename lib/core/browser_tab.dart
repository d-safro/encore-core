import 'browser_tab_none.dart' if (dart.library.js_interop) 'browser_tab_web.dart' as impl;

/// Which of this browser's open tabs with Encore this one is: 1 for the first (and in the apps), 2 for one opened
/// beside it… Each tab plays by itself, so each is a device of its own to the server (data/devices.dart).
int browserTab() => impl.browserTab();

/// How the tabs share out their numbers: each keeps a note under its number, in storage they all see, saying it's
/// theirs and when they last said so. A tab that closes takes its note away; one that crashed, or that the browser put
/// to sleep, stops renewing it, and after [forgotten] its number is free.
class TabNumbers {
  TabNumbers({required this.read, required this.write, required this.me, required this.now, this.wanted = 1});

  final String? Function(int n) read;

  /// (null: take the note away)
  final void Function(int n, String? note) write;

  /// This tab's own name in the notes.
  final String me;
  final int Function() now; // ms

  /// The number this tab had last, had before it was loaded again, or 1.
  int wanted;

  static const renewEvery = Duration(seconds: 20);

  /// (a hidden tab's timers may run only once a minute)
  static const forgotten = Duration(seconds: 150);

  /// This tab's number: the one it has, or the first that's free. Renews its note.
  int take() {
    var n = wanted;
    if (!_free(n)) {
      n = 1;
      while (!_free(n)) {
        n++;
      }
    }
    write(n, '$me ${now()}');
    return wanted = n;
  }

  /// The tab closes (or goes away for a moment: [take] gets the same one back if nobody took it).
  void leave() {
    if (read(wanted)?.split(' ').first == me) write(wanted, null);
  }

  bool _free(int n) {
    final note = read(n)?.split(' ');
    if (note == null || note.length != 2 || note[0] == me) return true;
    final age = now() - (int.tryParse(note[1]) ?? 0);
    return age.abs() > forgotten.inMilliseconds;
  }
}
