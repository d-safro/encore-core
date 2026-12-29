// Importing a playlist's file, on its page: with a pretend file chooser and a pretend server that can lose its
// connection. A song that couldn't be asked about isn't "not found", and a playlist that was made isn't made again.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/ui/screens/import_playlist.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_server.dart';

base class _File extends PlatformFile {
  _File(this.name, this.text);
  @override
  final String name;
  final String text;
  @override
  Uri get uri => Uri.parse('memory:$name');
  @override
  Future<Uint8List> readAsBytes() async => utf8.encode(text);
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Picker extends FilePickerPlatform {
  _Picker(this.file);
  final PlatformFile file;
  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => [file];
}

class _NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

class _NoDb implements LibraryDb {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// The server: its playlists, and what's wrong with it now ([broken] says it for each call and its question or name).
late FakePlaylists store;
late bool Function(String method, String what) broken;
final asked = <String>[];

/// Finds every "Song 7" as yours, and every "New 7" as one to get.
http.Client _server() => MockClient((req) async {
  final m = req.url.pathSegments.last;
  final all = req.method == 'POST' ? Uri(query: req.body).queryParametersAll : req.url.queryParametersAll;
  final what = all['query']?.first ?? all['name']?.first ?? all['songIdToAdd']?.last ?? '';
  if (m == 'search3') asked.add(what);
  if (broken(m, what)) throw const SocketException('Network is unreachable');
  final Map<String, dynamic> body;
  if (m == 'search3') {
    final hit = RegExp(r'(Song|New) (\d+)').firstMatch(what);
    body = {
      'searchResult3': {
        'song': [
          if (hit != null) {'id': '${hit[1] == 'New' ? 'dz-t-' : 's'}${hit[2]}', 'title': hit[0], 'artist': 'Band'},
        ],
      },
    };
  } else {
    body = store.answer(m, all) ?? {};
  }
  return http.Response.bytes(utf8.encode(jsonEncode({'subsonic-response': {'status': 'ok', ...body}})), 200);
});

Future<void> _wait(WidgetTester t, [int seconds = 2]) async {
  for (var i = 0; i < seconds * 10; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _open(WidgetTester t, String name, String text) async {
  t.view.physicalSize = const Size(900, 2600);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  FilePickerPlatform.instance = _Picker(_File(name, text));
  final client = SubsonicClient(const Credentials('https://music.example.test', 'demo', 'demo'), httpClient: _server());
  final router = GoRouter(
    routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => const Scaffold(body: Text('Library')),
        routes: [GoRoute(path: 'import', builder: (_, _) => const ImportPlaylistScreen())],
      ),
    ],
    initialLocation: '/import',
  );
  await t.pumpWidget(
    ProviderScope(
      overrides: [
        clientProvider.overrideWithValue(client),
        repoProvider.overrideWithValue(Repo(client, _NoDb(), false, const Settings())),
        offlineProvider.overrideWithValue(false),
        downloadsProvider.overrideWith(_NoDownloads.new),
      ],
      child: MaterialApp.router(routerConfig: router),
    ),
  );
  await _wait(t);
  await t.tap(find.text('Choose the file'));
  await _wait(t, 1);
}

String _csv(String word, int n) => 'Title,Artist\n${[for (var i = 1; i <= n; i++) '$word $i,Band'].join('\n')}\n';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    store = FakePlaylists();
    broken = (_, _) => false;
    asked.clear();
  });

  testWidgets('no connection for a moment: the songs are asked about again', (t) async {
    await _open(t, 'Trip.csv', _csv('Song', 6));
    var n = 0;
    broken = (m, _) => m == 'search3' && ++n == 3;
    await t.tap(find.text('Find them on my server'));
    await _wait(t, 10);
    expect(find.text('6 in your library · 0 to get · 0 not found'), findsOneWidget);
  });

  testWidgets('no connection for long: said so, and Try again asks only about the rest', (t) async {
    await _open(t, 'Trip.csv', _csv('Song', 6));
    broken = (m, q) => m == 'search3' && asked.length > 2;
    await t.tap(find.text('Find them on my server'));
    await _wait(t, 20);
    expect(find.text('2 in your library · 0 to get · 0 not found · 4 not looked up yet'), findsOneWidget);
    expect(find.textContaining("Couldn't look up every song"), findsOneWidget);
    broken = (_, _) => false;
    asked.clear();
    await t.tap(find.text('Look up the rest'));
    await _wait(t);
    expect(asked, ['Band Song 3', 'Band Song 4', 'Band Song 5', 'Band Song 6']);
    expect(find.text('6 in your library · 0 to get · 0 not found'), findsOneWidget);
    expect(find.textContaining("Couldn't look up every song"), findsNothing);
    expect(find.text('Look up the rest'), findsNothing);
    await t.tap(find.text('Make the playlists'));
    await _wait(t);
    expect(store.lists.values.single.songs, ['s1', 's2', 's3', 's4', 's5', 's6']);
  });

  testWidgets('making stops half way: the next try makes only the others', (t) async {
    await _open(t, 'Playlist1.json', jsonEncode({
      'playlists': [
        for (var i = 1; i <= 3; i++)
          {'name': 'List $i', 'items': [{'track': {'trackName': 'Song $i', 'artistName': 'Band'}}]},
      ],
    }));
    for (var i = 1; i <= 3; i++) {
      await t.tap(find.text('List $i').first);
    }
    await t.pump();
    await t.tap(find.text('Find them on my server'));
    await _wait(t);
    broken = (m, name) => m == 'createPlaylist' && name == 'List 2';
    await t.tap(find.text('Make the playlists'));
    await _wait(t);
    expect(store.writes, ['create List 1']);
    expect(find.text('Made'), findsOneWidget);
    broken = (_, _) => false;
    await _wait(t, 6);
    await t.tap(find.text('Make the playlists'));
    await _wait(t);
    expect(store.writes, ['create List 1', 'create List 2', 'create List 3']);
    expect(find.text('Library'), findsOneWidget, reason: 'done: back where you were');
  });

  testWidgets('hundreds of songs to get are asked for a part at a time, and a try again goes on from there', (t) async {
    await _open(t, 'Big.csv', '${_csv('Song', 2)}${[for (var i = 1; i <= 100; i++) 'New $i,Band'].join('\n')}');
    await t.tap(find.text('Find them on my server'));
    await _wait(t, 15);
    expect(find.text('2 in your library · 100 to get · 0 not found'), findsOneWidget);
    // the second part gets no answer
    broken = (m, last) => m == 'updatePlaylist' && last == 'dz-t-80';
    await t.tap(find.text('Make the playlists'));
    await _wait(t);
    broken = (_, _) => false;
    await _wait(t, 6);
    await t.tap(find.text('Make the playlists'));
    await _wait(t);
    final p = store.lists.values.single;
    expect(p.songs, ['s1', 's2']);
    expect(p.pending, [for (var i = 1; i <= 100; i++) 'dz-t-$i']);
    expect(store.writes.where((w) => w.startsWith('request')), hasLength(100));
  });
}
