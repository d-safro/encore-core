import 'dart:async';
import 'dart:developer' show Timeline;
import 'dart:math' as math;
import 'dart:ui' show FramePhase, PathMetric;

import 'package:clock/clock.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import '../core/host.dart';
import 'widgets.dart';

/// Encore's startup animation, over the app while it opens: the logo's e writes itself like a signature, the
/// record blooms out around it, and the name rises in underneath. Then it fades away to the app, which has
/// been loading behind it.
///
/// It plays once, when Encore is opened from nothing. Not when the app comes back: from the background, from
/// the tray, or to a new window or screen while it was still running (playing music, say). And not when Encore
/// started with nothing on screen ([EncoreHost.startsHidden]; a headset button or the home-screen widget
/// starting the player), or with Reduce animations on. A tap skips it.
class StartupAnimation extends StatefulWidget {
  const StartupAnimation({super.key, required this.child});

  /// The app.
  final Widget child;

  /// The animation itself, then the fade to the app.
  static const length = Duration(milliseconds: 1900);
  static const fade = Duration(milliseconds: 320);

  /// This run of the app has had its one chance at the animation, taken or not.
  static bool _handled = false;

  /// Whether a start like this one gets the animation: someone is looking at the app as it opens. Not started
  /// hidden in the tray, and not started in the background ([lifecycle] is the app's state as it starts).
  @visibleForTesting
  static bool playsFor({required bool startsHidden, required AppLifecycleState? lifecycle}) =>
      !startsHidden && !_away(lifecycle);

  static bool _away(AppLifecycleState? s) =>
      s == AppLifecycleState.paused || s == AppLifecycleState.hidden || s == AppLifecycleState.detached;

  /// Each test starts the app afresh.
  @visibleForTesting
  static void forgetForTest() => _handled = false;

  @override
  State<StartupAnimation> createState() => _StartupAnimationState();
}

class _StartupAnimationState extends State<StartupAnimation>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _c;
  late final Animation<double> _opacity;
  static const _fadeFrom = 1900 / (1900 + 320);

  /// From here to the fade nothing in the picture moves: the moment to draw the app for the first time.
  static const _drawAppAt = 1800 / (1900 + 320);

  bool _show = false;
  bool _started = false;

  /// Whether the app under the animation is drawn yet. Until the picture is still it isn't: the app is built
  /// and loads behind it, but drawing it (its covers, its text, everything for the first time) in the same
  /// frames as the animation made the animation stutter, and nobody could see it anyway.
  bool _appDrawn = false;
  final _layout = _SignatureLayout();
  Stopwatch? _waiting; // from asking for the first frame of the animation until it's drawn

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: StartupAnimation.length + StartupAnimation.fade);
    _opacity = Tween<double>(begin: 1, end: 0).animate(
      CurvedAnimation(
        parent: _c,
        curve: const Interval(_fadeFrom, 1, curve: Curves.easeOut),
      ),
    );
    if (StartupAnimation._handled) return;
    StartupAnimation._handled = true;
    final looking = StartupAnimation.playsFor(
      startsHidden: encoreHost.startsHidden,
      lifecycle: WidgetsBinding.instance.lifecycleState,
    );
    if (!looking) return;
    _show = true;
    WidgetsBinding.instance.addObserver(this);
    _c.addStatusListener((s) {
      if (s == AnimationStatus.completed) _end();
    });
    // from the frame after the app's first: building every screen for the first time is the slowest frame
    // there is, and it would swallow the start of the animation
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || !_show) return;
      _started = true;
      _waiting = clock.stopwatch()..start();
      await _settled();
      if (!mounted || !_show) return;
      _c.addListener(_firstFrame);
      _c.addListener(_drawAppWhenStill);
      _c.forward();
      Timeline.instantSync('Encore startup animation starts'); // for a profile build's timeline
      if (_reportTimings) _timings.start();
    });
  }

  /// Waits (on the empty first picture) for the app's first burst of loading to pass: until frames come on
  /// time again, three in a row, and never more than [_settleAtMost]. Started in the middle of that burst,
  /// the e stuttered as it began to write.
  Future<void> _settled() async {
    final waited = clock.stopwatch()..start();
    Duration? last;
    var onTime = 0;
    while (onTime < 3 && waited.elapsed < _settleAtMost) {
      final frame = Completer<Duration>();
      SchedulerBinding.instance.scheduleFrameCallback((at) => frame.complete(at));
      final at = await frame.future;
      if (!mounted || !_show) return;
      onTime = last != null && at - last < const Duration(milliseconds: 25) ? onTime + 1 : 0;
      last = at;
    }
  }

  static const _settleAtMost = Duration(milliseconds: 600);

  /// `--dart-define=ENCORE_STARTUP_TIMINGS=true` (best in a profile build): how long each frame of the
  /// animation took, printed when it ends.
  static const _reportTimings = bool.fromEnvironment('ENCORE_STARTUP_TIMINGS');
  final _timings = StartupTimings();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Reduce animations (Appearance, or the phone's own switch): straight to the app
    if (_show && !_started && MediaQuery.disableAnimationsOf(context)) _end(rebuild: false);
  }

  /// Nothing was drawn for a while after Encore started: it was started with no screen (a headset button, the
  /// home-screen widget, Android Auto). Whoever opens it later finds the app as it is, with no animation.
  void _firstFrame() {
    _c.removeListener(_firstFrame);
    if ((_waiting?.elapsed ?? Duration.zero) > const Duration(seconds: 3)) _end();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (StartupAnimation._away(state)) _end(); // left while it played: it's over when they come back
  }

  void _drawAppWhenStill() {
    if (_c.value >= _drawAppAt) _drawApp();
  }

  /// Draws the app under the animation, which waits on a still picture while that first drawing is done
  /// (slow: a few frames' worth), then goes on from [from] (or where it was).
  Future<void> _drawApp({double? from}) async {
    if (_appDrawn) return;
    _appDrawn = true;
    _c.removeListener(_drawAppWhenStill);
    _c.stop();
    setState(() {});
    // the frame that draws it and two more: a frame can't start before the one ahead of it is on screen, so by
    // then the app has been drawn once (never longer than a moment, whatever happens)
    final waited = clock.stopwatch()..start();
    for (var i = 0; i < 3 && waited.elapsed < const Duration(milliseconds: 400); i++) {
      await SchedulerBinding.instance.endOfFrame;
      if (!mounted || !_show) return;
    }
    _c.forward(from: from);
  }

  void _skip() {
    if (_c.value >= _fadeFrom) return;
    if (_appDrawn) {
      _c.forward(from: _fadeFrom);
    } else {
      _drawApp(from: _fadeFrom);
    }
  }

  void _end({bool rebuild = true}) {
    if (!_show) return;
    WidgetsBinding.instance.removeObserver(this);
    _c.stop();
    _show = false;
    if (_reportTimings) _timings.stopAndPrint();
    if (rebuild && mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _c.dispose();
    _layout.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // always a Stack with the app first, so the app keeps its place (and its state) when the animation goes
    return Stack(
      fit: StackFit.expand,
      textDirection: TextDirection.ltr,
      children: [
        _Undrawn(undrawn: _show && !_appDrawn, child: widget.child),
        if (_show)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _skip,
            child: ExcludeSemantics(
              child: FadeTransition(
                opacity: _opacity,
                child: RepaintBoundary(
                  child: CustomPaint(
                    key: const ValueKey('startup-animation'),
                    painter: _SignaturePainter(
                      _c,
                      _layout,
                      surface: Theme.of(context).colorScheme.surface,
                      text: Theme.of(context).colorScheme.onSurface,
                      dark: Theme.of(context).brightness == Brightness.dark,
                      fontFamily: Theme.of(context).textTheme.titleLarge?.fontFamily,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// One moment of the animation: how much of each part of the logo and the name is there yet.
@visibleForTesting
class SignatureFrame {
  SignatureFrame._();

  /// The label's and the record's radius, in the logo's own units (17.5 and 29.5 when finished).
  double labelR = 0, discR = 0;

  /// How much of the e is written (0 to 1), and how dark each groove is (inner to outer).
  double e = 0;
  List<double> grooves = const [0, 0, 0];

  /// The light sweeping round the record as it lands: its strength and where it is.
  double sheen = 0, sheenAngle = 0;

  /// The soft light behind the logo, and the rings that ripple out from it: (radius, opacity, width).
  double glow = 0;
  List<(double, double, double)> pulses = const [];

  /// How far the logo has moved up to make room for the name (0 to 1), and each letter's opacity and drop.
  double lift = 0;
  List<(double, double)> letters = const [];

  /// The animation [ms] milliseconds in. From [StartupAnimation.length] on it is the logo as [EncoreLogo]
  /// draws it, with the name under it.
  factory SignatureFrame.at(double ms) {
    final t = ms.clamp(0.0, StartupAnimation.length.inMilliseconds.toDouble());
    final f = SignatureFrame._();
    f.labelR = 17.5 * _outBack(_seg(t, 0, 340), 1.4);
    f.e = _inOutCubic(_seg(t, 140, 780));
    final bloom = _seg(t, 700, 1350);
    f.discR = bloom > 0 ? 17.5 + 12 * _spring(bloom) : 0;
    f.grooves = [for (var i = 0; i < 3; i++) _seg(t, 780 + i * 70, 1000 + i * 70)];
    final sweep = _seg(t, 760, 1650);
    f.sheen = math.sin(math.pi * sweep) * 0.5;
    f.sheenAngle = -1.2 + 2.8 * _outCubic(sweep);
    f.glow = 0.25 * _outCubic(_seg(t, 0, 500)) + 0.35 * _outCubic(_seg(t, 700, 1200));
    f.pulses = [];
    for (final (start, strength) in const [(820.0, 0.55), (1000.0, 0.35)]) {
      final x = _seg(t, start, start + 800);
      if (x > 0 && x < 1) f.pulses.add((29.5 + 30 * _outCubic(x), strength * (1 - x) * (1 - x), 0.4 + 0.9 * (1 - x)));
    }
    f.lift = _inOutCubic(_seg(t, 1000, 1500));
    f.letters = [];
    for (var i = 0; i < _name.length; i++) {
      final p = _outCubic(_seg(t, 1120 + i * 45, 1500 + i * 45));
      f.letters.add((p, (1 - p) * 0.45));
    }
    return f;
  }
}

const _name = 'Encore';

double _seg(double t, double a, double b) => ((t - a) / (b - a)).clamp(0.0, 1.0);
double _outCubic(double x) => 1 - math.pow(1 - x, 3).toDouble();
double _inOutCubic(double x) => x < 0.5 ? 4 * x * x * x : 1 - math.pow(-2 * x + 2, 3) / 2;
double _outBack(double x, double s) => 1 + (s + 1) * math.pow(x - 1, 3) + s * math.pow(x - 1, 2);
// overshoots, then settles (and is exactly 1 at the end)
double _spring(double x) => x <= 0
    ? 0
    : x >= 1
    ? 1
    : 1 - math.exp(-5.5 * x) * math.cos(10 * x) * (1 - x);

/// The app, not drawn while [undrawn] (still built and laid out, and still there for screen readers).
class _Undrawn extends SingleChildRenderObjectWidget {
  const _Undrawn({required this.undrawn, required super.child});
  final bool undrawn;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderUndrawn(undrawn);

  @override
  void updateRenderObject(BuildContext context, _RenderUndrawn renderObject) => renderObject.undrawn = undrawn;
}

class _RenderUndrawn extends RenderProxyBox {
  _RenderUndrawn(this._undrawn);
  bool _undrawn;
  set undrawn(bool v) {
    if (v == _undrawn) return;
    _undrawn = v;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!_undrawn) super.paint(context, offset);
  }
}

/// What stays the same from frame to frame at one size: the e's stroke (around the origin) and the laid-out
/// name. Made once, not again for every frame.
class _SignatureLayout {
  Object? _key;
  late Path e;
  late PathMetric eStroke;
  TextPainter? whole;
  late List<double> letterX;

  void update(double s, TextStyle style) {
    final key = (s, style);
    if (key == _key) return;
    _key = key;
    e = encoreLogoE(Offset.zero, s);
    eStroke = e.computeMetrics().first;
    whole?.dispose();
    final w = whole = TextPainter(
      text: TextSpan(text: _name, style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    letterX = [for (var i = 0; i < _name.length; i++) w.getOffsetForCaret(TextPosition(offset: i), Rect.zero).dx];
  }

  void dispose() => whole?.dispose();
}

class _SignaturePainter extends CustomPainter {
  _SignaturePainter(
    this.progress,
    this.layout, {
    required this.surface,
    required this.text,
    required this.dark,
    required this.fontFamily,
  }) : super(repaint: progress);

  final Animation<double> progress;
  final _SignatureLayout layout;
  final Color surface, text;
  final bool dark;
  final String? fontFamily;

  @override
  void paint(Canvas canvas, Size size) {
    final total = (StartupAnimation.length + StartupAnimation.fade).inMilliseconds;
    final f = SignatureFrame.at(progress.value * total);
    final w = size.width, h = size.height;
    // the logo's width: about a third of a phone's, never huge in a big window
    final d = math.min(w * 0.36, h * 0.22).clamp(72.0, 160.0);
    final s = d / 59, fontSize = d * 0.3, gap = d * 0.2;
    final c = Offset(w / 2, h / 2 - f.lift * (gap + fontSize) / 2);

    canvas.drawRect(Offset.zero & size, Paint()..color = surface);
    if (f.glow > 0) {
      final light = encoreLogoDeep.withValues(alpha: (dark ? 0.2 : 0.26) * f.glow);
      canvas.drawRect(
        Offset.zero & size,
        Paint()
          ..shader = RadialGradient(colors: [light, light.withValues(alpha: 0)])
              .createShader(Rect.fromCircle(center: c, radius: d * 1.9)),
      );
    }
    final ripple = dark ? const Color(0xFF8C9EFF) : const Color(0xFF687CF0);
    for (final (r, a, width) in f.pulses) {
      canvas.drawCircle(
        c,
        r * s,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = width * s
          ..color = ripple.withValues(alpha: a),
      );
    }

    final gradient = encoreLogoGradient(c, s);
    if (f.discR > 0) {
      canvas.drawCircle(c, f.discR * s, Paint()..shader = gradient);
      for (final (i, r) in const [20.5, 23.5, 26.5].indexed) {
        if (f.grooves[i] <= 0 || f.discR < r + 0.5) continue;
        canvas.drawCircle(
          c,
          r * s,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = s
            ..color = encoreLogoInk.withValues(alpha: 0.22 * f.grooves[i]),
        );
      }
      if (f.sheen > 0.005) {
        // light catching the record: two bright wedges across from each other, a faint shadow between them
        final white = Colors.white.withValues(alpha: f.sheen), shade = encoreLogoInk.withValues(alpha: f.sheen * 0.22);
        final none = Colors.white.withValues(alpha: 0), noShade = encoreLogoInk.withValues(alpha: 0);
        canvas.drawCircle(
          c,
          f.discR * s,
          Paint()
            ..shader = SweepGradient(
              colors: [none, white, none, noShade, shade, noShade, none, white, none, noShade, shade, noShade, none],
              stops: const [0, 0.07, 0.14, 0.24, 0.31, 0.38, 0.5, 0.57, 0.64, 0.74, 0.81, 0.88, 1],
              transform: GradientRotation(f.sheenAngle),
            ).createShader(Rect.fromCircle(center: c, radius: 29.5 * s)),
        );
      }
    }
    if (f.labelR > 0) canvas.drawCircle(c, f.labelR * s, Paint()..color = encoreLogoInk);
    final style = TextStyle(
      fontFamily: fontFamily,
      fontSize: fontSize,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.015 * fontSize,
      height: 1.2,
      color: text,
    );
    layout.update(s, style);
    if (f.e > 0.002) {
      canvas.save();
      canvas.translate(c.dx, c.dy);
      canvas.drawPath(
        f.e < 1 ? layout.eStroke.extractPath(0, layout.eStroke.length * f.e) : layout.e,
        Paint()
          ..shader = encoreLogoGradient(Offset.zero, s)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.9 * s
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
      canvas.restore();
    }

    // the name: each letter where it sits in the whole word, rising into place one after the other
    final whole = layout.whole!;
    final left = w / 2 - whole.width / 2, top = c.dy + d / 2 + gap + fontSize / 2 - whole.height / 2;
    if (f.letters.every((l) => l.$1 >= 1)) {
      whole.paint(canvas, Offset(left, top));
    } else {
      for (final (i, (alpha, drop)) in f.letters.indexed) {
        if (alpha <= 0) continue;
        final letter = TextPainter(
          text: TextSpan(text: _name[i], style: style.copyWith(color: text.withValues(alpha: text.a * alpha))),
          textDirection: TextDirection.ltr,
        )..layout();
        letter.paint(canvas, Offset(left + layout.letterX[i], top + drop * fontSize));
        letter.dispose();
      }
    }
  }

  @override
  bool shouldRepaint(_SignaturePainter old) =>
      old.surface != surface || old.text != text || old.dark != dark || old.fontFamily != fontFamily;
}

/// The frames drawn while the startup animation played, for `ENCORE_STARTUP_TIMINGS` (see
/// [StartupAnimation]): how many, the slowest, and how many took longer than a frame at 60 Hz.
@visibleForTesting
class StartupTimings {
  final frames = <FrameTiming>[];
  bool _on = false;

  void start() {
    if (_on) return;
    _on = true;
    SchedulerBinding.instance.addTimingsCallback(_add);
  }

  void _add(List<FrameTiming> t) => frames.addAll(t);

  /// One line: frames, slowest build (the app's own work), slowest raster (drawing), and frames over 16.7 ms.
  String summary() {
    const budget = Duration(microseconds: 16667);
    Duration most(Duration Function(FrameTiming) of) =>
        frames.fold(Duration.zero, (m, f) => of(f) > m ? of(f) : m);
    final slow = frames.where((f) => f.buildDuration > budget || f.rasterDuration > budget).length;
    String ms(Duration d) => (d.inMicroseconds / 1000).toStringAsFixed(1);
    return 'Encore startup animation: ${frames.length} frames, slowest build ${ms(most((f) => f.buildDuration))} ms, '
        'slowest raster ${ms(most((f) => f.rasterDuration))} ms, slowest in all ${ms(most((f) => f.totalSpan))} ms, '
        '$slow over 16.7 ms';
  }

  void stopAndPrint() {
    if (!_on) return;
    _on = false;
    // the last frames' timings arrive a moment later
    Future.delayed(const Duration(milliseconds: 300), () {
      SchedulerBinding.instance.removeTimingsCallback(_add);
      debugPrint(summary());
      for (final f in frames) {
        int at(FramePhase p) => (f.timestampInMicroseconds(p) - frames.first.timestampInMicroseconds(FramePhase.vsyncStart)) ~/ 1000;
        debugPrint('  at ${at(FramePhase.vsyncStart)} ms: waited ${f.vsyncOverhead.inMicroseconds} us, '
            'build ${f.buildDuration.inMicroseconds} us, raster ${f.rasterDuration.inMicroseconds} us, '
            'in all ${f.totalSpan.inMicroseconds} us');
      }
    });
  }
}
