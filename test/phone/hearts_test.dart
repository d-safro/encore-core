// The heart in the bar at the bottom and in the full player says what the song's row says, and pressing it does what
// it shows (see also test/hearts_in_player_test.dart). Run as the phone (see test/support/phone_rig.dart).
import 'package:encore_core/data/library.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/player.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/phone_rig.dart';

class _Hearts extends HeartsNotifier {
  @override
  Map<String, bool> build() => const {'s0-0': false}; // the playing song: liked when it came into the queue, not any more
}

void main() {
  setUpAll(setUpPhoneRig);

  testWidgets('a heart changed since shows as it is now in both players', (t) async {
    if (!asPhone) return;
    final router = await pumpPhone(t, '/home', overrides: [heartsProvider.overrideWith(_Hearts.new)]);
    expect((audioHandler.currentSong?.id, audioHandler.currentSong?.starred), ('s0-0', true));
    expect(find.descendant(of: find.byType(MiniPlayer), matching: find.byTooltip('Like')), findsOneWidget);
    router.push('/player');
    await settle(t);
    expect(find.descendant(of: find.byType(PlayerScreen), matching: find.byTooltip('Like')), findsOneWidget);
  });
}
