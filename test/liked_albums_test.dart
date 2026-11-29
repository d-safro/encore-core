// Hearting an album is like Spotify's "save album": the album is listed in the Library below your playlists,
// and its songs don't go into Liked songs (that's the server's side: a heart on the album, not on each song).
import 'dart:io';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/ui/screens/library.dart';
import 'package:encore_core/ui/state.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath((await Directory.systemTemp.createTemp('liked_albums')).path);
    libraryDb = await LibraryDb.open();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'libraryPins': '[{"kind":"album","id":"al-pinned","name":"Pinned one"}]',
    });
    prefs = await SharedPreferences.getInstance();
  });

  testWidgets('liked albums are listed below the playlists', (t) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        playlistsProvider.overrideWith((ref) => Stream.value([const Playlist(id: 'pl-1', name: 'Road trip')])),
        starredProvider.overrideWith((ref) async => const SearchResult(
              albums: [
                Album(id: 'al-1', name: 'Женский альбом', artist: 'Someone'),
                Album(id: 'al-pinned', name: 'Pinned one'),
              ],
              songs: [Song(id: 's-1', title: 'A liked song')],
            )),
      ],
      child: const MaterialApp(home: Scaffold(body: LibraryScreen())),
    ));
    await t.pump();
    await t.pump();
    expect(find.text('Albums'), findsWidgets);
    expect(find.text('Женский альбом'), findsOneWidget);
    expect(find.text('Album · Someone'), findsOneWidget);
    // after the playlists (below them in the phone's list, after them in the desktop's grid)
    final album = t.getTopLeft(find.text('Женский альбом')), list = t.getTopLeft(find.text('Road trip'));
    expect(album.dy > list.dy || (album.dy == list.dy && album.dx > list.dx), isTrue, reason: '$album vs $list');
    // a pinned album shows once, with the pins
    expect(find.text('Pinned one'), findsOneWidget);
  });
}
