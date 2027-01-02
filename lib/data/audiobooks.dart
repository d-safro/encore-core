import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../core/anonymous.dart';
import '../playback/episode_places.dart';
import 'devices.dart' show deviceId;
import 'models.dart';
import 'safe_store.dart';

/// Audiobooks from Audiobookshelf (media-stack's books stack): its libraries, books and chapters, played
/// through Encore's own player (speed, sleep timer, lock screen), with your place kept on Audiobookshelf so its
/// own apps and web player carry on from there. Signed in under Settings › Audiobooks; Home has an Audiobooks row only then.
///
/// A book plays as its audio files in a row; each is a "song" whose id starts with `ab-`, treated like a
/// podcast episode (never scrobbled, no hearts, no autoplay: see [isPodcastId]).

const _store = SafeStore();

class AbsAccount {
  const AbsAccount(this.base, this.token, {this.user = '', this.refresh = ''});
  final String base, token, user;

  /// What gets the next [token], which ends after an hour or so (Audiobookshelf 2.26 and later). '' for an older
  /// one, whose token never ends; version 3 no longer takes those.
  final String refresh;
  Map<String, String> get headers => {'Authorization': 'Bearer $token'};
  Uri url(String path, [Map<String, String>? q]) => Uri.parse('$base$path').replace(queryParameters: q);
  /// Pictures and audio carry the token in the address (players and image loaders can't send headers).
  String media(String path) => '$base$path${path.contains('?') ? '&' : '?'}token=$token';
}

String absBase(String typed) {
  var b = typed.trim().replaceAll(RegExp(r'/+$'), '');
  if (b.isNotEmpty && !b.contains('://')) b = 'https://$b';
  return b;
}

/// Audiobookshelf doesn't take this sign-in any more: its version 3 ended the ones from before, the password was
/// changed, or Encore wasn't used with it for a month.
class AbsSignedOut implements Exception {
  const AbsSignedOut();
  @override
  String toString() => 'Audiobookshelf ended your sign-in: sign in again';
}

/// Audiobookshelf answered with an error.
class AbsError implements Exception {
  const AbsError(this.status);
  final int status;
  @override
  String toString() => 'Audiobookshelf answered $status';
}

/// Sign in: Audiobookshelf answers with a token kept on this device.
Future<AbsAccount> absSignIn(String address, String user, String password, {http.Client? client}) async {
  final base = absBase(address);
  final h = client ?? http.Client();
  try {
    final r = await h
        .post(Uri.parse('$base/login'), headers: {'Content-Type': 'application/json', 'x-return-tokens': 'true'},
            body: jsonEncode({'username': user, 'password': password}))
        .timeout(const Duration(seconds: 15));
    if (r.statusCode == 401) throw 'Wrong username or password';
    if (r.statusCode != 200) throw AbsError(r.statusCode);
    final a = _signedIn(base, user, r);
    if (a == null) throw "That doesn't look like Audiobookshelf";
    return a;
  } finally {
    if (client == null) h.close();
  }
}

/// The sign-in in Audiobookshelf's answer to a login or a renewal: the token that ends and the one that renews it, or
/// before 2.26 the one that never ends. Null: neither.
AbsAccount? _signedIn(String base, String user, http.Response r) {
  Object? j;
  try {
    j = jsonDecode(r.body);
  } on FormatException {
    return null; // some other page
  }
  final u = j is Map && j['user'] is Map ? j['user'] as Map : const {};
  final access = '${u['accessToken'] ?? ''}', refresh = '${u['refreshToken'] ?? ''}', old = '${u['token'] ?? ''}';
  if (access.isNotEmpty && refresh.isNotEmpty) return AbsAccount(base, access, user: user, refresh: refresh);
  return old.isEmpty ? null : AbsAccount(base, old, user: user);
}

/// The sign-in kept on this device.
Future<AbsAccount?> _kept() async {
  final b = await _store.read(key: 'absServer'), t = await _store.read(key: 'absToken');
  if (b == null || t == null) return null;
  return AbsAccount(b, t, user: await _store.read(key: 'absUser') ?? '', refresh: await _store.read(key: 'absRefresh') ?? '');
}

/// The account signed in, with its newest tokens: whoever still has the ones from before goes on with these.
AbsAccount? _newest;
int _signIns = 0; // goes up with each sign-in and sign-out: a renewal under way for the one before is dropped
Future<AbsAccount>? _renewing; // one at a time: each ends the tokens before it

bool _same(AbsAccount a, AbsAccount b) => a.base == b.base && a.user == b.user;

/// [old] with new tokens. Throws [AbsSignedOut] when Audiobookshelf doesn't renew it any more.
Future<AbsAccount> _renew(AbsAccount old, http.Client h) async {
  if (old.refresh.isEmpty) throw const AbsSignedOut();
  final a = await (_renewing ??= _renewNow(old, h).whenComplete(() => _renewing = null));
  return _same(a, old) ? a : throw const AbsSignedOut();
}

Future<AbsAccount> _renewNow(AbsAccount old, http.Client h) async {
  final signIn = _signIns;
  final r = await h
      .post(Uri.parse('${old.base}/auth/refresh'), headers: {'x-refresh-token': old.refresh})
      .timeout(const Duration(seconds: 20));
  if (r.statusCode == 401 || r.statusCode == 404) {
    // renewed by another page of the browser meanwhile?
    final kept = await _kept();
    if (kept != null && _same(kept, old) && kept.refresh.isNotEmpty && kept.refresh != old.refresh) return _newest = kept;
    throw const AbsSignedOut();
  }
  if (r.statusCode != 200) throw AbsError(r.statusCode);
  final a = _signedIn(old.base, old.user, r);
  if (a == null || a.refresh.isEmpty) throw const AbsSignedOut();
  if (signIn != _signIns) throw const AbsSignedOut();
  _newest = a;
  try {
    // (the one that renews first: the other can be got with it)
    await _store.write(key: 'absRefresh', value: a.refresh);
    await _store.write(key: 'absToken', value: a.token);
  } catch (_) {} // (the password store can't be used now: they're good until the app closes)
  return a;
}

class AbsAccountNotifier extends Notifier<AbsAccount?> {
  @override
  AbsAccount? build() {
    _load();
    return null;
  }

  Future<void> _load() async {
    final a = await _kept();
    if (a == null || state != null) return;
    final n = _newest; // (the queue from last time may have renewed it already)
    state = _newest = n != null && _same(n, a) ? n : a;
  }

  Future<void> signIn(AbsAccount a) async {
    if (anonymous) throw const AnonymousRefused();
    await _store.write(key: 'absServer', value: a.base);
    await _store.write(key: 'absToken', value: a.token);
    await _store.write(key: 'absUser', value: a.user);
    a.refresh.isEmpty
        ? await _store.delete(key: 'absRefresh')
        : await _store.write(key: 'absRefresh', value: a.refresh);
    _signIns++;
    state = _newest = a;
  }

  Future<void> signOut() async {
    _signIns++;
    _newest = null;
    for (final k in ['absServer', 'absToken', 'absUser', 'absRefresh']) {
      await _store.delete(key: k);
    }
    state = null;
  }
}

final absAccountProvider = NotifierProvider<AbsAccountNotifier, AbsAccount?>(AbsAccountNotifier.new);

// ── What it has ──
class Chapter {
  const Chapter(this.start, this.end, this.title);
  final double start, end; // seconds into the book
  final String title;
}

class BookTrack {
  const BookTrack(this.start, this.duration, this.url, this.mime);
  final double start, duration; // where it begins in the book, and how long (s)
  final String url, mime;
}

class Book {
  const Book({
    required this.id,
    required this.title,
    this.author = '',
    this.narrator = '',
    this.duration = 0,
    this.cover = '',
    this.progress = 0,
    this.position = 0,
    this.finished = false,
    this.chapters = const [],
    this.description = '',
  });
  final String id, title, author, narrator, cover, description;
  final double duration, progress, position; // s, 0..1, s
  final bool finished;
  final List<Chapter> chapters;

  bool get started => position > 30 && !finished;

  static Book fromItem(Map j, AbsAccount a, {Map? progress}) {
    final media = (j['media'] as Map?) ?? const {};
    final meta = (media['metadata'] as Map?) ?? const {};
    final p = progress ?? (j['userMediaProgress'] as Map?) ?? const {};
    double d(Object? v) => v is num ? v.toDouble() : 0;
    return Book(
      id: '${j['id']}',
      title: '${meta['title'] ?? ''}',
      author: '${meta['authorName'] ?? (meta['authors'] is List ? (meta['authors'] as List).map((x) => x is Map ? x['name'] : '').join(', ') : '')}',
      narrator: '${meta['narratorName'] ?? ''}',
      description: '${meta['description'] ?? ''}',
      duration: d(media['duration']),
      // (newer ones show covers to anyone; an address with a token that ends would be a new picture every hour)
      cover: a.refresh.isEmpty ? a.media('/api/items/${j['id']}/cover') : '${a.base}/api/items/${j['id']}/cover',
      progress: d(p['progress']),
      position: d(p['currentTime']),
      finished: p['isFinished'] == true,
      chapters: [
        for (final c in (media['chapters'] as List? ?? const []))
          if (c is Map) Chapter(d(c['start']), d(c['end']), '${c['title'] ?? ''}'),
      ],
    );
  }
}

class AbsClient {
  AbsClient(this._a, {http.Client? client}) : _h = client ?? http.Client();
  AbsAccount _a;
  final http.Client _h;

  /// The account, with its newest tokens.
  AbsAccount get a {
    final n = _newest;
    return n != null && _same(n, _a) ? n : _a;
  }

  /// A request, asked again with new tokens when the ones it had have ended.
  Future<http.Response> _ask(Future<http.Response> Function(AbsAccount a) go) async {
    for (var tries = 0;; tries++) {
      final used = a;
      final r = await go(used).timeout(const Duration(seconds: 20));
      if (r.statusCode == 401 && tries == 2) throw const AbsSignedOut();
      if (r.statusCode == 401) {
        if (identical(used, a)) await renew(); // (else another request got new ones meanwhile)
        continue;
      }
      if (r.statusCode != 200) throw AbsError(r.statusCode);
      return r;
    }
  }

  /// The tokens have ended: gets new ones, or throws [AbsSignedOut].
  Future<void> renew() async => _a = await _renew(a, _h);

  Future<Object?> _get(String path, [Map<String, String>? q]) async =>
      jsonDecode(utf8.decode((await _ask((a) => _h.get(a.url(path, q), headers: a.headers))).bodyBytes));

  Future<http.Response> _post(String path, Map body) => _ask(
    (a) => _h.post(a.url(path), headers: {...a.headers, 'Content-Type': 'application/json'}, body: jsonEncode(body)),
  );

  /// Your place in each book you've started.
  Future<Map<String, Map>> progress() async {
    final me = await _get('/api/me') as Map;
    return {for (final p in (me['mediaProgress'] as List? ?? const [])) if (p is Map) '${p['libraryItemId']}': p};
  }

  /// Every book in your book libraries, by title, with your place in each.
  Future<List<Book>> books() async {
    final libs = ((await _get('/api/libraries') as Map)['libraries'] as List? ?? const [])
        .whereType<Map>()
        .where((l) => l['mediaType'] == 'book');
    final prog = await progress();
    final out = <Book>[];
    for (final l in libs) {
      final r = await _get('/api/libraries/${l['id']}/items', {'limit': '500', 'sort': 'media.metadata.title', 'minified': '1'});
      for (final j in ((r as Map)['results'] as List? ?? const []).whereType<Map>()) {
        out.add(Book.fromItem(j, a, progress: prog['${j['id']}']));
      }
    }
    return out;
  }

  Future<Book> book(String id) async => Book.fromItem(await _get('/api/items/$id', {'expanded': '1', 'include': 'progress'}) as Map, a);

  /// Start listening: Audiobookshelf's play session, with the book's audio files. Where the token ends after an hour,
  /// the player gets their addresses in the session (they work for as long as it's open, without a token); a
  /// [download] gets the files' own, with the token (see [withToken]).
  Future<(String, List<BookTrack>, double)> play(String id, {bool download = false}) async {
    final answer = await _post('/api/items/$id/play', {
      // (a session ends the one before it of the same device: each has its own, and a download doesn't end the
      // one you're listening in)
      'deviceInfo': {'clientName': 'Encore', 'deviceId': 'encore-${deviceId()}${download ? '-download' : ''}'},
      'forceDirectPlay': true,
      'forceTranscode': false,
      'supportedMimeTypes': ['audio/mpeg', 'audio/mp4', 'audio/aac', 'audio/flac', 'audio/ogg', 'audio/opus', 'audio/x-m4b'],
      'mediaPlayer': 'encore',
    });
    final r = jsonDecode(utf8.decode(answer.bodyBytes)) as Map;
    String address(Map t) => a.refresh.isEmpty || download || t['index'] == null
        ? a.media('${t['contentUrl']}')
        : '${a.base}/public/session/${r['id']}/track/${t['index']}';
    double d(Object? v) => v is num ? v.toDouble() : 0;
    final tracks = [
      for (final t in (r['audioTracks'] as List? ?? const []))
        if (t is Map) BookTrack(d(t['startOffset']), d(t['duration']), address(t), '${t['mimeType'] ?? ''}'),
    ]..sort((x, y) => x.start.compareTo(y.start));
    return ('${r['id']}', tracks, d(r['currentTime']));
  }

  Future<void> sync(String session, double at, double listened, double duration) =>
      _post('/api/session/$session/sync', {'currentTime': at, 'timeListened': listened, 'duration': duration});

  /// [at] null: nothing was played in it, and your place stays as Audiobookshelf has it. (A session of a finished book
  /// says 0, and closing it there would make the book unfinished.)
  Future<void> close(String session, double? at, double duration) =>
      _post('/api/session/$session/close', at == null ? const {} : {'currentTime': at, 'duration': duration});

  /// A file's address ([play]'s) with the newest token.
  Uri withToken(String url) {
    final u = Uri.parse(url);
    return u.queryParameters['token'] == null ? u : u.replace(queryParameters: {...u.queryParameters, 'token': a.token});
  }

  void dispose() => _h.close();
}

// ── Playing ──
/// The book playing now: its session and where each of its files begins.
class _Listening {
  _Listening(this.client, this.book, this.session, this.tracks);
  final AbsClient client;
  final Book book;
  String session;
  final List<BookTrack> tracks;
  Future<bool>? reopening;
  double? lastAt; // the place last reached here (s), null while nothing was played
  bool told = true; // Audiobookshelf knows it
  DateTime lastSync = DateTime.now();
}

_Listening? _now;
int _opens = 0; // goes up with each book opened or left

/// The client the player's sessions use (tests swap in one with a mocked server).
AbsClient Function(AbsAccount a) absClientFor = AbsClient.new;
final _urls = <String, String>{};

/// The address to play an `ab-` song from (the handler asks).
String? audiobookUrl(String id) => _urls[id];

final _mimes = <String, String>{};

/// What kind of audio an `ab-` song's file is (for a speaker, which must be told), or null when not known.
String? audiobookMime(String id) => _mimes[id];

String _trackId(String book, int i) => 'ab-$book-$i';

/// Where in the book (s) a place in one of its files is.
double bookTime(List<BookTrack> tracks, int index, double pos) =>
    index < tracks.length ? tracks[index].start + pos : pos;

/// The file and the place in it for a time in the book.
(int, double) trackAt(List<BookTrack> tracks, double t) {
  for (var i = tracks.length - 1; i >= 0; i--) {
    if (t >= tracks[i].start) return (i, t - tracks[i].start);
  }
  return (0, 0);
}

/// The book's files as songs for the player.
List<Song> bookSongs(Book b, List<BookTrack> tracks) => [
  for (final (i, t) in tracks.indexed)
    Song(
      id: _trackId(b.id, i),
      title: tracks.length == 1 ? b.title : '${b.title} (${i + 1}/${tracks.length})',
      artist: b.author,
      album: b.title,
      coverArt: b.cover,
      duration: t.duration.round(),
      genre: 'Audiobook',
    ),
];

/// Play a book from where you were (or from [at] s, e.g. a chapter). [play]: the handler's playSongs, then
/// seek to (index, position).
Future<void> listen(
  AbsAccount? a,
  Book b, {
  double? at,
  List<BookTrack>? local, // the book's files on this device (book_downloads.dart): played from there
  required Future<void> Function(List<Song> songs, int index, Duration position) play,
}) async {
  await stopListening();
  var tracks = local ?? const <BookTrack>[];
  String? session;
  var current = b.position;
  AbsClient? c;
  if (a != null) {
    c = absClientFor(a);
    try {
      final r = await c.play(b.id); // a session, so your place is kept on Audiobookshelf
      session = r.$1;
      current = r.$3;
      if (local == null) tracks = r.$2;
    } catch (e) {
      c.dispose();
      c = null;
      if (local == null) rethrow; // not downloaded and no server: nothing to play
    }
  }
  if (tracks.isEmpty) throw 'This book has no audio files';
  for (final (i, t) in tracks.indexed) {
    _urls[_trackId(b.id, i)] = local != null ? Uri.file(t.url).toString() : t.url;
    if (t.mime.isNotEmpty) _mimes[_trackId(b.id, i)] = t.mime;
  }
  _now = c != null && session != null ? _Listening(c, b, session, tracks) : null;
  final (index, pos) = trackAt(tracks, at ?? current);
  await play(bookSongs(b, tracks), index, Duration(milliseconds: (pos * 1000).round()));
}

/// The book id of an audiobook file's song id (`ab-<book>-<n>`; book ids have dashes too).
String? bookIdOf(String songId) =>
    songId.startsWith('ab-') && songId.lastIndexOf('-') > 3 ? songId.substring(3, songId.lastIndexOf('-')) : null;

/// After a restart: the queue still has a book's files, but their addresses (and the session) are gone.
/// Opens a new session for the book so they play again (nothing when you're signed out or it fails).
/// [local]: the files of books downloaded to this device (book_downloads.dart), by book id: those play
/// from here, with the server or without it.
Future<void> reopenBooks(List<String> songIds, {Map<String, List<BookTrack>> local = const {}}) async {
  final ids = {for (final id in songIds) ?bookIdOf(id)};
  if (ids.isEmpty) return;
  for (final id in ids) {
    for (final (i, t) in (local[id] ?? const <BookTrack>[]).indexed) {
      _urls[_trackId(id, i)] = Uri.file(t.url).toString();
      if (t.mime.isNotEmpty) _mimes[_trackId(id, i)] = t.mime;
    }
  }
  final opens = _opens;
  final a = await _kept();
  if (a == null) return;
  _newest ??= a;
  for (final id in ids.take(1)) { // one book at a time is what a queue holds
    final c = absClientFor(a);
    try {
      final (session, tracks, _) = await c.play(id);
      final book = await c.book(id);
      if (opens != _opens) return c.dispose(); // you've opened a book meanwhile: that one's session counts
      final mine = local[id];
      if (mine == null) {
        for (final (i, tr) in tracks.indexed) {
          _urls[_trackId(id, i)] = tr.url;
          if (tr.mime.isNotEmpty) _mimes[_trackId(id, i)] = tr.mime;
        }
      }
      _now = _Listening(c, book, session, mine ?? tracks);
    } catch (_) {
      c.dispose();
    }
  }
}

/// Keep your place on Audiobookshelf (the handler calls this every 15 s while a book plays).
Future<void> saveBookPlace(String songId, Duration position) async {
  final n = _now;
  if (n == null || !songId.startsWith('ab-${n.book.id}-')) return;
  final i = int.tryParse(songId.split('-').last) ?? 0;
  final at = bookTime(n.tracks, i, position.inMilliseconds / 1000);
  final now = DateTime.now();
  final listened = now.difference(n.lastSync).inMilliseconds / 1000;
  n.lastSync = now;
  n.lastAt = at;
  n.told = false;
  await _sync(n, at, listened.clamp(0, 60).toDouble());
}

/// The same while Audiobookshelf can't say where you are in the book (no network): it's told once you leave the book, or
/// once it can say.
void holdBookPlace(String songId, Duration position) {
  final at = bookSecond(songId, position);
  if (at == null) return;
  _now!
    ..lastAt = at
    ..told = false;
}

/// The time in the book playing (s) that a place in one of its files is, or null when it's not that book.
double? bookSecond(String songId, Duration position) {
  final n = _now;
  if (n == null || !songId.startsWith('ab-${n.book.id}-')) return null;
  return bookTime(n.tracks, int.tryParse(songId.split('-').last) ?? 0, position.inMilliseconds / 1000);
}

/// The file (its song's id) and the place in it for a time in the book playing.
(String, Duration)? bookSpot(double second) {
  final n = _now;
  if (n == null) return null;
  final (i, at) = trackAt(n.tracks, second);
  return (_trackId(n.book.id, i), Duration(milliseconds: (at * 1000).round()));
}

/// The book playing as Audiobookshelf has it now, with your place (null: it can't say).
Future<Book?> bookNow(String songId) async {
  final n = _now;
  if (n == null || !songId.startsWith('ab-${n.book.id}-')) return null;
  try {
    return await n.client.book(n.book.id);
  } catch (_) {
    return null;
  }
}

/// A file of the book playing won't play. True: Audiobookshelf had ended the session it was in, and it plays from a
/// new one now.
Future<bool> bookMoved(String songId) async {
  final n = _now;
  if (n == null || !songId.startsWith('ab-${n.book.id}-')) return false;
  if (anonymous) return n.reopening ??= _reopen(n).whenComplete(() => n.reopening = null); // (it isn't told a place)
  // (it's told the place it has: you may have gone on elsewhere)
  final at = (await bookNow(songId))?.position ?? n.lastAt;
  return at != null && await _sync(n, at, 0);
}

Future<bool> _sync(_Listening n, double at, double listened) async {
  if (anonymous) {
    _known(n, at); // here only, and only for as long as it's on
    return false;
  }
  try {
    await n.client.sync(n.session, at, listened, n.book.duration);
    _known(n, at);
  } on AbsError catch (e) {
    if (e.status == 404) return n.reopening ??= _reopen(n).whenComplete(() => n.reopening = null);
  } catch (_) {}
  return false;
}

/// Audiobookshelf has [at] as your place: remembered, to see later whether another device moved it.
void _known(_Listening n, double at) {
  if (n.lastAt == at) n.told = true;
  keepEpisodePlace(
    n.book.id,
    EpisodePlace((at * 1000).round(), at: DateTime.now().millisecondsSinceEpoch, sent: true),
    book: true,
  );
}

/// Set by the player: the addresses of the book playing changed ([audiobookUrl]).
Future<void> Function()? onBookAddresses;

/// Audiobookshelf no longer has the session (it started again, or the book was paused for a day or two): a new one,
/// for your place and for the addresses of the files in it. True when those changed.
Future<bool> _reopen(_Listening n) async {
  try {
    final (session, tracks, there) = await n.client.play(n.book.id);
    n.session = session;
    if (!identical(n, _now)) return false;
    var moved = false;
    for (final (i, t) in tracks.indexed) {
      final id = _trackId(n.book.id, i), was = _urls[id];
      if (was == null || was.startsWith('file:') || was == t.url) continue;
      _urls[id] = t.url;
      moved = true;
    }
    final at = n.lastAt;
    // (not over a place further on, from another device)
    if (at != null && there <= at + 1 && !anonymous) {
      await n.client.sync(session, at, 0, n.book.duration).then((_) => _known(n, at)).catchError((_) {});
    }
    if (moved) await onBookAddresses?.call();
    return moved;
  } catch (_) {
    return false; // away: the next time your place is saved
  }
}

Future<void> stopListening() async {
  final n = _now;
  _now = null;
  _opens++;
  if (n == null) return;
  try {
    // your place is there already, unless it couldn't be sent. Sent once more it could go over a newer one: the book
    // may have been paused here for days, and gone on elsewhere
    final at = n.told || anonymous ? null : n.lastAt;
    final there = at == null ? null : await n.client.book(n.book.id);
    final further = at != null && there != null && (there.finished || there.position > at);
    await n.client.close(n.session, further ? null : at, n.book.duration);
    if (at != null && !further) _known(n, at);
  } catch (_) {}
  n.client.dispose();
}

/// Tried again as usual, but not without a sign-in: it says so at once.
Duration? _retry(int tries, Object e) => e is AbsSignedOut ? null : ProviderContainer.defaultRetry(tries, e);

final booksProvider = FutureProvider.autoDispose<List<Book>>((ref) async {
  final a = ref.watch(absAccountProvider);
  if (a == null) return const [];
  final c = AbsClient(a);
  try {
    return await c.books();
  } finally {
    c.dispose();
  }
}, retry: _retry);

final bookProvider = FutureProvider.autoDispose.family<Book, String>((ref, id) async {
  final a = ref.watch(absAccountProvider);
  if (a == null) throw 'Sign in to Audiobookshelf in Settings';
  final c = AbsClient(a);
  try {
    return await c.book(id);
  } finally {
    c.dispose();
  }
}, retry: _retry);

/// "1 h 05 min", "12 min".
String bookLength(double s) {
  final m = (s / 60).round();
  return m >= 60 ? '${m ~/ 60} h ${(m % 60).toString().padLeft(2, '0')} min' : '$m min';
}
