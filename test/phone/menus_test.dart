// The phone's menus and panels (bottom sheets), opened from the real screens: nothing overflows or throws.
// Run as the phone (see test/support/phone_rig.dart); ENCORE_SHOTS=<folder> keeps a picture of each.
import 'dart:ui' show Size;

import 'package:encore_core/ui/widgets.dart' show AlbumCard;
import 'package:flutter_test/flutter_test.dart';

import '../support/phone_rig.dart';

/// (name, the page it opens from, the tooltip of the button that opens it: none means "hold the first album")
const _menus = [
  ('song-menu', '/liked', 'More'),
  ('album-menu', '/library?tab=2', ''),
  ('player-menu', '/player', 'More'),
  ('player-lyrics', '/player', 'Lyrics'),
  ('player-sleep', '/player', 'Sleep timer'),
  ('player-ensemble', '/player', 'Ensemble · Listen together'),
];

void main() {
  setUpAll(setUpPhoneRig);

  for (final (what, size, scale) in [
    ('dark', phoneSize, 1.0),
    ('narrow', const Size(360, 740), 1.0),
    ('small', const Size(320, 568), 1.3),
  ]) {
    for (final (name, path, button) in _menus) {
      testWidgets('$name ($what)', (t) async {
        if (!asPhone) return;
        await pumpPhone(t, path, size: size, textScale: scale);
        if (button.isEmpty) {
          await t.longPress(find.byType(AlbumCard).first);
        } else {
          await t.tap(find.byTooltip(button).first);
        }
        await settle(t);
        await shot(t, '$what/$name');
      });
    }
  }
}
