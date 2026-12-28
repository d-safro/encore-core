// Synced lyrics follow the song wherever they're opened: only the lines near the screen exist, so a line far from
// them has to be scrolled to first. Scrolling away by hand is left alone. Run as the phone (test/support/phone_rig.dart).
import 'dart:async';

import 'package:encore_core/data/models.dart';
import 'package:encore_core/ui/screens/player.dart';
import 'package:encore_core/ui/state.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/phone_rig.dart';

/// 60 lines, 4 seconds apart; some long enough to wrap.
final _lyrics = Lyrics(synced: true, lines: [
  for (var i = 0; i < 60; i++)
    LyricLine(Duration(seconds: i * 4), i % 7 == 3 ? 'line $i, one of the long ones that go on over two rows or more' : 'line $i'),
]);

void main() {
  setUpAll(setUpPhoneRig);

  late StreamController<PositionData> pos;
  PositionData at(num s) => PositionData(Duration(milliseconds: (s * 1000).round()), Duration.zero, const Duration(minutes: 4));

  /// The player with its lyrics open, [from] seconds into the song.
  Future<void> open(WidgetTester t, num from, {bool both = false}) async {
    pos = StreamController<PositionData>.broadcast();
    addTearDown(pos.close);
    await pumpPhone(t, '/player', settings: {if (both) 'playerLayout': 'coverLyrics'}, overrides: [
      lyricsProvider.overrideWith((ref, id) async => _lyrics),
      positionProvider.overrideWith((ref) async* {
        yield at(from);
        yield* pos.stream;
      }),
    ]);
    if (!both) {
      await t.tap(find.byTooltip('Lyrics'));
      await settle(t);
    }
  }

  bool shows(WidgetTester t, int line) {
    final f = find.textContaining(RegExp('^line $line\\b'));
    return f.evaluate().isNotEmpty && t.getRect(find.byType(LyricsView)).contains(t.getCenter(f));
  }

  /// The song goes on from [from] to [to] seconds; the lines sung meanwhile that weren't on screen.
  Future<List<int>> missed(WidgetTester t, int from, int to) async {
    final out = <int>[];
    for (var s = from; s <= to; s++) {
      pos.add(at(s));
      await t.pump(const Duration(milliseconds: 100));
      await t.pump(const Duration(milliseconds: 400));
      if (!shows(t, s ~/ 4)) out.add(s ~/ 4);
    }
    return out;
  }

  for (final both in [false, true]) {
    testWidgets('opened two minutes in${both ? ', under the cover' : ''}: the line being sung is on screen, to the end', (t) async {
      if (!asPhone) return;
      await open(t, 120, both: both);
      expect(shows(t, 30), isTrue);
      expect(await missed(t, 121, 236), isEmpty);
    });
  }

  testWidgets('a long jump on the seek bar, there and back', (t) async {
    if (!asPhone) return;
    await open(t, 0);
    expect(await missed(t, 1, 6), isEmpty);
    expect(await missed(t, 200, 206), isEmpty);
    expect(await missed(t, 20, 26), isEmpty);
  });

  testWidgets('scrolled away by hand to read on: it stays there, until the song gets there or you jump', (t) async {
    if (!asPhone) return;
    await open(t, 0);
    await t.drag(find.byType(LyricsView), const Offset(0, -500));
    await t.drag(find.byType(LyricsView), const Offset(0, -500));
    await settle(t);
    expect(shows(t, 0), isFalse);
    final there = [for (var i = 0; i < 60; i++) if (shows(t, i)) i];
    await missed(t, 1, 14);
    expect([for (var i = 0; i < 60; i++) if (shows(t, i)) i], there);
    await missed(t, 180, 181);
    expect(shows(t, 45), isTrue);
  });
}
