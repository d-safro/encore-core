// The queue screen: the songs you added yourself (Add to queue, Play next) under "Next in queue", with a way to
// clear just them, and the rest of what's playing under "Next from …", like Spotify's queue. Run as the phone (see
// test/support/phone_rig.dart); ENCORE_SHOTS=<folder> keeps a picture of it.
import 'package:encore_core/playback/handler.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/phone_rig.dart';

void main() {
  setUpAll(setUpPhoneRig);

  testWidgets('songs you added: under Next in queue, then the rest under Next from the album', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/queue', queued: {'s1-1', 's2-2'}, playContext: const PlayContext.album('al0', 'Night Drive'));
    expect(find.text('Next in queue'), findsOneWidget);
    expect(find.byTooltip('Take out the songs you added'), findsOneWidget);
    expect(find.text('Next from Night Drive'), findsOneWidget);
    // the headings sit where they belong: Next in queue over the 2nd song, Next from over the 4th
    final top = t.getTopLeft(find.text('Next in queue')).dy;
    final from = t.getTopLeft(find.text('Next from Night Drive')).dy;
    expect(top, lessThan(from));
    await shot(t, 'queue/next-in-queue');
  });

  testWidgets('nothing added: no Next in queue, no Next from', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/queue');
    expect(find.text('Next in queue'), findsNothing);
    expect(find.textContaining('Next from'), findsNothing);
  });
}
