import 'package:encore_core/core/platform.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  tearDown(() => debugCapabilities = null);

  test('a phone or a computer can do everything; a browser keeps, casts and installs nothing', () {
    expect(can.downloads && can.casting && can.localFiles && can.homeAddress && can.updates, isTrue);
    debugCapabilities = Capabilities.browser;
    expect(can.downloads || can.casting || can.localFiles || can.homeAddress || can.updates, isFalse);
  });

  testWidgets("where nothing can be kept, an album's download button isn't drawn", (t) async {
    debugCapabilities = Capabilities.browser;
    await t.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(body: DownloadToggle(pinKey: 'album:al1', songs: () async => const [])),
        ),
      ),
    );
    expect(find.byType(IconButton), findsNothing);
    expect(find.byTooltip('Download'), findsNothing);
  });
}
