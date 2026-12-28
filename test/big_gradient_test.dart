// A gradient over a big area is drawn small and stretched to its space: drawn at its own size, renderers that count
// in half-precision numbers cut it off part-way, and a header's picture ended in a hard edge.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:encore_core/ui/widgets.dart';

void main() {
  const fade = LinearGradient(colors: [Colors.red, Colors.blue]);
  final drawn = find.byWidgetPredicate((w) => w is DecoratedBox && (w.decoration as BoxDecoration).gradient == fade);

  for (final size in const [Size(1400, 900), Size(360, 60)]) {
    testWidgets('fills ${size.width.round()} x ${size.height.round()}, drawn small', (t) async {
      await t.binding.setSurfaceSize(const Size(1600, 1000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
        Center(child: SizedBox.fromSize(size: size, child: const BigGradient(fade))),
      );
      expect(t.getSize(find.byType(BigGradient)), size);
      expect(t.getSize(drawn).longestSide, lessThan(256)); // what a half-precision renderer still counts right
      // on screen it covers the whole space, its soft edges just outside it
      final on = t.getRect(find.byType(BigGradient));
      final box = t.renderObject<RenderBox>(drawn);
      final shown = Rect.fromPoints(box.localToGlobal(Offset.zero), box.localToGlobal(box.size.bottomRight(Offset.zero)));
      expect(shown.left, lessThan(on.left));
      expect(shown.top, lessThan(on.top));
      expect(shown.right, greaterThan(on.right));
      expect(shown.bottom, greaterThan(on.bottom));
    });
  }
}
