// Settings › Server › "Resync with the server": pressing it resyncs; what that would take off the device is asked
// about first, with how many songs and why; Cancel keeps them; a resync that couldn't run says so.
import 'package:encore_core/core/appearance.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/resync.dart';
import 'package:encore_core/ui/screens/settings.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _NoSync extends SyncNotifier {
  @override
  SyncState build() => const SyncState();
}

/// A resync that finds what it's told to, and counts what it was asked to do.
class FakeResync extends ResyncNotifier {
  static ResyncReport? finds;
  static int runs = 0, removals = 0;

  @override
  ResyncState build() => const ResyncState();

  @override
  Future<ResyncReport?> run() async {
    runs++;
    state = finds == null
        ? const ResyncState(error: "Couldn't resync, so nothing was changed: The server is busy")
        : ResyncState(report: finds);
    return finds;
  }

  @override
  Future<int> removeExtras() async {
    removals++;
    final n = state.report!.extras;
    state = const ResyncState(report: ResyncReport(songs: 3, albums: 2, playlists: 2));
    return n;
  }
}

Widget _app() => ProviderScope(
  overrides: [syncProvider.overrideWith(_NoSync.new), resyncProvider.overrideWith(FakeResync.new)],
  child: MaterialApp(
    theme: ThemeData(extensions: [AppLook.from(const Settings())]),
    home: const Scaffold(body: ResyncTile()),
  ),
);

void main() {
  setUp(() {
    FakeResync.runs = FakeResync.removals = 0;
    FakeResync.finds = const ResyncReport(songs: 3, albums: 2, playlists: 2);
  });

  testWidgets('everything matched: it says so, and asks nothing', (tester) async {
    await tester.pumpWidget(_app());
    expect(find.textContaining('exactly as the server has them'), findsOneWidget);
    await tester.tap(find.text('Resync'));
    await tester.pumpAndSettle();
    expect(FakeResync.runs, 1);
    expect(find.text('Matches the server: 3 songs, 2 albums, 2 playlists'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('songs the server no longer has: asked first, with how many and why; Cancel keeps them', (tester) async {
    FakeResync.finds = const ResyncReport(
      songs: 3,
      albums: 2,
      playlists: 2,
      gone: [Song(id: 'a', title: 'A', artist: 'Abba'), Song(id: 'b', title: 'B')],
      left: [Song(id: 'c', title: 'C')],
    );
    await tester.pumpWidget(_app());
    await tester.tap(find.text('Resync'));
    await tester.pumpAndSettle();
    expect(find.text('Remove 3 songs from the computer?'), findsOneWidget);
    expect(find.textContaining("2 songs downloaded here aren't on the server any more"), findsOneWidget);
    expect(find.textContaining('1 song is no longer in a playlist or album you keep downloaded'), findsOneWidget);
    expect(find.textContaining('• A · Abba\n• B'), findsOneWidget); // by name, so it's plain which songs
    expect(find.textContaining('• C'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(FakeResync.removals, 0);
    expect(find.textContaining('3 leftover songs kept on the computer'), findsOneWidget);

    await tester.tap(find.text('Resync'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(FakeResync.removals, 1);
    expect(find.text('Removed 3 songs from the computer'), findsOneWidget);
    expect(find.text('Matches the server: 3 songs, 2 albums, 2 playlists'), findsOneWidget);
  });

  testWidgets("a resync that couldn't run says why, and that nothing was changed", (tester) async {
    FakeResync.finds = null;
    await tester.pumpWidget(_app());
    await tester.tap(find.text('Resync'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't resync, so nothing was changed: The server is busy"), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
  });
}
