import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:encore_core/data/song_download.dart';
import 'package:flutter_test/flutter_test.dart';

/// A pretend Navidrome. [ranges]: answers "bytes=N-" with 206 (a song it has converted before); otherwise
/// sends the whole file every time (one it converts while it sends). [dropAfter]: the connection breaks after
/// that many bytes of the next answer (no signal, the app closed).
class FakeServer {
  FakeServer(this.body, {this.ranges = true});
  Uint8List body;
  bool ranges;
  int? dropAfter;
  int status = 200;
  final asked = <String?>[]; // the Range header of every request
  final versions = <String?>[]; // and its If-Range
  Map<String, String> headers = {}; // what it says about the file: ETag, Last-Modified
  bool honours = true; // whether it knows If-Range
  late HttpServer _server;

  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}/rest/stream');

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      asked.add(range);
      final res = req.response;
      final had = req.headers.value(HttpHeaders.ifRangeHeader);
      versions.add(had);
      headers.forEach(res.headers.set);
      if (status != 200) {
        res.statusCode = status;
        await res.close();
        return;
      }
      var start = 0;
      final m = RegExp(r'bytes=(\d+)-').firstMatch(range ?? '');
      if (ranges && m != null && !(honours && had != null && !headers.containsValue(had))) {
        start = int.parse(m.group(1)!);
        if (start >= body.length) {
          res.statusCode = 416;
          res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */${body.length}');
          await res.close();
          return;
        }
        res.statusCode = 206;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-${body.length - 1}/${body.length}');
        res.contentLength = body.length - start;
      } else if (ranges) {
        res.contentLength = body.length;
      } // else: no length, like a song being converted as it's sent
      final out = body.sublist(start);
      final drop = dropAfter;
      dropAfter = null;
      if (drop != null) {
        // send part of the answer, then cut the connection (as a lost signal does)
        final chunked = res.contentLength < 0;
        if (chunked) res.headers.set(HttpHeaders.transferEncodingHeader, 'chunked');
        final socket = await res.detachSocket();
        final bytes = out.sublist(0, drop);
        if (chunked) socket.add('${bytes.length.toRadixString(16)}\r\n'.codeUnits);
        socket.add(bytes);
        if (chunked) socket.add('\r\n'.codeUnits);
        await socket.flush();
        socket.destroy();
        return;
      }
      for (var i = 0; i < out.length; i += 8192) {
        res.add(out.sublist(i, min(i + 8192, out.length)));
      }
      await res.close();
    });
  }

  Future<void> stop() => _server.close(force: true);
}

Uint8List song(int n, {int seed = 1}) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

void main() {
  late Directory dir;
  late HttpClient http;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('encore-dl');
    http = HttpClient();
  });
  tearDown(() async {
    http.close(force: true);
    await dir.delete(recursive: true);
  });

  File dest() => File('${dir.path}/song1.opus');
  File part() => File('${dest().path}.part');

  test('downloads a whole song', () async {
    final s = FakeServer(song(300000))..ranges = false;
    await s.start();
    final f = await resumableDownload(http, s.url, dest());
    expect(await f.readAsBytes(), s.body);
    expect(await part().exists(), isFalse);
    await s.stop();
  });

  test('a broken connection keeps what arrived, and the next try asks for only the rest', () async {
    final s = FakeServer(song(300000))..dropAfter = 120000;
    await s.start();
    await expectLater(resumableDownload(http, s.url, dest()), throwsA(anything));
    expect(await part().length(), 120000);
    expect(await dest().exists(), isFalse);
    final f = await resumableDownload(http, s.url, dest());
    expect(await f.readAsBytes(), s.body);
    expect(s.asked.last, 'bytes=${120000 - 65536}-'); // and the end of what's here, to compare
    await s.stop();
  });

  test("a server that always starts from the beginning: the start is skipped, the rest appended", () async {
    final s = FakeServer(song(300000), ranges: false)..dropAfter = 100000;
    await s.start();
    await expectLater(resumableDownload(http, s.url, dest()), throwsA(anything));
    expect(await part().length(), 100000);
    var most = 0;
    final f = await resumableDownload(http, s.url, dest(), onProgress: (got, _) => most = max(most, got));
    expect(await f.readAsBytes(), s.body);
    expect(most, 300000);
    await s.stop();
  });

  test('if the song came out different, it keeps the matching start and rewrites the rest', () async {
    final s = FakeServer(song(300000), ranges: false)..dropAfter = 150000;
    await s.start();
    await expectLater(resumableDownload(http, s.url, dest()), throwsA(anything));
    final changed = Uint8List.fromList(s.body)..setRange(90000, 300000, song(210000, seed: 2));
    s.body = changed;
    final f = await resumableDownload(http, s.url, dest());
    expect(await f.readAsBytes(), changed);
    await s.stop();
  });

  test('a shorter song than what was kept: cut to size', () async {
    final s = FakeServer(song(300000), ranges: false)..dropAfter = 200000;
    await s.start();
    await expectLater(resumableDownload(http, s.url, dest()), throwsA(anything));
    s.body = s.body.sublist(0, 150000);
    final f = await resumableDownload(http, s.url, dest());
    expect(await f.readAsBytes(), s.body);
    await s.stop();
  });

  test('everything already arrived', () async {
    final s = FakeServer(song(200000));
    await s.start();
    await part().writeAsBytes(s.body);
    final f = await resumableDownload(http, s.url, dest());
    expect(await f.readAsBytes(), s.body);
    expect(s.asked, ['bytes=${200000 - 65536}-']);
    await s.stop();
  });

  test('more arrived than the server now has: it starts over', () async {
    final s = FakeServer(song(50000));
    await s.start();
    await part().writeAsBytes(song(200000, seed: 2));
    final f = await resumableDownload(http, s.url, dest());
    expect(await f.readAsBytes(), s.body);
    await s.stop();
  });

  test("the server converted the song again meanwhile: the new copy isn't joined to the old one", () async {
    // as ffmpeg makes Ogg files: the same sound, with another number on every page
    Uint8List ogg(int number) {
      final b = song(300000);
      for (var i = 14; i < b.length; i += 20000) {
        b[i] = number;
      }
      return b;
    }

    final s = FakeServer(ogg(1))..dropAfter = 170000;
    await s.start();
    await expectLater(resumableDownload(http, s.url, dest()), throwsA(anything));
    s.body = ogg(2);
    final f = await resumableDownload(http, s.url, dest());
    expect(await f.readAsBytes(), s.body);
    await s.stop();
  });

  group('which version the first part is of is sent along', () {
    File partOf() => File('${dest().path}.part-of');

    test('the same file: only the rest is sent', () async {
      final s = FakeServer(song(300000))
        ..headers = {'etag': '"a"'}
        ..dropAfter = 120000;
      await s.start();
      await expectLater(resumableDownload(http, s.url, dest()), throwsA(anything));
      final f = await resumableDownload(http, s.url, dest());
      expect(await f.readAsBytes(), s.body);
      expect(s.versions, [null, '"a"']);
      expect(s.asked, [null, 'bytes=${120000 - 64 * 1024}-']);
      expect(dir.listSync().map((f) => f.path), [dest().path]); // nothing left beside it
      await s.stop();
    });

    test('a file changed only in what is already here: the new one, from its start', () async {
      // (its last 64 KB on the phone are the same in both, so comparing them can't tell)
      final old = song(300000), now = Uint8List.fromList(old)..setRange(1000, 2000, song(1000, seed: 7));
      final s = FakeServer(old)
        ..headers = {'etag': '"a"'}
        ..dropAfter = 120000;
      await s.start();
      await expectLater(resumableDownload(http, s.url, dest()), throwsA(anything));
      s
        ..body = now
        ..headers = {'etag': '"b"'}
        ..dropAfter = 500; // and it breaks off again before the change
      await expectLater(resumableDownload(http, s.url, dest()), throwsA(anything));
      s.dropAfter = 90000;
      await expectLater(resumableDownload(http, s.url, dest()), throwsA(anything));
      expect(await partOf().readAsString(), '"b"');
      final f = await resumableDownload(http, s.url, dest());
      expect(await f.readAsBytes(), now);
      await s.stop();
    });

    test('by the time it was changed, and not by a weak tag or a time of just now', () async {
      const long = 'Mon, 05 Jan 2026 10:00:00 GMT';
      for (final (headers, sent) in [
        ({'last-modified': long, 'date': 'Tue, 06 Jan 2026 10:00:00 GMT'}, long),
        ({'last-modified': long, 'date': 'Mon, 05 Jan 2026 10:00:30 GMT'}, null),
        ({'etag': 'W/"a"', 'last-modified': long, 'date': 'Tue, 06 Jan 2026 10:00:00 GMT'}, null),
        (<String, String>{}, null),
      ]) {
        final s = FakeServer(song(300000))
          ..headers = headers
          ..dropAfter = 120000;
        await s.start();
        await expectLater(resumableDownload(http, s.url, dest()), throwsA(anything));
        final f = await resumableDownload(http, s.url, dest());
        expect(await f.readAsBytes(), s.body);
        expect(s.versions, [null, sent]);
        expect(s.asked.last, startsWith('bytes='));
        await f.delete();
        await s.stop();
      }
    });

    test('a server that takes no notice of it: the end is compared, as ever', () async {
      final s = FakeServer(song(300000))
        ..headers = {'etag': '"a"'}
        ..honours = false
        ..dropAfter = 120000;
      await s.start();
      await expectLater(resumableDownload(http, s.url, dest()), throwsA(anything));
      s
        ..body = song(310000, seed: 2)
        ..headers = {'etag': '"b"'};
      final f = await resumableDownload(http, s.url, dest());
      expect(await f.readAsBytes(), s.body);
      await s.stop();
    });
  });

  test('a song gone from the server fails for good and its partial file goes', () async {
    final s = FakeServer(song(1000))..status = 404;
    await s.start();
    await part().writeAsBytes([1, 2, 3]);
    await expectLater(
      resumableDownload(http, s.url, dest()),
      throwsA(isA<DownloadFailed>().having((e) => e.permanent, 'permanent', isTrue)),
    );
    expect(await part().exists(), isFalse);
    await s.stop();
  });

  test('a server error is worth another try, and the partial file stays', () async {
    final s = FakeServer(song(1000))..status = 503;
    await s.start();
    await part().writeAsBytes([1, 2, 3]);
    await expectLater(
      resumableDownload(http, s.url, dest()),
      throwsA(isA<DownloadFailed>().having((e) => e.permanent, 'permanent', isFalse)),
    );
    expect(await part().length(), 3);
    await s.stop();
  });

  test('called off part-way: what arrived stays for next time', () async {
    final s = FakeServer(song(8000000));
    await s.start();
    var stop = false;
    await expectLater(
      resumableDownload(http, s.url, dest(), onProgress: (got, _) => stop = got > 50000, cancelled: () => stop),
      throwsA(isA<DownloadCancelled>()),
    );
    final kept = await part().length();
    expect(kept, greaterThan(0));
    final f = await resumableDownload(http, s.url, dest());
    expect(await f.readAsBytes(), s.body);
    if (kept > 65536) expect(s.asked.last, 'bytes=${kept - 65536}-');
    await s.stop();
  });

  test('a server that takes the request and never answers: given up on, and what arrived stays', () async {
    final silent = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    silent.listen((_) {});
    final url = Uri.parse('http://127.0.0.1:${silent.port}/rest/stream');
    await part().writeAsBytes([1, 2, 3]);
    await expectLater(
      resumableDownload(http, url, dest(), answer: const Duration(seconds: 1)),
      throwsA(isA<TimeoutException>()),
    );
    var stop = false;
    final f = resumableDownload(http, url, dest(), cancelled: () => stop);
    stop = true;
    await expectLater(f, throwsA(isA<DownloadCancelled>()));
    expect(await part().length(), 3);
    await silent.close(force: true);
  });
}
