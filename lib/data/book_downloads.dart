import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/anonymous.dart';
import '../core/settings.dart';
import 'audiobooks.dart';
import 'keep_awake.dart';
import 'library.dart' show onWifiProvider;
import 'song_download.dart';

/// Audiobooks kept on this device for listening offline: a book's files (as Audiobookshelf has them) in
/// `<support>/audiobooks/<book>/`, downloaded with [resumableDownload] (a broken download carries on from where
/// it stopped). What's kept is listed in the pref `bookDownloads`, with what's needed to play it without the
/// server: the title, author, chapters and where each file begins in the book.

class KeptBook {
  const KeptBook(this.book, this.tracks);
  final Book book; // its cover is the server's address (shown when online; a placeholder otherwise)
  final List<BookTrack> tracks; // url: the file on this device

  Map<String, dynamic> toJson() => {
    'id': book.id,
    'title': book.title,
    'author': book.author,
    'narrator': book.narrator,
    'duration': book.duration,
    'cover': book.cover,
    'chapters': [for (final c in book.chapters) {'start': c.start, 'end': c.end, 'title': c.title}],
    'tracks': [for (final t in tracks) {'start': t.start, 'duration': t.duration, 'file': t.url, 'mime': t.mime}],
  };

  static KeptBook? fromJson(Object? j) {
    if (j is! Map || j['id'] == null) return null;
    double d(Object? v) => v is num ? v.toDouble() : 0;
    return KeptBook(
      Book(
        id: '${j['id']}',
        title: '${j['title'] ?? ''}',
        author: '${j['author'] ?? ''}',
        narrator: '${j['narrator'] ?? ''}',
        duration: d(j['duration']),
        cover: '${j['cover'] ?? ''}',
        chapters: [
          for (final c in (j['chapters'] as List? ?? const []))
            if (c is Map) Chapter(d(c['start']), d(c['end']), '${c['title'] ?? ''}'),
        ],
      ),
      [
        for (final t in (j['tracks'] as List? ?? const []))
          if (t is Map) BookTrack(d(t['start']), d(t['duration']), '${t['file']}', '${t['mime'] ?? ''}'),
      ],
    );
  }
}

class BookDownloads {
  const BookDownloads({this.kept = const {}, this.progress = const {}, this.failed = const {}});
  final Map<String, KeptBook> kept;
  final Map<String, double> progress; // book id -> 0..1 while downloading
  final Map<String, String> failed; // book id -> why
}

String _ext(String mime, String url) {
  final fromUrl = p.extension(Uri.tryParse(url)?.path ?? '').replaceFirst('.', '');
  if (fromUrl.isNotEmpty && fromUrl.length <= 4) return fromUrl;
  return switch (mime) {
    'audio/mpeg' => 'mp3',
    'audio/flac' => 'flac',
    'audio/ogg' || 'audio/opus' => 'ogg',
    _ => 'm4b',
  };
}

/// "Download only on Wi-Fi" is on, and this isn't Wi-Fi: books wait, as songs do.
final booksWaitForWifiProvider = Provider<bool>(
  (ref) => ref.watch(settingsProvider.select((s) => s.downloadWifiOnly)) && !ref.watch(onWifiProvider),
);

class BookDownloadsNotifier extends Notifier<BookDownloads> {
  final _stop = <String>{};
  var _news = Completer<void>(); // done when a book is stopped, or the connection changes

  void _tell() {
    _news.complete();
    _news = Completer();
  }

  @override
  BookDownloads build() {
    final kept = <String, KeptBook>{};
    try {
      for (final e in (jsonDecode(prefs.getString('bookDownloads') ?? '[]') as List)) {
        final k = KeptBook.fromJson(e);
        if (k != null) kept[k.book.id] = k;
      }
    } catch (_) {}
    return BookDownloads(kept: kept);
  }

  /// (Those of anonymous mode aren't written down; the others are as they are now, also while it's on.)
  void _save(Map<String, KeptBook> kept) => keptPrefs.setString(
    'bookDownloads',
    jsonEncode([for (final k in kept.values) if (!_isAnonymous(k)) k.toJson()]),
  );

  static bool _isAnonymous(KeptBook k) => k.tracks.any((t) => isAnonymousFile(t.url));

  static Future<Directory> Function(String bookId) dir = (bookId) async =>
      Directory(p.join((await getApplicationSupportDirectory()).path, 'audiobooks', bookId));

  /// Where a book is kept that was downloaded in anonymous mode.
  static Directory _anonymousDir(String bookId) => Directory(p.join(anonymousFolder!, 'audiobooks', bookId));

  final _anonymousNow = <String>{}; // books on their way since anonymous mode

  /// Anonymous mode ends: its books aren't here any more, and one on its way stops. (Their folder goes with the mode's:
  /// data/anonymous_mode.dart.)
  Future<int> forgetAnonymous() async {
    for (final id in _anonymousNow.toList()) {
      cancel(id);
    }
    for (var i = 0; i < 50 && _anonymousNow.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final had = state.kept.values.where(_isAnonymous).length;
    state = BookDownloads(
      kept: {for (final e in state.kept.entries) if (!_isAnonymous(e.value)) e.key: e.value},
      progress: state.progress,
      failed: state.failed,
    );
    return had;
  }

  /// Download a book's files (from a play session, so the addresses carry your token).
  Future<void> download(AbsAccount a, Book b, {HttpClient? http, AbsClient? client}) async {
    if (state.kept.containsKey(b.id) || state.progress.containsKey(b.id)) return;
    _stop.remove(b.id);
    final hidden = anonymous;
    if (hidden) _anonymousNow.add(b.id);
    state = BookDownloads(kept: state.kept, progress: {...state.progress, b.id: 0}, failed: {...state.failed}..remove(b.id));
    final c = client ?? AbsClient(a);
    final h = http ?? HttpClient();
    var waits = false; // for Wi-Fi
    // (through the container: it goes on while no screen shows the book)
    final wifi = ref.container.listen(booksWaitForWifiProvider, (_, w) {
      waits = w;
      keepAwake.tell('book ${b.id}', 1, now: !w);
      _tell();
    }, fireImmediately: true);
    Future<void> allowed() async {
      while (waits && !_stop.contains(b.id)) {
        await _news.future;
      }
      if (_stop.contains(b.id)) throw DownloadCancelled();
    }

    try {
      await allowed();
      final (session, tracks, _) = await c.play(b.id, download: true);
      c.close(session, null, b.duration).catchError((_) {}); // nothing was played: your place stays as it is
      final full = await c.book(b.id).catchError((_) => b);
      final d = hidden ? _anonymousDir(b.id) : await dir(b.id);
      final total = tracks.fold<double>(0, (s, t) => s + t.duration);
      var done = 0.0;
      final local = <BookTrack>[];
      for (final (i, t) in tracks.indexed) {
        final f = File(p.join(d.path, '${i.toString().padLeft(3, '0')}.${_ext(t.mime, t.url)}'));
        Future<void> get() => resumableDownload(h, c.withToken(t.url), f, cancelled: () => waits || _stop.contains(b.id), onProgress: (got, all) {
          keepAwake.arrived('book ${b.id}');
          final part = all == null || all == 0 ? 0.0 : got / all;
          _progress(b.id, total == 0 ? 0 : (done + part * t.duration) / total);
        });
        // whole since an earlier try: only its end is asked for, to see that it's still the server's file
        final part = File('${f.path}.part');
        if (await f.exists() && !await part.exists()) await f.rename(part.path);
        for (var renewed = false; ;) {
          await allowed();
          try {
            await get();
            break;
          } on DownloadCancelled {
            renewed = false; // stopped, or off Wi-Fi: it carries on there from where it was
          } on DownloadFailed catch (e) {
            if (e.status != 401 || renewed) rethrow;
            await c.renew(); // the token ended in the middle of the book
            renewed = true;
          } catch (_) {
            // leaving Wi-Fi breaks the connection, a moment before the phone says that it's gone
            if (!waits) await Future.any([_news.future, Future<void>.delayed(const Duration(seconds: 2))]);
            if (!waits) rethrow;
          }
        }
        done += t.duration;
        local.add(BookTrack(t.start, t.duration, f.path, t.mime));
      }
      final kept = {...state.kept, b.id: KeptBook(full, local)};
      _save(kept);
      state = BookDownloads(kept: kept, progress: {...state.progress}..remove(b.id), failed: state.failed);
    } catch (e) {
      final stopped = e is DownloadCancelled;
      state = BookDownloads(
        kept: state.kept,
        progress: {...state.progress}..remove(b.id),
        failed: stopped ? state.failed : {...state.failed, b.id: '$e'},
      );
    } finally {
      _anonymousNow.remove(b.id);
      wifi.close();
      c.dispose();
      if (http == null) h.close();
      keepAwake.tell('book ${b.id}', 0);
    }
  }

  void _progress(String id, double x) {
    if (!state.progress.containsKey(id)) return;
    state = BookDownloads(kept: state.kept, progress: {...state.progress, id: x.clamp(0, 1).toDouble()}, failed: state.failed);
  }

  void cancel(String id) {
    _stop.add(id);
    _tell();
  }

  Future<void> remove(String id) async {
    final hidden = state.kept[id] != null && _isAnonymous(state.kept[id]!);
    final kept = {...state.kept}..remove(id);
    _save(kept);
    state = BookDownloads(kept: kept, progress: state.progress, failed: state.failed);
    try {
      final d = hidden ? _anonymousDir(id) : await dir(id);
      if (await d.exists()) await d.delete(recursive: true);
    } catch (_) {}
  }
}

final bookDownloadsProvider = NotifierProvider<BookDownloadsNotifier, BookDownloads>(BookDownloadsNotifier.new);
