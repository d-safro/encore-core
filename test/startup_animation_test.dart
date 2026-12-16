import 'package:encore_core/core/host.dart';
import 'package:encore_core/ui/startup_animation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A page that remembers how often it was tapped: it must keep that through the animation coming and going.
class _Counter extends StatefulWidget {
  const _Counter();
  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  int n = 0;
  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: TextButton(onPressed: () => setState(() => n++), child: Text('Tapped $n')),
    ),
  );
}

class _Hidden extends EncoreHost {
  const _Hidden();
  @override
  bool get startsHidden => true;
}

Widget _app({bool reduceMotion = false, Key? key}) => MaterialApp(
  home: const _Counter(),
  builder: (ctx, child) => MediaQuery(
    data: MediaQuery.of(ctx).copyWith(disableAnimations: reduceMotion),
    child: StartupAnimation(key: key, child: child!),
  ),
);

final _animation = find.byKey(const ValueKey('startup-animation'));

void main() {
  setUp(StartupAnimation.forgetForTest);
  tearDown(() => encoreHost = const EncoreHost());

  testWidgets('plays over the app once, then gives way to it', (t) async {
    await t.pumpWidget(_app());
    expect(_animation, findsOneWidget);
    expect(find.text('Tapped 0'), findsOneWidget); // the app is already there behind it
    await t.pump(const Duration(milliseconds: 16));
    await t.pump(const Duration(milliseconds: 1000));
    expect(_animation, findsOneWidget);
    await t.tap(find.text('Tapped 0'), warnIfMissed: false);
    await t.pump();
    expect(find.text('Tapped 0'), findsOneWidget); // nothing behind it is pressed by accident
    await t.pump(StartupAnimation.length + StartupAnimation.fade);
    expect(_animation, findsNothing);
    await t.tap(find.text('Tapped 0'));
    await t.pump();
    expect(find.text('Tapped 1'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('the app keeps its state when the animation goes', (t) async {
    await t.pumpWidget(_app());
    final before = t.state(find.byType(_Counter));
    await t.pumpAndSettle();
    expect(_animation, findsNothing);
    expect(t.state(find.byType(_Counter)), same(before));
  });

  testWidgets('not again while the app is running: only a fresh start plays it', (t) async {
    await t.pumpWidget(_app());
    await t.pumpAndSettle();
    // the app is drawn anew without having been closed (back from the tray, a new window, a new screen)
    await t.pumpWidget(_app(key: UniqueKey()));
    expect(_animation, findsNothing);
    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(_app());
    expect(_animation, findsNothing);
  });

  testWidgets('not when the app comes back from the background', (t) async {
    await t.pumpWidget(_app());
    await t.pumpAndSettle();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    expect(_animation, findsNothing);
  });

  test('not when Encore started in the background or hidden: only with someone looking', () {
    bool plays(AppLifecycleState? l, {bool hidden = false}) =>
        StartupAnimation.playsFor(startsHidden: hidden, lifecycle: l);
    expect(plays(AppLifecycleState.resumed), isTrue);
    expect(plays(AppLifecycleState.inactive), isTrue); // on screen, another window has the keyboard
    expect(plays(null), isTrue); // a system that doesn't say
    expect(plays(AppLifecycleState.paused), isFalse);
    expect(plays(AppLifecycleState.hidden), isFalse);
    expect(plays(AppLifecycleState.detached), isFalse);
    expect(plays(AppLifecycleState.resumed, hidden: true), isFalse);
  });

  testWidgets('not when the desktop started hidden in the tray', (t) async {
    encoreHost = const _Hidden();
    await t.pumpWidget(_app());
    expect(_animation, findsNothing);
    await t.pump(const Duration(seconds: 1));
    expect(_animation, findsNothing);
  });

  testWidgets('not when nothing was drawn for a while after it started (no screen yet)', (t) async {
    await t.pumpWidget(_app());
    await t.pump(const Duration(seconds: 30)); // the first frame anyone could see
    await t.pump();
    expect(_animation, findsNothing);
  });

  testWidgets('leaving while it plays ends it', (t) async {
    await t.pumpWidget(_app());
    await t.pump(const Duration(milliseconds: 16));
    await t.pump(const Duration(milliseconds: 500));
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    addTearDown(() => t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    await t.pump();
    expect(_animation, findsNothing);
  });

  testWidgets('Reduce animations: straight to the app', (t) async {
    await t.pumpWidget(_app(reduceMotion: true));
    expect(_animation, findsNothing);
    await t.tap(find.text('Tapped 0'));
    await t.pump();
    expect(find.text('Tapped 1'), findsOneWidget);
  });

  testWidgets('a tap skips to the app', (t) async {
    await t.pumpWidget(_app());
    await t.pump(const Duration(milliseconds: 16));
    await t.pump(const Duration(milliseconds: 300));
    await t.tapAt(const Offset(20, 20));
    await t.pump();
    await t.pump(StartupAnimation.fade + const Duration(milliseconds: 20));
    expect(_animation, findsNothing);
  });

  test('it ends as the logo itself, with the whole name under it', () {
    for (final ms in [1900.0, 2000.0, 2220.0]) {
      final f = SignatureFrame.at(ms);
      expect(f.discR, 29.5); // EncoreLogo's record, label, grooves and e
      expect(f.labelR, 17.5);
      expect(f.grooves, [1, 1, 1]);
      expect(f.e, 1);
      expect(f.sheen, closeTo(0, 1e-9));
      expect(f.pulses, isEmpty);
      expect(f.lift, 1);
      expect(f.letters, List.filled(6, (1.0, 0.0)));
    }
  });

  test('it starts from nothing, and the e is written before the record appears', () {
    final start = SignatureFrame.at(0);
    expect([start.discR, start.labelR, start.e, start.glow, start.lift], everyElement(0));
    expect(start.letters.every((l) => l.$1 == 0), isTrue);
    final written = SignatureFrame.at(690);
    expect(written.e, greaterThan(0.95));
    expect(written.discR, 0);
    // the record overshoots a little as it blooms, then settles
    expect(
      [for (var ms = 700.0; ms < 1350; ms += 10) SignatureFrame.at(ms).discR].reduce((a, b) => a > b ? a : b),
      inInclusiveRange(29.6, 32.5),
    );
  });
}
