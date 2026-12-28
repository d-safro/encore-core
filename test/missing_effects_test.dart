// A computer whose music player comes without some sound effects: their controls are greyed out and say why.
import 'package:encore_core/core/host.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/playback/sound.dart';
import 'package:encore_core/ui/screens/player.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Sound extends NoDesktopSound {
  const _Sound(this.missing);
  final bool missing;
  @override
  String? effectMissing(String effect) => missing ? 'No $effect here' : null;
}

class _Host extends EncoreHost {
  const _Host(this.missing);
  final bool missing;
  @override
  DesktopSound get sound => _Sound(missing);
}

void main() {
  for (final missing in [true, false]) {
    testWidgets('the sound panel, effects ${missing ? 'missing' : 'there'}', (t) async {
      t.view.physicalSize = const Size(1000, 1600);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      SharedPreferences.setMockInitialValues({'settings': '{"skipSilence":true}'});
      prefs = await SharedPreferences.getInstance();
      final before = encoreHost;
      encoreHost = _Host(missing);
      addTearDown(() => encoreHost = before);
      await t.pumpWidget(ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) =>
                  TextButton(onPressed: () => showSoundPanel(context, ref), child: const Text('Sound settings here')),
            ),
          ),
        ),
      ));
      await t.tap(find.text('Sound settings here'));
      await t.pumpAndSettle();
      final silence = t.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, 'Skip silence'));
      expect(silence.onChanged, missing ? isNull : isNotNull);
      expect(silence.value, !missing); // what doesn't happen doesn't look on
      // volume, speed, pitch: only the pitch can't be moved
      final sliders = t.widgetList<Slider>(find.byType(Slider)).toList();
      expect([for (final s in sliders) s.onChanged == null], [false, false, missing]);
      expect(find.text('No pitch here'), missing ? findsOneWidget : findsNothing);
      expect(find.text('No skipSilence here'), missing ? findsOneWidget : findsNothing);
    });
  }
}
