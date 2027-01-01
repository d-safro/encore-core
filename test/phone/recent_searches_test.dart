// "Recent searches" keeps the songs and albums you open from search, however short the tap, and not the ones a finger
// only rested on before scrolling. Run as the phone (see test/support/phone_rig.dart).
import 'dart:async';

import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/search.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:material_ui/material_ui.dart';

import '../fake_audio.dart';
import '../support/phone_rig.dart';

Future<Finder> _search(WidgetTester t, Type what) async {
  await pumpPhone(t, '/search', size: const Size(412, 4000));
  await t.enterText(find.byType(EditableText).first, 'song');
  await settle(t);
  await settle(t);
  expect(recentSearches(), isEmpty);
  return find.descendant(of: find.byType(SearchScreen), matching: find.byType(what)).first;
}

List<String> _kept() => [for (final r in recentSearches()) r.kind];

void main() {
  setUpAll(() async {
    JustAudioPlatform.instance = FakeAudio(); // (the song that's tapped plays)
    await setUpPhoneRig();
  });

  for (final (kind, what) in [('song', SongTile), ('album', AlbumCard)]) {
    testWidgets('$kind: a quick tap is remembered', (t) async {
      final g = await t.startGesture(t.getCenter(await _search(t, what)));
      await t.pump(const Duration(milliseconds: 60));
      await g.up();
      await settle(t);
      expect(_kept(), [kind, 'query']);
      unawaited(audioHandler.stop()); // (its timers would outlive the test)
      await settle(t);
    }, skip: !asPhone);

    testWidgets('$kind: a finger resting before scrolling is not', (t) async {
      final g = await t.startGesture(t.getCenter(await _search(t, what)));
      await t.pump(const Duration(milliseconds: 150));
      for (var i = 0; i < 8; i++) {
        await g.moveBy(const Offset(0, -20));
        await t.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await settle(t);
      expect(_kept(), isEmpty);
    }, skip: !asPhone);
  }
}
