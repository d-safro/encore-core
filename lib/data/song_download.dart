import 'dart:async';
import 'dart:io';
import 'dart:math';

/// The server answered with something other than the song (404, 500, ...). [permanent]: trying again
/// won't help (the song is gone, or the request is refused). Not a login that's refused (401): that can be put right.
class DownloadFailed implements Exception {
  DownloadFailed(this.status);
  final int status;
  bool get permanent => status == 400 || status == 403 || status == 404 || status == 410;
  @override
  String toString() => 'DownloadFailed($status)';
}

/// The download was called off (the song was removed, the server or the network changed).
class DownloadCancelled implements Exception {
  @override
  String toString() => 'DownloadCancelled';
}

/// Downloads [url] into [dest]. What has arrived so far is kept in `<dest>.part`, so a download that stops
/// part-way (no signal, the app closed, the phone restarted) carries on from the byte it reached next time.
///
/// Asks the server for only the missing bytes, and the last [_again] of those that are here: when they differ, the
/// server has another copy now (it converted the song again: ffmpeg numbers each Ogg file it makes at random, on
/// every page of it), and the rest of that one doesn't fit on, so the download starts over. A server that sends the
/// whole file anyway (Navidrome does for a song it hasn't converted to Opus yet: it converts while it sends) is
/// checked against what's on the phone: the matching start is skipped and the rest appended; from where they
/// differ, the file is rewritten.
///
/// [onProgress] gets (bytes on the phone, total bytes or null when the server doesn't say).
/// [cancelled] is checked while the server is still thinking and as data arrives; true stops the download (the
/// `.part` stays). A server that hasn't begun to answer after [answer] won't (its computer went to sleep or lost its
/// power): that's a network error too. (Long, as some servers convert the song before they send any of it.)
/// Throws [DownloadFailed], [DownloadCancelled], or a network error; the `.part` stays for next time,
/// except for a permanent failure.
Future<File> resumableDownload(
  HttpClient http,
  Uri url,
  File dest, {
  void Function(int got, int? total)? onProgress,
  bool Function()? cancelled,
  Duration idle = const Duration(seconds: 60),
  Duration answer = const Duration(minutes: 2),
}) async {
  final part = File('${dest.path}.part');
  await part.parent.create(recursive: true);
  final have = await part.exists() ? await part.length() : 0;

  final req = await http.getUrl(url);
  final from = max(0, have - _again);
  if (from > 0) req.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-');
  final res = await _answer(req, cancelled, answer);

  if (res.statusCode == HttpStatus.requestedRangeNotSatisfiable && from > 0) {
    await res.drain<void>().catchError((_) {});
    await part.delete(); // asked for bytes past the end: it holds more than the file, so start over
    return resumableDownload(http, url, dest, onProgress: onProgress, cancelled: cancelled, idle: idle, answer: answer);
  }
  if (res.statusCode != HttpStatus.ok && res.statusCode != HttpStatus.partialContent) {
    await res.drain<void>().catchError((_) {});
    final e = DownloadFailed(res.statusCode);
    if (e.permanent) await _delete(part);
    throw e;
  }

  var pos = 0; // where the next byte from the server goes in the .part
  var checkUntil = 0; // bytes already on the phone that the server is sending again
  int? total;
  final rest = res.statusCode == HttpStatus.partialContent;
  if (rest) {
    final start = _rangeStart(res.headers.value(HttpHeaders.contentRangeHeader));
    if (start != from) {
      // not the range we asked for: start over cleanly
      await res.drain<void>().catchError((_) {});
      await _delete(part);
      return resumableDownload(http, url, dest, onProgress: onProgress, cancelled: cancelled, idle: idle, answer: answer);
    }
    pos = from;
    checkUntil = have;
    total = _rangeTotal(res.headers.value(HttpHeaders.contentRangeHeader));
  } else {
    checkUntil = have;
    if (res.contentLength >= 0) total = res.contentLength;
  }

  var another = false; // the server has another copy than the one the .part is from
  final raf = await part.open(mode: FileMode.append); // read and write; keeps what's there
  try {
    await raf.setPosition(pos);
    onProgress?.call(max(pos, checkUntil), total);
    await for (final chunk in res.timeout(idle)) {
      if (cancelled?.call() ?? false) throw DownloadCancelled();
      var off = 0;
      if (pos < checkUntil) {
        final n = min(chunk.length, checkUntil - pos);
        await raf.setPosition(pos);
        final old = await raf.read(n);
        var same = 0;
        while (same < old.length && old[same] == chunk[same]) {
          same++;
        }
        pos += same;
        off = same;
        if (same < n && rest) {
          another = true;
          break;
        }
        if (same < n) {
          await raf.truncate(pos); // differs from here on: keep the matching start, rewrite the rest
          checkUntil = pos;
        }
        await raf.setPosition(pos);
        if (off == chunk.length) {
          onProgress?.call(max(pos, checkUntil), total);
          continue;
        }
      }
      await raf.writeFrom(chunk, off);
      pos += chunk.length - off;
      onProgress?.call(max(pos, checkUntil), total);
    }
    if (pos < checkUntil && !another) await raf.truncate(pos); // the server's file is shorter than what was kept
    await raf.flush();
  } finally {
    await raf.close();
  }
  if (another) {
    await part.delete();
    return resumableDownload(http, url, dest, onProgress: onProgress, cancelled: cancelled, idle: idle, answer: answer);
  }
  if (total != null && pos != total) throw const HttpException('Connection closed before the whole file arrived');
  return _finish(part, dest);
}

/// More than an Ogg page, which is at most 65,307 bytes.
const _again = 64 * 1024;

Future<HttpClientResponse> _answer(HttpClientRequest req, bool Function()? cancelled, Duration limit) {
  final since = Stopwatch()..start();
  final look = Timer.periodic(const Duration(milliseconds: 500), (_) {
    if (cancelled?.call() ?? false) return req.abort(DownloadCancelled());
    if (since.elapsed >= limit) req.abort(TimeoutException('No answer from the server', limit));
  });
  return req.close().whenComplete(look.cancel);
}

Future<File> _finish(File part, File dest) async {
  if (await dest.exists()) await dest.delete();
  return part.rename(dest.path);
}

Future<void> _delete(File f) async {
  try {
    await f.delete();
  } catch (_) {}
}

/// "bytes 500-999/1000" -> 500
int? _rangeStart(String? h) => int.tryParse(RegExp(r'bytes\s+(\d+)-').firstMatch(h ?? '')?.group(1) ?? '');

/// "bytes 500-999/1000" or "bytes */1000" -> 1000
int? _rangeTotal(String? h) => int.tryParse(RegExp(r'/(\d+)\s*$').firstMatch(h ?? '')?.group(1) ?? '');
