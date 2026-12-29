// The server's clock (data/server_clock.dart) on a device that sleeps: its own counter stands still meanwhile, on
// Linux and Android, and its wall clock doesn't.
import 'package:encore_core/data/server_clock.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late int counter, wall, real; // real: the server's time
  late ServerClock clock;
  void pass(int ms, {bool asleep = false}) {
    real += ms;
    wall += ms;
    if (!asleep) counter += ms;
  }

  void ask(int rtt, {int sleeps = 0}) {
    final sent = clock.localNow;
    pass(rtt ~/ 2);
    final answer = real;
    pass(sleeps, asleep: true);
    pass(rtt - rtt ~/ 2);
    clock.add(sent, clock.localNow, answer);
  }

  int off() => clock.now() - real;

  setUp(() {
    (counter, wall, real) = (1000, 5000000, 9000000);
    clock = ServerClock(local: () => counter, wall: () => wall);
    for (final rtt in [42, 31, 28, 35, 30]) {
      ask(rtt);
    }
    pass(60000);
    ask(30);
    expect(off().abs(), lessThan(20));
  });

  test('right again as soon as the device wakes, and from the next answers on', () {
    pass(20 * 60000, asleep: true);
    final head = Playhead(id: 's1', positionMs: 30000, at: clock.now(), playing: true);
    expect(head.positionAt(real), closeTo(30000, 20), reason: 'friends would jump to a later song');
    for (final rtt in [55, 48]) {
      ask(rtt);
      expect(off().abs(), lessThan(30));
    }
  });

  test('an answer that came while it slept says nothing', () {
    ask(30, sleeps: 20 * 60000);
    expect(off().abs(), lessThan(20));
  });

  test("the wall clock set by hand is put right by the next answer, however slow; set back it doesn't matter", () {
    wall -= 3600000;
    expect(off().abs(), lessThan(20));
    wall += 3600000;
    ask(400);
    expect(off().abs(), lessThan(210));
    ask(30);
    expect(off().abs(), lessThan(20));
  });
}
