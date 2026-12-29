import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:encore_core/core/host.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Real downloads (DownloadsNotifier) from a small music server on this computer, into a folder that's deleted after.
/// [answer] is what the server does with a request; [asked] the songs it was asked for; [toGo] what the phone was told
/// ("12 songs to go").
class DownloadRig {
  static Directory? _folder;
  late Directory tmp;
  late HttpServer server;
  final asked = <String>[];
  final toGo = <int>[];
  final net = StreamController<List<ConnectivityResult>>.broadcast();
  void Function(HttpRequest r) answer = song;

  /// Sends a song: [size] bytes of [byte] (or says it's there).
  static void song(HttpRequest r, {int size = 600 * 1024, int byte = 1}) {
    if (r.uri.path.contains('ping')) {
      r.response.write('{"subsonic-response":{"status":"ok","version":"1.16.1"}}');
    } else {
      r.response.add(List.filled(size, byte));
    }
    r.response.close().ignore();
  }

  static Future<DownloadRig> start() async {
    final rig = DownloadRig();
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = null; // real HTTP (flutter_test answers 400 otherwise)
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await FileDownloader().resetUpdates();
    var fetched = 0;
    // (one folder for all the tests of a file: background_downloader looks up where files go only once)
    rig.tmp = _folder ??= Directory.systemTemp.createTempSync('downloads');
    await rig.tmp.create();
    encoreHost = _Host(rig.toGo);
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => rig.tmp.path);
    m.setMockMethodCallHandler(const MethodChannel('encore/system'), (_) async => null);
    // Android's downloader, which makes songs smaller: fetches to a file of its own, moves it into place, says so
    m.setMockMethodCallHandler(const MethodChannel('com.bbflight.background_downloader'), (call) async {
      if (call.method != 'enqueue') return null;
      final json = (call.arguments as List).first as String;
      final j = jsonDecode(json) as Map;
      unawaited(() async {
        final res = await (await HttpClient().getUrl(Uri.parse(j['url'] as String))).close();
        final got = File('${rig.tmp.path}/fetched${fetched++}');
        await res.pipe(got.openWrite());
        await got.rename('${rig.tmp.path}/${j['directory']}/${j['filename']}');
        await m.handlePlatformMessage(
          'com.bbflight.background_downloader.background',
          const StandardMethodCodec().encodeMethodCall(MethodCall('statusUpdate', [json, TaskStatus.complete.index])),
          (_) {},
        );
      }());
      return true;
    });
    await databaseFactory.setDatabasesPath(rig.tmp.path);
    libraryDb = await LibraryDb.open(file: 'a.db');
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    rig.server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    rig.server.listen((r) {
      if (r.uri.path.contains('stream')) rig.asked.add(r.uri.queryParameters['id'] ?? '');
      rig.answer(r);
    });
    return rig;
  }

  Future<void> stop() async {
    encoreHost = const EncoreHost();
    await server.close(force: true);
    await libraryDb.close();
    await tmp.delete(recursive: true);
  }

  String get base => 'http://127.0.0.1:${server.port}';

  /// The app, signed in to the server and on Wi-Fi (or [on]; [net] changes it).
  Future<ProviderContainer> app({ConnectivityResult on = ConnectivityResult.wifi}) async {
    final c = ProviderContainer(
      overrides: [
        clientProvider.overrideWithValue(SubsonicClient(const Credentials('http://127.0.0.1', 'me', 'pw'), via: base)),
        offlineProvider.overrideWith((ref) => ref.watch(settingsProvider.select((s) => s.offlineMode))),
        connectivityProvider.overrideWith((ref) async* {
          yield [on];
          yield* net.stream;
        }),
      ],
    );
    c.listen(connectivityProvider, (_, _) {});
    await c.read(connectivityProvider.future);
    c.listen(downloadsProvider, (_, _) {});
    await c.read(downloadsProvider.notifier).loaded;
    addTearDown(c.dispose);
    return c;
  }

  /// The queue as it's saved for the next start.
  List<String> get savedQueue => [
    for (final j in jsonDecode(prefs.getString('downloadQueue') ?? '[]') as List) '${((j as Map)['song'] as Map)['id']}',
  ];

  /// Waits for [f], at most [seconds].
  static Future<bool> until(bool Function() f, {int seconds = 15}) async {
    for (var i = 0; i < seconds * 50 && !f(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return f();
  }

  /// [n] different songs, q0, q1...
  static List<Song> songs(int n, {String id = 'q'}) => [
    for (var i = 0; i < n; i++) Song(id: '$id$i', title: 'Song $id$i', artist: 'A', duration: 30, suffix: 'mp3'),
  ];
}

class _Host extends EncoreHost {
  const _Host(this.toGo);
  final List<int> toGo;
  @override
  void downloading(int count) => toGo.add(count);
}
