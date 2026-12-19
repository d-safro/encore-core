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
    await t.pumpAndSettle(); // it waits a few frames for the app to be drawn under it, then fades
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
    for (var i = 0; i < 3; i++) {
      await t.pump(const Duration(milliseconds: 16)); // the app drawn under it
    }
    await t.pump(StartupAnimation.fade + const Duration(milliseconds: 20));
    expect(_animation, findsNothing);
  });

  // what made it stutter: the app loading and being drawn for the first time in the same frames
  testWidgets('the app is not drawn under it until the picture is still, then before the fade', (t) async {
    var drawn = 0;
    await t.pumpWidget(
      MaterialApp(
        home: CustomPaint(painter: _Counting(() => drawn++), child: const SizedBox.expand()),
        builder: (ctx, child) => StartupAnimation(child: child!),
      ),
    );
    expect(drawn, 0); // the first frame: only the animation
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 16)); // frames on time: it starts
    }
    for (var ms = 0; ms < 1700; ms += 100) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(drawn, 0); // still built (and loading) behind it, just not drawn
    expect(_animation, findsOneWidget);
    await t.pump(const Duration(milliseconds: 150)); // 1.8 s in: from here the picture doesn't move
    await t.pump(const Duration(milliseconds: 16));
    expect(drawn, greaterThan(0));
    expect(_animation, findsOneWidget);
    // and the animation waited for it: the fade comes after, whole
    final opacity = t.widget<FadeTransition>(find.ancestor(of: _animation, matching: find.byType(FadeTransition)));
    expect(opacity.opacity.value, 1);
    await t.pumpAndSettle();
    expect(_animation, findsNothing);
    expect(t.takeException(), isNull);
  });

  // and what made its start stutter: the app's first burst of loading, as the e began to write
  testWidgets('it waits for the app to settle before it starts, but not for long', (t) async {
    await t.pumpWidget(_app());
    final e = find.byKey(const ValueKey('startup-animation'));
    CustomPainter painter() => t.widget<CustomPaint>(e).painter!;
    // frames late (the app busy loading): it waits on the empty first picture
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 60));
    }
    expect(_value(painter()), 0);
    // three on time: it starts
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 16));
    }
    await t.pump(const Duration(milliseconds: 100));
    expect(_value(painter()), greaterThan(0));
  });

  testWidgets('a busy app delays the start by 0.6 s at most', (t) async {
    await t.pumpWidget(_app());
    final e = find.byKey(const ValueKey('startup-animation'));
    for (var i = 0; i < 12; i++) {
      await t.pump(const Duration(milliseconds: 60)); // never on time
    }
    await t.pump(const Duration(milliseconds: 100));
    expect(_value(t.widget<CustomPaint>(e).painter!), greaterThan(0));
  });

  testWidgets('the app is drawn at once when the animation is skipped by leaving', (t) async {
    var drawn = 0;
    await t.pumpWidget(
      MaterialApp(
        home: CustomPaint(painter: _Counting(() => drawn++), child: const SizedBox.expand()),
        builder: (ctx, child) => StartupAnimation(child: child!),
      ),
    );
    await t.pump(const Duration(milliseconds: 16));
    await t.pump(const Duration(milliseconds: 300));
    expect(drawn, 0);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    addTearDown(() => t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    await t.pump();
    expect(_animation, findsNothing);
    expect(drawn, greaterThan(0));
  });

  testWidgets('Reduce animations: the app is drawn from the first frame', (t) async {
    var drawn = 0;
    await t.pumpWidget(
      MaterialApp(
        home: CustomPaint(painter: _Counting(() => drawn++), child: const SizedBox.expand()),
        builder: (ctx, child) => MediaQuery(
          data: MediaQuery.of(ctx).copyWith(disableAnimations: true),
          child: StartupAnimation(child: child!),
        ),
      ),
    );
    expect(drawn, greaterThan(0));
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

class _Counting extends CustomPainter {
  _Counting(this.onPaint);
  final VoidCallback onPaint;
  @override
  void paint(Canvas canvas, Size size) => onPaint();
  @override
  bool shouldRepaint(_Counting old) => false;
}

/// How far the animation is (the painter's progress).
double _value(CustomPainter p) => (p as dynamic).progress.value as double;
