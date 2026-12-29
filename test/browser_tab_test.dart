// Encore open in more than one tab of a browser (core/browser_tab.dart): each tab has a number of its own, and with it
// its own device, so a remote command is done by one tab. Here the notes the tabs leave each other are a map.
import 'package:encore_core/core/browser_tab.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Map<int, String> notes;
  late int clock;
  setUp(() => (notes, clock) = ({}, 1000000));
  TabNumbers tab(String me, {int wanted = 1}) => TabNumbers(
    read: (n) => notes[n],
    write: (n, note) => note == null ? notes.remove(n) : notes[n] = note,
    me: me,
    now: () => clock,
    wanted: wanted,
  );

  test('the first tab is 1, one beside it 2, and they stay so', () {
    final a = tab('a'), b = tab('b'), c = tab('c');
    expect([a.take(), b.take(), c.take()], [1, 2, 3]);
    for (var i = 0; i < 20; i++) {
      clock += 60000; // (hidden tabs, whose timers run once a minute)
      expect([a.take(), b.take(), c.take()], [1, 2, 3]);
    }
  });

  test('a tab that closed leaves its number to the next one; one loaded again keeps its own', () {
    final a = tab('a'), b = tab('b')..take();
    expect((a.take(), b.wanted), (2, 1));
    b.leave();
    // a is loaded again: a new page that remembers it was 2
    a.leave();
    expect(tab('a2', wanted: 2).take(), 2);
    expect(tab('c').take(), 1);
    // a copy of the tab ("Duplicate") remembers the same number, which is taken
    expect(tab('d', wanted: 2).take(), 3);
  });

  test('a tab that crashed or slept is forgotten, and gets another number when it wakes', () {
    final a = tab('a')..take();
    clock += 100000;
    expect(tab('b').take(), 2);
    clock += 60000;
    expect(tab('c').take(), 1);
    expect(a.take(), 3);
  });

  test('two that took the same number at the same moment part at the next look', () {
    final a = tab('a')..take();
    notes.clear(); // (b looked before it saw a's note)
    final b = tab('b')..take();
    expect([a.take(), b.take()], [2, 1]);
  });
}
