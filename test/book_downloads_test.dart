import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/audiobooks.dart';
import 'package:encore_core/data/book_downloads.dart';
import 'package:encore_core/data/library.dart' show connectivityProvider;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The app, on Wi-Fi.
ProviderContainer app() => ProviderContainer(overrides: [connectivityProvider.overrideWith((ref) => Stream.value([ConnectivityResult.wifi]))]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null; // real HTTP to the little file server below (flutter_test answers 400 otherwise)
  late Directory tmp;
  late HttpServer files;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    tmp = await Directory.systemTemp.createTemp('books');
    BookDownloadsNotifier.dir = (id) async => Directory('${tmp.path}/$id');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('encore/system'), (_) async => true);
    files = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    files.listen((req) async {
      req.response.add(List.filled(req.uri.path.endsWith('1') ? 3000 : 2000, 7));
      await req.response.close();
    });
  });

  tearDown(() async {
    await files.close(force: true);
    await tmp.delete(recursive: true);
  });

  AbsClient mockAbs({double at = 0}) => AbsClient(const AbsAccount('http://abs', 'tok'), client: MockClient((req) async {
    final body = switch (req.url.path) {
      '/api/items/b1/play' => {
          'id': 's1',
          'currentTime': at,
          'audioTracks': [
            {'startOffset': 0, 'duration': 600, 'contentUrl': 'x', 'mimeType': 'audio/mpeg'},
            {'startOffset': 600, 'duration': 900, 'contentUrl': 'y', 'mimeType': 'audio/mpeg'},
          ],
        },
      '/api/items/b1' => {'id': 'b1', 'media': {'duration': 1500, 'metadata': {'title': 'Dune'}, 'chapters': [{'start': 0, 'end': 1500, 'title': 'One'}]}},
      _ => <String, Object>{},
    };
    return http.Response(jsonEncode(body), 200);
  }));

  test('downloads every file, then plays from the phone', () async {
    const a = AbsAccount('http://abs', 'tok');
    final c = app();
    addTearDown(c.dispose);
    // the play session's addresses point at the little file server
    final abs = mockAbs();
    final real = abs.play;
    final n = c.read(bookDownloadsProvider.notifier);
    await n.download(a, const Book(id: 'b1', title: 'Dune', duration: 1500), client: _Rewrite(abs, 'http://127.0.0.1:${files.port}', real));
    final kept = c.read(bookDownloadsProvider).kept['b1']!;
    expect(kept.tracks.length, 2);
    expect(await File(kept.tracks[1].url).length(), 3000);
    expect(kept.book.chapters.single.title, 'One');
    expect(c.read(bookDownloadsProvider).progress, isEmpty);
    // kept across restarts
    final again = app();
    addTearDown(again.dispose);
    expect(again.read(bookDownloadsProvider).kept['b1']!.tracks[0].start, 0);
    // offline (no account): plays the files on the phone
    List<String>? played;
    await listen(null, kept.book, local: kept.tracks, at: 700, play: (songs, i, pos) async {
      played = songs.map((s) => audiobookUrl(s.id)!).toList();
      expect((i, pos), (1, const Duration(seconds: 100)));
    });
    expect(played!.every((u) => u.startsWith('file://')), isTrue);
    await n.remove('b1');
    expect(c.read(bookDownloadsProvider).kept, isEmpty);
    expect(await Directory('${tmp.path}/b1').exists(), isFalse);
  });

  test('a stopped download keeps nothing', () async {
    final c = app();
    addTearDown(c.dispose);
    final n = c.read(bookDownloadsProvider.notifier);
    final abs = mockAbs();
    n.cancel('b1');
    final f = n.download(const AbsAccount('http://abs', 'tok'), const Book(id: 'b1', title: 'Dune'),
        client: _Rewrite(abs, 'http://127.0.0.1:${files.port}', abs.play));
    n.cancel('b1');
    await f;
    expect(c.read(bookDownloadsProvider).kept, isEmpty);
    expect(c.read(bookDownloadsProvider).failed, isEmpty);
  });

  test('a book that stopped part-way carries on with the file it was at', () async {
    const size = 200000;
    final sent = <int, int>{}; // file -> bytes asked for
    var breaks = true;
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => s.close(force: true));
    s.listen((req) async {
      final i = int.parse(req.uri.path.substring(5));
      final from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(req.headers.value('range') ?? '')?.group(1) ?? '0');
      sent[i] = (sent[i] ?? 0) + size - from;
      if (i == 1 && breaks) {
        req.response.contentLength = size;
        final socket = await req.response.detachSocket();
        socket.add(List.filled(100000, i));
        await socket.flush();
        return socket.destroy();
      }
      if (from > 0) {
        req.response.statusCode = 206;
        req.response.headers.set('content-range', 'bytes $from-${size - 1}/$size');
      }
      req.response.contentLength = size - from;
      req.response.add(List.filled(size - from, i));
      await req.response.close();
    });
    final c = app();
    addTearDown(c.dispose);
    final n = c.read(bookDownloadsProvider.notifier);
    final abs = mockAbs();
    Future<void> download() => n.download(const AbsAccount('http://abs', 'tok'), const Book(id: 'b1', title: 'Dune', duration: 1500),
        client: _Rewrite(abs, 'http://127.0.0.1:${s.port}', abs.play));
    await download();
    expect(c.read(bookDownloadsProvider).failed, contains('b1'));
    sent.clear();
    breaks = false;
    await download();
    // (the last 64 KB of what's here are asked for again, to compare)
    expect(sent, {0: 65536, 1: 100000 + 65536});
    final kept = c.read(bookDownloadsProvider).kept['b1']!;
    for (final (i, t) in kept.tracks.indexed) {
      expect(await File(t.url).readAsBytes(), List.filled(size, i));
    }
  });

  test('on mobile data a book waits for Wi-Fi, and carries on there where it was', () async {
    const size = 400000;
    final asked = <String?>[];
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => s.close(force: true));
    s.listen((req) async {
      final range = req.headers.value('range');
      asked.add('${req.uri.path} ${range ?? ''}'.trim());
      final from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range ?? '')?.group(1) ?? '0');
      if (from > 0) {
        req.response.statusCode = 206;
        req.response.headers.set('content-range', 'bytes $from-${size - 1}/$size');
      }
      req.response.contentLength = size - from;
      req.response.bufferOutput = false;
      try {
        for (var i = from; i < size; i += 20000) {
          req.response.add(List.filled(size - i < 20000 ? size - i : 20000, 7));
          await req.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        await req.response.close();
      } catch (_) {}
    });
    final net = StreamController<List<ConnectivityResult>>();
    final c = ProviderContainer(overrides: [connectivityProvider.overrideWith((ref) => net.stream)]);
    addTearDown(c.dispose);
    final n = c.read(bookDownloadsProvider.notifier);
    net.add([ConnectivityResult.mobile]);
    Future<void> download() => n.download(const AbsAccount('http://abs', 'tok'), const Book(id: 'b1', title: 'Dune', duration: 1500),
        client: _Rewrite(mockAbs(), 'http://127.0.0.1:${s.port}', mockAbs().play));
    Future<void> settle([int ms = 300]) => Future.delayed(Duration(milliseconds: ms));

    final first = download();
    await settle();
    expect(asked, isEmpty);
    expect(c.read(bookDownloadsProvider).progress, {'b1': 0});
    n.cancel('b1'); // called off while it waits
    await first;
    expect(c.read(bookDownloadsProvider).progress, isEmpty);

    final done = download();
    await settle();
    net.add([ConnectivityResult.wifi]);
    await settle(200);
    expect(asked, ['/file0']);
    net.add([ConnectivityResult.mobile]); // out of the house
    await settle();
    final had = await File('${tmp.path}/b1/000.mp3.part').length();
    await settle();
    expect(await File('${tmp.path}/b1/000.mp3.part').length(), had);
    expect(asked, hasLength(1));
    net.add([ConnectivityResult.wifi]);
    await done;
    expect(c.read(bookDownloadsProvider).kept, contains('b1'));
    expect(asked.last, '/file1');
    expect(await File('${tmp.path}/b1/000.mp3').length(), size);
    if (had > 65536) expect(asked[1], '/file0 bytes=${had - 65536}-');
  });

  test("downloading a book you're part-way through keeps your place on the server", () async {
    final c = app();
    addTearDown(c.dispose);
    final abs = mockAbs(at: 1234);
    final rw = _Rewrite(abs, 'http://127.0.0.1:${files.port}', abs.play);
    await c.read(bookDownloadsProvider.notifier).download(const AbsAccount('http://abs', 'tok'), const Book(id: 'b1', title: 'Dune', duration: 1500), client: rw);
    expect(c.read(bookDownloadsProvider).kept, contains('b1'));
    expect(rw.closed, [null]); // the session the download opened is closed without a place: nothing was played
  });

  group('Audiobookshelf 3, whose token ends in the middle of a download', () {
    late HttpServer s;
    late _Abs3 abs;
    setUp(() async {
      FlutterSecureStorage.setMockInitialValues({});
      s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      abs = _Abs3('http://127.0.0.1:${s.port}');
      s.listen(abs.serve);
    });
    tearDown(() => s.close(force: true));

    Future<BookDownloads> download() async {
      final c = app();
      addTearDown(c.dispose);
      final a = AbsAccount(abs.base, 'jwt1', user: 'dl', refresh: 'r1');
      await c.read(bookDownloadsProvider.notifier).download(a, const Book(id: 'b1', title: 'Dune', duration: 1500), client: AbsClient(a, client: abs.client));
      return c.read(bookDownloadsProvider);
    }

    test('the rest is downloaded with a new one', () async {
      final d = await download();
      expect(d.failed, isEmpty);
      expect(d.kept['b1']!.tracks, hasLength(2));
      expect(abs.asked, ['/file0 jwt1', '/file1 jwt1', '/file1 jwt2']);
      expect(abs.renewed, 1);
    });

    test('and says so when there is none', () async {
      abs.renews = false;
      final d = await download();
      expect(d.kept, isEmpty);
      expect(d.failed['b1'], contains('sign in again'));
    });
  });
}

/// Audiobookshelf 3 with [http]'s files: the token ends once the first of them is downloaded.
class _Abs3 {
  _Abs3(this.base);
  final String base;
  String token = 'jwt1';
  int renewed = 0;
  bool renews = true;
  final asked = <String>[];

  late final client = MockClient((req) async {
    final p = req.url.path;
    if (p == '/auth/refresh') {
      if (!renews) return http.Response('', 401);
      renewed++;
      token = 'jwt${renewed + 1}';
      return http.Response(jsonEncode({'user': {'accessToken': token, 'refreshToken': 'r${renewed + 1}'}}), 200);
    }
    if (req.headers['Authorization'] != 'Bearer $token') return http.Response('', 401);
    return http.Response(jsonEncode(switch (p) {
      '/api/items/b1/play' => {
          'id': 's1',
          'currentTime': 0,
          'audioTracks': [
            {'index': 1, 'startOffset': 0, 'duration': 600, 'contentUrl': '/file0', 'mimeType': 'audio/mpeg'},
            {'index': 2, 'startOffset': 600, 'duration': 900, 'contentUrl': '/file1', 'mimeType': 'audio/mpeg'},
          ],
        },
      '/api/items/b1' => {'id': 'b1', 'media': {'duration': 1500, 'metadata': {'title': 'Dune'}}},
      _ => <String, Object>{},
    }), 200);
  });

  void serve(HttpRequest req) {
    final given = req.uri.queryParameters['token'];
    asked.add('${req.uri.path} $given');
    if (given != token) {
      req.response.statusCode = 401;
    } else {
      req.response.add(List.filled(1000, 7));
      if (req.uri.path == '/file0') token = 'ended';
    }
    req.response.close();
  }
}

/// The mocked Audiobookshelf, with its file addresses on the test's file server.
class _Rewrite extends AbsClient {
  _Rewrite(AbsClient inner, this.base, this.real) : _inner = inner, super(inner.a);
  final AbsClient _inner;
  final String base;
  final Future<(String, List<BookTrack>, double)> Function(String) real;
  @override
  Future<(String, List<BookTrack>, double)> play(String id, {bool download = false}) async {
    final (s, t, at) = await real(id);
    return (s, [for (final (i, x) in t.indexed) BookTrack(x.start, x.duration, '$base/file$i', x.mime)], at);
  }

  @override
  Future<Book> book(String id) => _inner.book(id);
  final closed = <double?>[];
  @override
  Future<void> close(String session, double? at, double duration) async => closed.add(at);
}
