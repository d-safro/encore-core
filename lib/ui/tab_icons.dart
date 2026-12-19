// The bottom tabs' icons, drawn here in parts so that each part can move by itself when its tab is tapped:
// the house jumps and its roof flies off, the sparkles go off one after another, a record slides out of its sleeve
// while the note on it dances, the magnifying glass swings and a glint runs round its lens.
//
// Each is drawn in a 24 x 24 box like the Material icon it stands in for, as an outline (its tab is closed) or
// coloured in (its tab is open), and anywhere between the two.
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../core/appearance.dart';
import 'tab_bar.dart' show TabDestination;

/// A bottom tab's icon: [open] of the way (0 to 1) from the outline to coloured in, and [move] of the way (0 to 1)
/// through the move it makes when it's tapped (0 and 1 are both at rest).
class TabIcon extends StatelessWidget {
  const TabIcon({super.key, required this.tab, required this.open, required this.move, required this.color});

  final TabDestination tab;
  final double open, move;
  final Color color;

  static const size = 24.0;

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: const Size.square(size),
    painter: TabIconPainter(motion: tab.motion, open: open, move: move, color: color),
  );
}

/// 0 outside [from]..[to], rising to 1 half way between them and falling back.
double _arc(double t, double from, double to) =>
    t <= from || t >= to ? 0 : math.sin(math.pi * (t - from) / (to - from));

/// How far [t] is through [from]..[to]: 0 before, 1 after.
double _span(double t, double from, double to) => ((t - from) / (to - from)).clamp(0.0, 1.0);

/// Where the parts of a tapped icon are, [t] of the way (0 to 1) through its move. Every list is the same at 0
/// and at 1: the icon at rest. What the numbers are is each icon's own business (see its paint method); they are
/// here, apart from the drawing, so that a test can read them.
List<double> tabIconPose(TabMotion motion, double t) {
  switch (motion) {
    case TabMotion.hop:
      // the house crouches and jumps; its roof flies off higher, wobbling, and comes down after the walls have
      // landed; the walls give under each landing, and the doorway with them
      final flight = _span(t, 0.16, 0.66);
      return [
        -3 * _arc(t, 0.12, 0.48), // the walls' jump
        0.13 * _arc(t, 0, 0.16) - 0.07 * _arc(t, 0.14, 0.44) + 0.13 * _arc(t, 0.46, 0.64) + 0.07 * _arc(t, 0.64, 0.8),
        -6.4 * _arc(t, 0.16, 0.66) - 1.1 * _arc(t, 0.7, 0.88), // the roof's flight
        0.22 * math.sin(2 * math.pi * flight) * (1 - flight), // and its tilt
        1 - 0.55 * _arc(t, 0.46, 0.66) + 0.14 * _arc(t, 0.66, 0.9), // how tall the doorway is
      ];
    case TabMotion.twinkle:
      // the big star turns a quarter (which leaves it as it was) and swells; the small ones go out and flare
      // back, first the upper, then the lower; two tiny ones show for a moment and are gone
      double flare(double u) =>
          math.cos(math.pi * u).abs() + (u > 0.5 && u < 1 ? 0.45 * math.sin(math.pi * (u - 0.5) / 0.5) : 0);
      final big = Curves.easeInOutCubic.transform(_span(t, 0, 0.72));
      final upper = _span(t, 0.1, 0.6), lower = _span(t, 0.36, 0.9);
      return [
        big * math.pi / 2, // the big star's turn
        1 - 0.24 * _arc(t, 0, 0.36) + 0.16 * _arc(t, 0.3, 0.8), // and its size
        flare(upper), // the upper star's size
        upper * math.pi / 2, // and its turn
        flare(lower), // the lower star's
        lower * math.pi / 2,
        _arc(t, 0.22, 0.62), // the tiny stars' sizes
        _arc(t, 0.48, 0.9),
      ];
    case TabMotion.sway:
      // a record slides out of its sleeve, turning, and back in; the note on the sleeve jumps twice, leaning one
      // way and the other; the sleeve behind slides out the other way
      final out = _arc(t, 0.08, 0.86);
      return [
        -2.2 * _arc(t, 0.04, 0.4) - 1.2 * _arc(t, 0.46, 0.74), // the note's jump
        0.36 * math.sin(3 * math.pi * t) * (1 - t), // and its lean
        _arc(t, 0.1, 0.8), // how far out the sleeve behind is
        Curves.easeOut.transform(out), // how far out the record is
        2 * math.pi * t, // and how far it has turned
      ];
    case TabMotion.orbit:
      // the glass swings back and forth from the end of its handle, its lens swells, and a glint runs once round
      // inside the lens
      final round = Curves.easeInOut.transform(_span(t, 0.1, 0.92));
      return [
        -0.46 * math.sin(2 * math.pi * t) * (1 - t), // the glass's swing
        1 + 0.2 * _arc(t, 0.06, 0.64), // the lens's size
        math.min(1, 1.6 * _arc(t, 0.1, 0.92)), // how bright the glint is
        round * 2 * math.pi, // and how far round it has run
      ];
  }
}

class TabIconPainter extends CustomPainter {
  const TabIconPainter({required this.motion, required this.open, required this.move, required this.color});

  final TabMotion motion;
  final double open, move;
  final Color color;

  @override
  bool shouldRepaint(TabIconPainter old) =>
      old.motion != motion || old.open != open || old.move != move || old.color != color;

  Paint get _line => Paint()
    ..color = color
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;

  Paint _fill([double alpha = 1]) => Paint()..color = color.withValues(alpha: color.a * alpha);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / TabIcon.size, size.height / TabIcon.size);
    final pose = tabIconPose(motion, move);
    switch (motion) {
      case TabMotion.hop:
        _home(canvas, pose);
      case TabMotion.twinkle:
        _sparkles(canvas, pose);
      case TabMotion.sway:
        _library(canvas, pose);
      case TabMotion.orbit:
        _search(canvas, pose);
    }
    canvas.restore();
  }

  /// Turns and sizes what [draw] draws about [about].
  void _about(
    Canvas canvas,
    Offset about, {
    double turn = 0,
    double sx = 1,
    double sy = 1,
    required VoidCallback draw,
  }) {
    canvas.save();
    canvas.translate(about.dx, about.dy);
    if (turn != 0) canvas.rotate(turn);
    if (sx != 1 || sy != 1) canvas.scale(sx, sy);
    canvas.translate(-about.dx, -about.dy);
    draw();
    canvas.restore();
  }

  // The house: walls with a doorway, and a roof that is a part of its own.
  void _home(Canvas canvas, List<double> pose) {
    final jump = pose[0], squash = pose[1], flight = pose[2], tilt = pose[3], door = pose[4];
    const floor = 19.0, left = 6.0, right = 18.0, eaves = 9.6;
    final lintel = floor - 5.2 * door;
    // the walls give about the ground they stand on
    canvas.save();
    canvas.translate(0, jump);
    _about(
      canvas,
      const Offset(12, floor + 1),
      sx: 1 + squash * 0.7,
      sy: 1 - squash,
      draw: () {
        final walls = Path()
          ..moveTo(left, eaves)
          ..lineTo(left, floor)
          ..lineTo(9.75, floor)
          ..lineTo(9.75, lintel)
          ..lineTo(14.25, lintel)
          ..lineTo(14.25, floor)
          ..lineTo(right, floor)
          ..lineTo(right, eaves);
        if (open > 0) {
          // coloured in: the same shape closed under the roof, the doorway left empty
          final inside = Path.from(walls)
            ..lineTo(12, 4.5)
            ..close();
          canvas.drawPath(inside, _fill(open));
        }
        canvas.drawPath(walls, _line);
      },
    );
    canvas.restore();
    canvas.save();
    canvas.translate(0, flight);
    _about(
      canvas,
      const Offset(12, 8),
      turn: tilt,
      draw: () => canvas.drawPath(
        Path()
          ..moveTo(3.3, 11.3)
          ..lineTo(12, 3.9)
          ..lineTo(20.7, 11.3),
        _line,
      ),
    );
    canvas.restore();
  }

  /// A four-pointed star about [c]: points [r] out, waists [w] out along the diagonals.
  static Path _star(Offset c, double r, double w) => Path()
    ..moveTo(c.dx, c.dy - r)
    ..lineTo(c.dx + w, c.dy - w)
    ..lineTo(c.dx + r, c.dy)
    ..lineTo(c.dx + w, c.dy + w)
    ..lineTo(c.dx, c.dy + r)
    ..lineTo(c.dx - w, c.dy + w)
    ..lineTo(c.dx - r, c.dy)
    ..lineTo(c.dx - w, c.dy - w)
    ..close();

  // The sparkles: a big star (hollow until its tab is open) and two small ones.
  void _sparkles(Canvas canvas, List<double> pose) {
    const big = Offset(9, 12), upper = Offset(19, 5), lower = Offset(19, 19);
    _about(
      canvas,
      big,
      turn: pose[0],
      sx: pose[1],
      sy: pose[1],
      draw: () {
        final star = _star(big, 8, 2.5);
        // the hollow closes as the star is coloured in
        final hollow = 1 - open;
        canvas.drawPath(
          hollow <= 0.02 ? star : Path.combine(PathOperation.difference, star, _star(big, 3.2 * hollow, 1.0 * hollow)),
          _fill(),
        );
      },
    );
    for (final (at, i) in [(upper, 2), (lower, 4)]) {
      if (pose[i] <= 0.01) continue;
      _about(
        canvas,
        at,
        turn: pose[i + 1],
        sx: pose[i],
        sy: pose[i],
        draw: () => canvas.drawPath(_star(at, 4, 1.25), _fill()),
      );
    }
    // the tiny ones, in the two corners the others leave free
    for (final (at, i) in [(const Offset(2.6, 3.6), 6), (const Offset(13.4, 21.6), 7)]) {
      if (pose[i] <= 0.01) continue;
      canvas.drawPath(_star(at, 2.6 * pose[i], 0.8 * pose[i]), _fill(math.min(1, 1.5 * pose[i])));
    }
  }

  // The library: a record sleeve with a note on it, the record inside it, and another sleeve behind.
  void _library(Canvas canvas, List<double> pose) {
    final jump = pose[0], lean = pose[1], apart = pose[2], out = pose[3], spin = pose[4];
    // the sleeve behind shows as an L below and to the left; it slides further out
    canvas.save();
    canvas.translate(-1.5 * apart, 1.5 * apart);
    canvas.drawPath(
      Path()
        ..moveTo(3, 6.6)
        ..lineTo(3, 19.6)
        ..quadraticBezierTo(3, 21, 4.4, 21)
        ..lineTo(17.4, 21),
      _line,
    );
    canvas.restore();
    final sleeve = RRect.fromLTRBR(7, 3, 21, 17, const Radius.circular(1.6));
    // the record: only what has slid out of the sleeve shows
    if (out > 0.01) {
      final disc = const Offset(14, 10) + const Offset(8.6, -1.8) * out;
      canvas.save();
      canvas.clipPath(
        Path.combine(
          PathOperation.difference,
          Path()..addRect(const Rect.fromLTRB(-12, -12, 36, 36)),
          Path()..addRRect(sleeve.inflate(1)),
        ),
      );
      canvas.drawCircle(disc, 5.4, _fill(0.28 * open));
      canvas.drawCircle(disc, 5.4, _line..strokeWidth = 1.6);
      canvas.drawCircle(disc, 1.1, _fill());
      // a groove, so that its turning shows
      canvas.drawArc(Rect.fromCircle(center: disc, radius: 3.2), spin, math.pi * 0.6, false, _line..strokeWidth = 1);
      canvas.restore();
    }
    // the note: a head, a stem and a flag, leaning about its head
    final note = Path()
      ..addOval(Rect.fromCircle(center: const Offset(12.5, 12.5), radius: 2.5))
      ..addRect(const Rect.fromLTRB(14, 5, 15, 12.5))
      ..addRRect(RRect.fromLTRBR(14, 5, 18, 7, const Radius.circular(0.4)));
    final m = Matrix4.identity()
      ..translate(12.5, 12.5 + jump)
      ..rotateZ(lean)
      ..translate(-12.5, -12.5);
    final placed = note.transform(m.storage);
    if (open > 0) {
      // coloured in: the sleeve filled, the note cut out of it
      final inside = Path.combine(PathOperation.difference, Path()..addRRect(sleeve), placed);
      canvas.drawPath(inside, _fill(open));
    }
    canvas.drawRRect(sleeve, _line);
    if (open < 1) canvas.drawPath(placed, _fill(1 - open));
  }

  // The magnifying glass: a lens (tinted when its tab is open), a handle, and a glint that shows only as it runs.
  void _search(Canvas canvas, List<double> pose) {
    final lean = pose[0], swell = pose[1], glint = pose[2], round = pose[3];
    const lens = Offset(9.5, 9.5), grip = Offset(19.6, 19.6);
    final r = 5.5 * swell;
    _about(
      canvas,
      grip,
      turn: lean,
      draw: () {
        if (open > 0) canvas.drawCircle(lens, r, _fill(0.3 * open));
        canvas.drawCircle(lens, r, _line);
        final rim = lens + Offset.fromDirection(math.pi / 4, r + 0.4);
        canvas.drawLine(rim, grip, _line..strokeWidth = 2 + 0.5 * open);
        if (glint > 0.01) {
          canvas.drawArc(
            Rect.fromCircle(center: lens, radius: r * 0.56),
            -math.pi * 0.85 + round,
            math.pi * 0.42,
            false,
            _line
              ..strokeWidth = 1.5
              ..color = color.withValues(alpha: color.a * glint),
          );
        }
      },
    );
  }
}
