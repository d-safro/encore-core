import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../core/anonymous.dart';
import '../core/platform.dart';
import 'net.dart';
import 'lyrics_translation.dart' show LyricsTranslation;
import 'mixes.dart' show Mixes;
import '../playback/automix.dart' show MixInfo;
import 'concerts.dart' show Concerts;
import '../playback/dj.dart' show DjLine;
import 'models.dart';
import 'search_text.dart';
import 'review.dart';

final _jsonFromBytes = utf8.decoder.fuse(json.decoder);

/// An answer's JSON read straight from its bytes, in one pass (the UTF-8 and JSON readers joined): about three times
/// as fast as making the text first, which a page of 500 songs shows. The same result and the same
/// [FormatException]s as `jsonDecode(utf8.decode(bytes))`.
Object? jsonFromBytes(List<int> bytes) => _jsonFromBytes.convert(bytes);

/// The [SubsonicException.code] of what anonymous mode held back (never a server's own).
const anonymousCode = -1;

class SubsonicException implements Exception {
  final int code;
  final String message;

  /// The answer's HTTP status: servers mostly say what's wrong with a 200.
  final int status;
  SubsonicException(this.code, this.message, {this.status = 200});
  @override
  String toString() => message;
}

/// Nothing of the server's own: a proxy in front of it (Caddy, Cloudflare) says it doesn't answer. The same to the
/// app as a server that can't be reached.
class ServerAway extends SubsonicException {
  ServerAway(int status) : super(0, 'Server answered $status', status: status);
  static bool says(int status) => status >= 502 && status <= 504 || status >= 520 && status <= 530;
}

/// The server itself says the name or password is wrong. (Not: an answer from a proxy in front of it, or "too many
/// wrong passwords", which another device's can bring about.)
class LoginRefused extends SubsonicException {
  LoginRefused(String message) : super(40, message);
}

/// Whether [e] leaves open what the server has: it couldn't be reached, had trouble just then or didn't take the login.
/// Otherwise it answered: it doesn't have the call, or won't do it for you.
bool nothingKnown(Object e) {
  if (e is! SubsonicException) return true;
  if (const [404, 410, 501].contains(e.status)) return false;
  return e.code == 0 || e.code >= 40 && e.code < 50;
}

/// The error in a server's answer.
SubsonicException _errorOf(Map<String, dynamic> r, {int status = 200}) {
  final e = (r['error'] as Map?)?.cast<String, dynamic>() ?? {};
  final code = (e['code'] as num?)?.toInt() ?? 0, message = (e['message'] ?? 'Request failed').toString();
  return code == 40 && !message.startsWith('Too many') ? LoginRefused(message) : SubsonicException(code, message, status: status);
}

/// What an answer that isn't a 200 means: the server's own words when it gave some (Conductor answers 503 with why
/// while the music drive is off), else the number.
SubsonicException _notOk(http.Response res) {
  final status = res.statusCode;
  if (status == 401 || status == 403) return SubsonicException(40, 'Wrong username or password', status: status);
  // (404, 410 and 501 are how a server says it doesn't have the call, and are looked for by their number)
  if (status != 404 && status != 410 && status != 501) {
    try {
      final r = (jsonFromBytes(res.bodyBytes) as Map)['subsonic-response'] as Map;
      if (r['error'] is Map) return _errorOf(r.cast<String, dynamic>(), status: status);
    } catch (_) {}
  }
  return ServerAway.says(status) ? ServerAway(status) : SubsonicException(0, 'Server answered $status', status: status);
}

/// The error in [body], what came where a file was asked for: servers say with a small JSON text (and HTTP 200) that
/// there's no song, or that they refuse the login. Null when it isn't one.
SubsonicException? errorInAnswer(String body) {
  try {
    final r = ((jsonDecode(body) as Map)['subsonic-response'] as Map).cast<String, dynamic>();
    return r['error'] is Map ? _errorOf(r) : null;
  } catch (_) {
    return null;
  }
}

/// The server can't keep a playlist picture (not Navidrome, an older one, or uploads are turned off).
class CoverRefused implements Exception {
  final String message;
  CoverRefused(this.message);
  @override
  String toString() => message;
}

/// The server couldn't be reached: still a [SocketException] (and so an [IOException]), like http's own, but
/// with the address and not the login in it (see [SubsonicClient.call]).
class _NoConnection extends http.ClientException implements SocketException {
  _NoConnection(this.cause, Uri uri) : super(cause.message, uri);
  final SocketException cause;
  @override
  InternetAddress? get address => cause.address;
  @override
  OSError? get osError => cause.osError;
  @override
  int? get port => cause.port;
  @override
  String toString() => 'ClientException with $cause, uri=$uri';
}

/// What went wrong, for a person: a server that can't be reached says so plainly, not as the system's error.
String friendlyError(Object e) {
  if (e is SocketException) {
    return 'Can\'t reach the server. Check the address, and that the server is running and this device can reach it.';
  }
  if (e is TimeoutException) return 'The server didn\'t answer in time. Check the address and your connection.';
  if (e is HandshakeException || e is TlsException) {
    if ('$e'.contains('CERTIFICATE_VERIFY_FAILED')) {
      return 'This $deviceWord doesn\'t trust the server\'s security certificate: it\'s self-made, out of date or for '
          'another address.${isDesktop ? ' If you made it yourself, add it to the ones this computer trusts.' : ''}';
    }
    return 'The secure connection failed: check whether the address starts with http:// or https://.';
  }
  if (e is http.ClientException) return 'Couldn\'t connect: ${e.message}';
  return '$e'.replaceFirst('Exception: ', '');
}

class Credentials {
  final String server, username, password;
  const Credentials(this.server, this.username, this.password);
  String get base => server.trim().replaceAll(RegExp(r'/+$'), '');
}

/// The name Encore gives the server: other apps' "now playing" and "continue from" show it.
final String defaultClientName = isWeb ? 'Encore Web' : (isDesktop ? 'Encore Desktop' : 'Encore');

/// Subsonic / OpenSubsonic API client. Token auth (md5(password + salt)), JSON responses.
class SubsonicClient {
  SubsonicClient(this.creds, {String? clientName, http.Client? httpClient, String? via})
    : clientName = clientName ?? defaultClientName,
      base = via ?? creds.base,
      _http = httpClient ?? newHttpClient(idleTimeout: const Duration(minutes: 2));

  final Credentials creds;

  /// Where requests go: the server's address, or another way to the same server ([via]), e.g. through a USB
  /// cable. Cache keys and saved accounts keep using [Credentials.base], so nothing is downloaded twice.
  final String base;
  final String clientName;
  final http.Client _http;
  static const apiVersion = '1.16.1';
  final _rnd = Random.secure();

  /// Whether this login is known to be refused (a changed password, mostly: loginRefusedProvider). Then only [ping]
  /// still asks the server: every other request would count there as one more wrong password.
  bool Function()? refused;

  /// The server refused the login in answer to something else than [ping].
  void Function()? onRefused;

  /// Anonymous mode: the server is only asked things. What would change something there, or tell it (and through it
  /// your other devices, Discord, Last.fm...) what you're doing, isn't sent. A call that isn't known to only ask
  /// counts as one that changes something, so a new one is held back until it's listed here.
  static bool onlyAsks(String method, [Map<String, dynamic> params = const {}]) => switch (method) {
    // (with fetch the server downloads the songs, and keeps a note of who asked)
    'lookupSongs' => params['fetch'] != true,
    'reportPlayback' => params['state'] == 'stopped', // what was showing goes
    _ => method.startsWith('get') || method.startsWith('search') || _onlyAsk.contains(method),
  };
  static const _onlyAsk = {
    'ping', 'eventStream', 'findSonicPath', 'translateLyrics', 'identifySong', 'jamTime', //
    'deviceBye', 'jamEnd', // goodbyes
  };

  void _notRefused(String method, [Map<String, dynamic> params = const {}]) {
    if (anonymous && !onlyAsks(method, params)) throw SubsonicException(anonymousCode, anonymousRefusal);
    if (method != 'ping' && (refused?.call() ?? false)) throw LoginRefused('Wrong username or password');
  }

  Map<String, String> _auth({String? client}) {
    final salt = List.generate(12, (_) => _rnd.nextInt(36).toRadixString(36)).join();
    final token = md5.convert(utf8.encode(creds.password + salt)).toString();
    return {'u': creds.username, 't': token, 's': salt, 'v': apiVersion, 'c': client ?? clientName, 'f': 'json'};
  }

  Uri url(String method, [Map<String, dynamic> params = const {}, String? client]) {
    final q = <String, dynamic>{..._auth(client: client)};
    params.forEach((k, v) {
      if (v == null) return;
      q[k] = v is List ? v.map((e) => e.toString()).toList() : v.toString();
    });
    return Uri.parse('$base/rest/$method').replace(queryParameters: q);
  }

  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> params = const {},
    String? client,
    Duration timeout = const Duration(seconds: 30),
  ]) => _call(method, params, client, timeout, false);

  /// The same as [call], always as a form POST: for a secret (a token), which shouldn't be in a URL that proxies
  /// and logs keep.
  Future<Map<String, dynamic>> callPost(String method, Map<String, dynamic> params) =>
      _call(method, params, null, const Duration(seconds: 30), true);

  /// A call that sends a file: [bytes] as the body, [params] in the address. The answer as [call] gives it.
  Future<Map<String, dynamic>> callUpload(
    String method,
    Map<String, dynamic> params,
    List<int> bytes, {
    Duration timeout = const Duration(minutes: 10),
  }) async {
    _notRefused(method, params);
    final u = url(method, params);
    final res = await _send(
      u,
      () => _http.post(u, headers: {'Content-Type': 'application/octet-stream'}, body: bytes),
      timeout,
    );
    if (res.statusCode != 200) throw _notOk(res);
    Map<String, dynamic>? r;
    try {
      final body = jsonDecode(utf8.decode(res.bodyBytes));
      if (body is Map && body['subsonic-response'] is Map) r = (body['subsonic-response'] as Map).cast<String, dynamic>();
    } on FormatException {
      r = null;
    }
    if (r == null) throw SubsonicException(0, 'The server didn\'t answer as expected');
    if (r['status'] != 'ok') {
      throw _errorOf(r);
    }
    return r;
  }

  Future<Map<String, dynamic>> _call(
    String method,
    Map<String, dynamic> params,
    String? client,
    Duration timeout,
    bool post,
  ) async {
    _notRefused(method, params);
    final u = url(method, params, client);
    // long requests (a big queue or playlist) go as a form POST (OpenSubsonic formPost); URLs have a size limit
    final res = await _send(
      u,
      () => post || u.query.length > 1800
          ? _http.post(
              u.replace(query: ''),
              headers: {'Content-Type': 'application/x-www-form-urlencoded'},
              body: u.query,
            )
          : _http.get(u),
      timeout,
    );
    if (res.statusCode != 200) throw _notOk(res);
    Map<String, dynamic>? r;
    try {
      final body = jsonFromBytes(res.bodyBytes);
      if (body is Map && body['subsonic-response'] is Map) {
        r = (body['subsonic-response'] as Map).cast<String, dynamic>();
      }
    } on FormatException {
      r = null;
    }
    if (r == null) {
      throw SubsonicException(
        0,
        'That address doesn\'t answer like a Navidrome / Subsonic server. Check the server address.',
      );
    }
    if (r['status'] != 'ok') {
      final e = _errorOf(r);
      if (e is LoginRefused && method != 'ping') onRefused?.call();
      throw e;
    }
    return r;
  }

  /// Sends a request to [u]. When it fails, the error's text carries the address, and with it your login (a
  /// token that works again and again): it's shown in messages and written to the log, so it goes without it.
  Future<http.Response> _send(Uri u, Future<http.Response> Function() send, Duration timeout) async {
    try {
      return await send().timeout(timeout);
    } on http.ClientException catch (e) {
      final at = u.replace(query: '');
      if (e is SocketException) {
        final s = e as SocketException; // (not its own text: http's has the address in it again)
        throw _NoConnection(SocketException(s.message, osError: s.osError, address: s.address, port: s.port), at);
      }
      // A browser never says why a request got no answer (no connection, the server off, or a server that
      // doesn't let pages from another address ask): to the app they're all "can't reach the server".
      if (isWeb) throw _NoConnection(SocketException(e.message), at);
      throw http.ClientException(e.message, at);
    }
  }

  /// Conductor's live updates (`encore.events`): the event stream, as it comes. The login goes in a form POST,
  /// not in an address that proxies log, and the stream stays open until it's cancelled. [device]: this
  /// device's id (its commands come here); [lastEventId]: resume after it. That goes in the form too, not in the
  /// usual Last-Event-ID header: a browser sends a server on another address only the headers it says it takes, and
  /// Conductor hasn't always named that one. Throws when the server won't open one.
  Future<Stream<List<int>>> openEvents({String? device, String? lastEventId}) async {
    _notRefused('eventStream');
    final u = url('eventStream', {'id': device, 'lastEventId': lastEventId});
    final req = http.Request('POST', u.replace(query: ''))
      ..headers['Content-Type'] = 'application/x-www-form-urlencoded'
      ..headers['Accept'] = 'text/event-stream'
      ..body = u.query;
    final http.StreamedResponse res;
    try {
      res = await _http.send(req).timeout(const Duration(seconds: 20));
    } on http.ClientException catch (e) {
      throw http.ClientException(e.message, u.replace(query: '')); // (without the login)
    }
    if (res.statusCode == 200 && (res.headers['content-type'] ?? '').startsWith('text/event-stream')) return res.stream;
    // a Subsonic error (a wrong login, too many streams), or something else answering
    final body = await res.stream.bytesToString().timeout(const Duration(seconds: 10), onTimeout: () => '');
    try {
      final r = (jsonDecode(body) as Map)['subsonic-response'] as Map;
      final e = (r['error'] as Map?) ?? const {};
      throw SubsonicException((e['code'] as num?)?.toInt() ?? 0, '${e['message'] ?? 'No event stream'}');
    } on SubsonicException {
      rethrow;
    } catch (_) {
      throw SubsonicException(0, 'No event stream (the server answered ${res.statusCode})');
    }
  }

  Map<String, dynamic> _m(dynamic v) => v is Map ? v.cast<String, dynamic>() : <String, dynamic>{};
  List<Map<String, dynamic>> _l(dynamic v) =>
      v is List ? v.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList() : const [];

  // ── System ──
  /// Lyrics translated or romanized by the server's AI (music-lookup + Ollama). Can take a minute the first time.
  Future<LyricsTranslation> translateLyrics(String id, List<String> lines, {required String lang, bool romanize = false}) async {
    final r = await call('translateLyrics', {
      'id': id,
      'lang': lang,
      if (romanize) 'mode': 'romanize',
      'line': lines,
    }, null, const Duration(minutes: 5));
    return LyricsTranslation.fromJson((r['lyricsTranslation'] as Map?)?.cast<String, dynamic>() ?? const {});
  }

  Future<Map<String, dynamic>> ping() => call('ping', const {}, null, const Duration(seconds: 15));

  Future<Set<String>> openSubsonicExtensions() async => await askExtensions() ?? {};

  /// The same, or null when there was no telling (see [nothingKnown]): to be asked again.
  Future<Set<String>?> askExtensions() async {
    try {
      final r = await call('getOpenSubsonicExtensions');
      return _l(r['openSubsonicExtensions']).map((e) => e['name'].toString()).toSet();
    } catch (e) {
      return nothingKnown(e) ? null : {};
    }
  }

  Set<String>? _offered;
  DateTime _offeredAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Whether the server offers the extension [name]. Asked once, and again every few minutes (a server is
  /// updated while the app runs); sooner when it named none, which is also what no answer looks like.
  Future<bool> offers(String name) async {
    final had = _offered;
    final keep = had == null || had.isEmpty ? const Duration(minutes: 1) : const Duration(minutes: 10);
    if (had != null && DateTime.now().difference(_offeredAt) < keep) return had.contains(name);
    final now = await openSubsonicExtensions();
    _offeredAt = DateTime.now();
    // (no answer, e.g. the network dropped: what it said before stands)
    if (now.isEmpty && had != null) return had.contains(name);
    _offered = now;
    return now.contains(name);
  }

  // ── Browsing ──
  Future<List<Album>> albumList(
    String type, {
    int size = 50,
    int offset = 0,
    int? fromYear,
    int? toYear,
    String? genre,
    String? client,
  }) async {
    final r = await call('getAlbumList2', {
      'type': type,
      'size': size,
      'offset': offset,
      'fromYear': fromYear,
      'toYear': toYear,
      'genre': genre,
    }, client);
    return _l(_m(r['albumList2'])['album']).map(Album.fromJson).toList();
  }

  Future<Album> album(String id) async => Album.fromJson(_m((await call('getAlbum', {'id': id}))['album']));

  Future<List<Artist>> artists() async {
    final r = await call('getArtists');
    return _l(_m(r['artists'])['index']).expand((i) => _l(i['artist'])).map(Artist.fromJson).toList();
  }

  Future<Artist> artist(String id) async => Artist.fromJson(_m((await call('getArtist', {'id': id}))['artist']));

  Future<ArtistInfo> artistInfo(String id) async {
    try {
      return ArtistInfo.fromJson(_m((await call('getArtistInfo2', {'id': id, 'count': 12}))['artistInfo2']));
    } catch (_) {
      return const ArtistInfo();
    }
  }

  Future<List<Song>> topSongs(String artistName, {int count = 20}) async {
    try {
      final r = await call('getTopSongs', {'artist': artistName, 'count': count});
      return _l(_m(r['topSongs'])['song']).map(Song.fromJson).toList();
    } catch (_) {
      return const [];
    }
  }

  Future<Song> song(String id) async => Song.fromJson(_m((await call('getSong', {'id': id}))['song']));

  Future<List<Genre>> genres() async =>
      _l(_m((await call('getGenres'))['genres'])['genre']).map(Genre.fromJson).toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

  Future<List<Song>> songsByGenre(String genre, {int count = 200, int offset = 0}) async => _l(
    _m((await call('getSongsByGenre', {'genre': genre, 'count': count, 'offset': offset}))['songsByGenre'])['song'],
  ).map(Song.fromJson).toList();

  Future<List<Song>> randomSongs({int size = 50, String? genre, int? fromYear, int? toYear}) async => _l(
    _m(
      (await call('getRandomSongs', {
        'size': size,
        'genre': genre,
        'fromYear': fromYear,
        'toYear': toYear,
      }))['randomSongs'],
    )['song'],
  ).map(Song.fromJson).toList();

  /// Conductor's own "Made for you" (encore.forYou): from the artists you play most and those that go with them,
  /// without AudioMuse-AI.
  Future<List<Song>> forYouMix({int count = 60}) async =>
      _l(_m((await call('getForYou', {'count': count}))['forYou'])['song']).map(Song.fromJson).toList();

  Future<SearchResult> starred() async => SearchResult.fromJson(_m((await call('getStarred2'))['starred2']));

  Future<SearchResult> search(
    String query, {
    int artistCount = 20,
    int albumCount = 30,
    int songCount = 50,
    int offset = 0,
    String? client,
    bool lyrics = true,
  }) async {
    final r = await call('search3', {
      'query': query,
      'artistCount': artistCount,
      'albumCount': albumCount,
      'songCount': songCount,
      'songOffset': offset,
      'albumOffset': offset,
      'artistOffset': offset,
      // Conductor (encore.search) adds the songs that have the words in their lyrics when no name matches:
      // not wanted where those are asked for on their own ([searchLyrics])
      if (!lyrics) 'lyrics': 'false',
    }, client);
    return SearchResult.fromJson(_m(r['searchResult3']));
  }

  /// The songs whose lyrics have the words of [query], each with the line where (Conductor's encore.search).
  Future<List<LyricFind<Song>>> searchLyrics(String query, {int count = 20}) async {
    final r = await call('searchLyrics', {'query': query, 'count': count});
    return [
      for (final m in _l(_m(r['lyricsSearch'])['match']))
        if (m['song'] is Map) LyricFind(Song.fromJson(_m(m['song'])), '${m['line'] ?? ''}'),
    ];
  }

  Future<List<MusicFolder>> musicFolders() async =>
      _l(_m((await call('getMusicFolders'))['musicFolders'])['musicFolder'])
          .map((f) => MusicFolder(f['id'].toString(), (f['name'] ?? '').toString()))
          .toList();

  Future<List<DirEntry>> indexes({String? folderId}) async {
    final r = _m((await call('getIndexes', {'musicFolderId': folderId}))['indexes']);
    return _l(r['index'])
        .expand((i) => _l(i['artist']))
        .map((a) => DirEntry(id: a['id'].toString(), name: (a['name'] ?? '').toString()))
        .toList();
  }

  Future<List<DirEntry>> directory(String id) async {
    final r = _m((await call('getMusicDirectory', {'id': id}))['directory']);
    return _l(r['child']).map((c) {
      final dir = c['isDir'] == true;
      return DirEntry(
        id: c['id'].toString(),
        name: (c['title'] ?? c['name'] ?? '').toString(),
        coverArt: (c['coverArt'] ?? '').toString(),
        isDir: dir,
        song: dir ? null : Song.fromJson(c),
      );
    }).toList();
  }

  // ── Playlists ──
  Future<List<Playlist>> playlists() async =>
      _l(_m((await call('getPlaylists'))['playlists'])['playlist']).map(Playlist.fromJson).toList();

  Future<Playlist> playlist(String id) async =>
      Playlist.fromJson(_m((await call('getPlaylist', {'id': id}))['playlist']));

  Future<Playlist> createPlaylist(String name, List<String> songIds) async =>
      Playlist.fromJson(_m((await call('createPlaylist', {'name': name, 'songId': songIds}))['playlist']));

  Future<void> updatePlaylist(
    String id, {
    String? name,
    String? comment,
    bool? public,
    List<String>? add,
    List<int>? removeIndexes,
  }) => call('updatePlaylist', {
    'playlistId': id,
    'name': name,
    'comment': comment,
    'public': public,
    'songIdToAdd': add,
    'songIndexToRemove': removeIndexes,
  });

  Future<void> deletePlaylist(String id) => call('deletePlaylist', {'id': id});

  // ── Annotation ──
  Future<void> star({String? id, String? albumId, String? artistId}) =>
      call('star', {'id': id, 'albumId': albumId, 'artistId': artistId});
  Future<void> starSongs(List<String> ids) => call('star', {'id': ids});
  Future<void> unstar({String? id, String? albumId, String? artistId}) =>
      call('unstar', {'id': id, 'albumId': albumId, 'artistId': artistId});
  /// How getting these songs you don't have is going (music-lookup); [fetch] first asks for each one on trial.
  /// [ahead]: songs about to play (the queue's next one), for the server to get ready to play at once now
  /// (Conductor 1.15; a server before it doesn't know it, and leaves them as they are).
  Future<LookupReport> lookupSongs(List<String> ids, {bool fetch = false, List<String> ahead = const []}) async =>
      LookupReport.fromJson(_m((await call('lookupSongs', {
        'id': ids,
        if (fetch) 'fetch': true,
        if (ahead.isNotEmpty) 'ahead': ahead,
      }))['lookupSongs']));
  Future<void> setRating(String id, int rating) => call('setRating', {'id': id, 'rating': rating});
  // async, so the future really is a Future<void>: callers fire it with `.catchError((_) {})`, which throws
  // "must return a value of the future's type" on a Future<Map> when the server can't be reached
  Future<void> scrobble(String id, {required bool submission, DateTime? time}) async {
    await call('scrobble', {'id': id, 'submission': submission, if (time != null) 'time': time.millisecondsSinceEpoch});
  }

  // ── Play queue (follows you between devices and Feishin) ──
  Future<(List<Song>, String?, int)> playQueue() async {
    final r = _m((await call('getPlayQueue'))['playQueue']);
    return (
      _l(r['entry']).map(Song.fromJson).toList(),
      r['current']?.toString(),
      (r['position'] as num?)?.toInt() ?? 0,
    );
  }

  Future<void> savePlayQueue(List<String> ids, {String? current, int positionMs = 0}) =>
      call('savePlayQueue', {'id': ids, 'current': current, 'position': positionMs});

  // ── Lyrics ──
  /// [strict]: a server that can't be reached, or can't look just now (the music drive is off), throws (instead of
  /// answering "no lyrics"), so that isn't remembered as the song having none.
  Future<Lyrics> lyrics(Song s, {bool strict = false}) async {
    SubsonicException? trouble; // no answer to go by
    bool isTrouble(SubsonicException e) => e.status >= 500 && e.status != 501;
    var answered = false;
    try {
      final r = await call('getLyricsBySongId', {'id': s.id});
      final list = _l(_m(r['lyricsList'])['structuredLyrics']);
      if (list.isNotEmpty) {
        final synced = list.where((l) => l['synced'] == true);
        return Lyrics.fromStructured(synced.isNotEmpty ? synced.first : list.first);
      }
      answered = true;
    } on SubsonicException catch (e) {
      // an older server without the call: getLyrics below
      if (isTrouble(e)) trouble = e;
    } catch (_) {
      if (strict) rethrow;
    }
    try {
      final r = await call('getLyrics', {'artist': s.artist, 'title': s.title});
      final text = (_m(r['lyrics'])['value'] ?? '').toString();
      if (text.trim().isNotEmpty) return Lyrics.plain(text);
    } on SubsonicException catch (e) {
      if (!answered && isTrouble(e)) trouble ??= e;
    } catch (_) {}
    if (strict && trouble != null) throw trouble;
    return const Lyrics();
  }

  // ── Mixes ──
  /// Sound-alike songs (AudioMuse on the server), falling back to Last.fm-style similar songs.
  Future<List<Song>> similarSongs(String id, {int count = 50}) async {
    try {
      // Navidrome: {"sonicMatch": [{"entry": {song}, "similarity": 0.9}, ...]}; 404 for songs AudioMuse
      // hasn't analysed yet, then the Last.fm-style list below is used.
      final songs = _sonicSongs(await call('getSonicSimilarTracks', {'id': id, 'count': count}));
      if (songs.isNotEmpty) return songs;
    } catch (_) {}
    try {
      final r = await call('getSimilarSongs2', {'id': id, 'count': count});
      return _l(_m(r['similarSongs2'])['song']).map(Song.fromJson).toList();
    } catch (_) {
      return const [];
    }
  }

  /// A path of songs that moves from one sound to another (AudioMuse "bridge").
  Future<List<Song>> sonicPath(String fromId, String toId, {int count = 25}) async {
    try {
      return _sonicSongs(await call('findSonicPath', {'startSongId': fromId, 'endSongId': toId, 'count': count}));
    } catch (_) {
      return const [];
    }
  }

  /// Songs from a sonic-similarity answer: the first list in it, items either {entry: song} or a song.
  List<Song> _sonicSongs(Map<String, dynamic> r) {
    for (final key in ['sonicMatch', 'sonicMatches', 'sonicPath']) {
      var v = r[key];
      if (v is Map) v = v['entry'] ?? v['song'] ?? v['sonicMatch'];
      if (v is List) {
        return _l(v)
            .map((e) => Song.fromJson(e['entry'] is Map ? (e['entry'] as Map).cast<String, dynamic>() : e))
            .where((s) => s.id.isNotEmpty)
            .toList();
      }
    }
    return const [];
  }

  // ── Radio ──
  Future<List<InternetRadio>> radios() async {
    try {
      return _l(_m((await call('getInternetRadioStations'))['internetRadioStations'])['internetRadioStation'])
          .map(InternetRadio.fromJson)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// Tell the server what's playing, paused or stopped and where (OpenSubsonic playbackReport). Encore counts
  /// plays itself, so this only updates "now playing" (Discord status on the laptop, other apps).
  Future<void> reportPlayback(String id, {required String state, required int positionMs, double rate = 1}) => call(
    'reportPlayback',
    {
      'mediaId': id,
      'mediaType': 'song',
      'positionMs': '$positionMs',
      'state': state,
      'playbackRate': '$rate',
      'ignoreScrobble': 'true',
    },
    null,
    const Duration(seconds: 10),
  );

  // ── Podcasts (music-lookup) ──
  Future<List<PodcastChannel>> podcasts() async {
    final r = await call('getPodcasts', {'includeEpisodes': 'false'});
    return _l(_m(r['podcasts'])['channel']).map(PodcastChannel.fromJson).toList();
  }

  /// Your shows with all their episodes (to search them).
  Future<List<PodcastChannel>> podcastsWithEpisodes() async {
    final r = await call('getPodcasts', {'includeEpisodes': 'true'}, null, const Duration(seconds: 60));
    return _l(_m(r['podcasts'])['channel']).map(PodcastChannel.fromJson).toList();
  }

  Future<PodcastChannel?> podcast(String id) async {
    final r = await call('getPodcasts', {'id': id, 'includeEpisodes': 'true'}, null, const Duration(seconds: 60));
    final l = _l(_m(r['podcasts'])['channel']);
    return l.isEmpty ? null : PodcastChannel.fromJson(l.first);
  }

  Future<List<PodcastEpisode>> newestEpisodes({int count = 20}) async {
    final r = await call('getNewestPodcasts', {'count': '$count'});
    return _l(_m(r['newestPodcasts'])['episode']).map(PodcastEpisode.fromJson).toList();
  }

  Future<PodcastEpisode?> podcastEpisode(String id) async {
    final r = await call('getPodcastEpisode', {'id': id});
    final e = r['podcastEpisode'];
    return e is Map ? PodcastEpisode.fromJson(e.cast<String, dynamic>()) : null;
  }

  Future<void> subscribePodcast(String url) =>
      call('createPodcastChannel', {'url': url}, null, const Duration(seconds: 60));
  Future<void> unsubscribePodcast(String id) => call('deletePodcastChannel', {'id': id});
  Future<void> refreshPodcasts() => call('refreshPodcasts');
  Future<void> keepEpisodeOnServer(String id, bool keep) =>
      call(keep ? 'downloadPodcastEpisode' : 'deletePodcastEpisode', {'id': id});

  /// Where you stopped (ms), or played / not played.
  Future<void> podcastProgress(String id, {int? positionMs, bool? played}) => call('setPodcastProgress', {
    'id': id,
    if (positionMs != null) 'position': '$positionMs',
    if (played != null) 'played': '$played',
  });

  /// Add / change / remove a station (Navidrome allows this for admin accounts).
  Future<void> createRadio(String name, String streamUrl, {String homePageUrl = ''}) => call(
    'createInternetRadioStation',
    {'name': name, 'streamUrl': streamUrl, if (homePageUrl.isNotEmpty) 'homepageUrl': homePageUrl},
  );
  Future<void> updateRadio(String id, String name, String streamUrl, {String homePageUrl = ''}) => call(
    'updateInternetRadioStation',
    {'id': id, 'name': name, 'streamUrl': streamUrl, if (homePageUrl.isNotEmpty) 'homepageUrl': homePageUrl},
  );
  Future<void> deleteRadio(String id) => call('deleteInternetRadioStation', {'id': id});

  // ── Discovery (music-lookup on the server): songs you don't have yet, as ⬇ items ──
  Future<List<(String, List<Song>)>> discoveries({bool refresh = false}) async {
    final r = await call('getDiscoveries', {if (refresh) 'refresh': 1}, null, const Duration(seconds: 120));
    return _l(_m(r['discoveries'])['section'])
        .map((sec) => ((sec['name'] ?? '').toString(), _l(sec['song']).map(Song.fromJson).toList()))
        .where((e) => e.$2.isNotEmpty)
        .toList();
  }

  // ── Navidrome's own API (smart playlists): signs in with your login for a short-lived token ──
  String? _ndToken;

  Future<dynamic> _native(String method, String path, [Object? body]) async {
    if (anonymous && method != 'GET') throw SubsonicException(anonymousCode, anonymousRefusal);
    Future<http.Response> send() {
      final u = Uri.parse('$base$path');
      final h = {'Content-Type': 'application/json', if (_ndToken != null) 'x-nd-authorization': 'Bearer $_ndToken'};
      final b = body == null ? null : jsonEncode(body);
      return switch (method) {
        'POST' => _http.post(u, headers: h, body: b),
        'PUT' => _http.put(u, headers: h, body: b),
        'DELETE' => _http.delete(u, headers: h),
        _ => _http.get(u, headers: h),
      }.timeout(const Duration(seconds: 30));
    }

    if (_ndToken == null) await _nativeLogin();
    var r = await send();
    if (r.statusCode == 401) {
      await _nativeLogin(); // the token expired
      r = await send();
    }
    if (r.statusCode >= 300) throw SubsonicException(0, 'Navidrome answered ${r.statusCode}');
    return r.bodyBytes.isEmpty ? null : jsonFromBytes(r.bodyBytes);
  }

  Future<void> _nativeLogin() async {
    final r = await _http
        .post(
          Uri.parse('$base/auth/login'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'username': creds.username, 'password': creds.password}),
        )
        .timeout(const Duration(seconds: 20));
    if (r.statusCode != 200) {
      throw SubsonicException(0, 'Smart playlists need Navidrome (its sign-in answered ${r.statusCode})');
    }
    _ndToken = (jsonDecode(r.body) as Map)['token'] as String?;
  }

  /// A playlist Navidrome fills by itself from rules (Navidrome's smart playlists; stays up to date).
  Future<String> createSmartPlaylist(String name, Map<String, dynamic> rules, {String comment = ''}) async {
    final r = await _native('POST', '/api/playlist', {'name': name, 'comment': comment, 'rules': rules, 'public': false});
    return '${(r as Map)['id']}';
  }

  Future<void> updateSmartPlaylist(String id, String name, Map<String, dynamic> rules) async {
    final cur = (await _native('GET', '/api/playlist/$id')) as Map<String, dynamic>;
    await _native('PUT', '/api/playlist/$id', {...cur, 'name': name, 'rules': rules});
  }

  /// Puts your own picture on a playlist, kept by the server (Navidrome 0.62 and later), so every app shows it.
  /// Throws [CoverRefused] when the server won't keep pictures: not Navidrome, too old, or uploads are off.
  Future<void> setPlaylistImage(String id, List<int> jpeg) => _imageCall(
    () => _http
        .send(
          http.MultipartRequest('POST', Uri.parse('$base/api/playlist/$id/image'))
            ..headers['x-nd-authorization'] = 'Bearer $_ndToken'
            ..files.add(http.MultipartFile.fromBytes('image', jpeg, filename: 'cover.jpg')),
        )
        .timeout(const Duration(seconds: 60)),
  );

  /// Takes your own picture off a playlist: the server goes back to its own (a mix of the album covers).
  Future<void> removePlaylistImage(String id) => _imageCall(
    () => _http
        .send(
          http.Request('DELETE', Uri.parse('$base/api/playlist/$id/image'))
            ..headers['x-nd-authorization'] = 'Bearer $_ndToken',
        )
        .timeout(const Duration(seconds: 30)),
  );

  Future<void> _imageCall(Future<http.StreamedResponse> Function() send) async {
    if (anonymous) throw SubsonicException(anonymousCode, anonymousRefusal);
    try {
      if (_ndToken == null) await _nativeLogin();
    } on SubsonicException {
      throw CoverRefused("This server doesn't keep playlist pictures");
    }
    var r = await send();
    if (r.statusCode == 401) {
      await r.stream.drain<void>();
      await _nativeLogin(); // the token expired
      r = await send();
    }
    final body = await r.stream.bytesToString();
    if (r.statusCode < 300) return;
    if (r.statusCode == 403 && body.contains('disabled')) {
      throw CoverRefused('Picture uploads are turned off on this server');
    }
    if (r.statusCode == 403) throw SubsonicException(403, 'Only the owner can change this playlist');
    // 404 / 405: an older Navidrome without picture uploads (or not Navidrome's own API at all)
    if (r.statusCode == 404 || r.statusCode == 405) throw CoverRefused("This server doesn't keep playlist pictures");
    throw SubsonicException(0, 'Navidrome answered ${r.statusCode}');
  }

  /// The rules of a smart playlist, or null for an ordinary one.
  Future<Map<String, dynamic>?> playlistRules(String id) async {
    final r = (await _native('GET', '/api/playlist/$id')) as Map<String, dynamic>;
    final rules = r['rules'];
    return rules is Map && rules.isNotEmpty ? rules.cast<String, dynamic>() : null;
  }

  /// The real folders on disk under [path] (music-lookup's getFolder); null without it.
  Future<List<DirEntry>?> realFolder(String path) async {
    try {
      final r = await call('getFolder', {'path': path});
      if (r['folder'] is! Map) return null; // not music-lookup
      final f = _m(r['folder']);
      return [
        for (final d in _l(f['dir']))
          DirEntry(id: 'path:${d['path']}', name: '${d['name']}', coverArt: '${d['coverArt'] ?? ''}'),
        for (final s in _l(f['song']))
          DirEntry(id: '${s['id']}', name: '${s['title']}', isDir: false, song: Song.fromJson(s)),
      ];
    } catch (_) {
      return null;
    }
  }

  /// Your listening for a week / month / year (offset 1 = the one before) or all time (music-lookup).
  Future<ListeningStats> listeningStats(String period, {int offset = 0}) async {
    final r = await call('getListeningStats', {'period': period, 'offset': offset});
    return ListeningStats.fromJson(_m(r['listeningStats']));
  }

  /// The year (or month) in review (music-lookup's getListeningReview).
  Future<ListeningReview> listeningReview(String period, {int offset = 0}) async {
    final r = await call('getListeningReview', {'period': period, 'offset': offset}, null, const Duration(seconds: 60));
    return ListeningReview.fromJson(_m(r['listeningReview']));
  }

  /// Your mixes (music-lookup's mixes.py): Discover Weekly, Release Radar, Daily mixes, Daylist.
  Future<Mixes> mixes() async => Mixes.fromJson(_m((await call('getMixes'))['mixes']));

  Future<void> setMix(String kind, bool on) => call('setMix', {'kind': kind, 'enabled': on});

  Future<void> refreshMix(String kind) => call('refreshMix', {'kind': kind});

  /// Automix: what the server measured of these songs (music-lookup's getMixInfo); songs not measured yet are
  /// left out (and measured first).
  Future<Map<String, MixInfo>> mixInfo(List<String> ids) async {
    final r = await call('getMixInfo', {'id': ids}, null, const Duration(seconds: 10));
    return {
      for (final s in _l(_m(r['mixInfo'])['song']))
        if (s['id'] != null) '${s['id']}': MixInfo.fromJson(s),
    };
  }

  /// Concerts near you (music-lookup's concerts.py).
  Future<Concerts> concerts() async => Concerts.fromJson(_m((await call('getConcerts'))['concerts']));

  /// "What's playing?": a short recording (any format) recognised among your songs (music-lookup's
  /// identifySong). The answer as the server gives it ({found, song, offset} or {found: false, indexing}).
  Future<Map<String, dynamic>> identifySong(List<int> audio) async {
    final res = await _http
        .post(url('identifySong'), headers: {'Content-Type': 'application/octet-stream'}, body: audio)
        .timeout(const Duration(seconds: 60));
    if (res.statusCode == 404) throw SubsonicException(70, 'Server answered 404');
    if (res.statusCode != 200) throw SubsonicException(0, 'Server answered ${res.statusCode}');
    final r = (jsonFromBytes(res.bodyBytes) as Map)['subsonic-response'] as Map? ?? const {};
    if (r['status'] != 'ok') {
      final e = (r['error'] as Map?) ?? const {};
      throw SubsonicException((e['code'] as num?)?.toInt() ?? 0, '${e['message'] ?? 'failed'}');
    }
    return _m(r['songIdentification']);
  }

  /// The DJ's line before [next] (music-lookup's getDjLine); null when the server's AI is off.
  Future<DjLine?> djLine({String? prev, required String next, String lang = 'en'}) async {
    final r = await call('getDjLine', {'next': next, 'prev': ?prev, 'lang': lang}, null, const Duration(seconds: 45));
    return DjLine.fromJson(_m(r['djLine']));
  }

  Uri djAudioUrl(String id) => url('djAudio', {'id': id});

  Future<List<Song>> songDiscoveries(String id, {int count = 30}) async {
    try {
      final r = await call('getSongDiscoveries', {'id': id, 'count': count}, null, const Duration(seconds: 60));
      return _l(_m(r['songDiscoveries'])['song']).map(Song.fromJson).toList();
    } catch (_) {
      return const [];
    }
  }

  // ── AudioMuse-AI recommendations (through music-lookup on the server: /rest/audiomuse/<endpoint>) ──
  Future<dynamic> audiomuse(
    String endpoint, {
    Map<String, dynamic> query = const {},
    Map<String, dynamic>? body,
  }) async {
    final u = url('audiomuse/$endpoint', query);
    final res = await _send(
      u,
      () => body == null
          ? _http.get(u)
          : _http.post(u, headers: {'Content-Type': 'application/json'}, body: jsonEncode(body)),
      const Duration(seconds: 90),
    );
    if (res.statusCode == 404) throw SubsonicException(404, 'Your server doesn\'t offer AI recommendations');
    if (res.statusCode == 401) throw SubsonicException(40, 'Wrong username or password');
    final data = res.bodyBytes.isEmpty ? null : jsonFromBytes(res.bodyBytes);
    if (res.statusCode != 200) {
      throw SubsonicException(
        res.statusCode,
        (data is Map ? data['error'] ?? data['message'] : null)?.toString() ??
            'AI recommendations failed (${res.statusCode})',
      );
    }
    return data;
  }

  /// Whether the server offers AudioMuse-AI's recommendations: one without them (Navidrome, Conductor with no
  /// audiomuse_url) answers 404, which [audiomuse] turns into "doesn't offer AI recommendations". Can't tell
  /// (no answer, another error): true, so a passing problem hides nothing.
  Future<bool> offersAudiomuse() async {
    try {
      await audiomuse('sonic_fingerprint/generate', query: {'n': 1});
      return true;
    } on SubsonicException catch (e) {
      return e.code != 404;
    } catch (_) {
      return true;
    }
  }

  // ── Media URLs ──
  /// Why a song won't stream: the server's error message, or null when it does stream.
  Future<String?> streamProblem(String id) async {
    try {
      final r = await _http
          .get(streamUrl(id), headers: {'Range': 'bytes=0-1023'})
          .timeout(const Duration(seconds: 15));
      final type = r.headers['content-type'] ?? '';
      if (r.statusCode < 300 && !type.contains('json') && !type.contains('xml') && !type.contains('html')) return null;
      try {
        final j = jsonFromBytes(r.bodyBytes) as Map<String, dynamic>;
        return '${((j['subsonic-response'] as Map?)?['error'] as Map?)?['message'] ?? 'error ${r.statusCode}'}';
      } catch (_) {
        return 'error ${r.statusCode}';
      }
    } catch (_) {
      return null; // can't reach it at all: that's the offline case, handled elsewhere
    }
  }

  /// [hold]: a song you don't have that's on its way: silence until it arrives (music-lookup), not the preview.
  /// [instant] with it: the song itself at once where the server can play it while it downloads it (Conductor's
  /// instant play), else that silence. A server that doesn't know it gives the silence.
  Uri streamUrl(String id, {String? format, int? maxBitRate, bool hold = false, bool instant = false}) => url('stream', {
    'id': id,
    if (hold) 'hold': true,
    if (instant) 'instant': true,
    if (format != null && format != 'raw') 'format': format,
    if (maxBitRate != null && maxBitRate > 0) 'maxBitRate': maxBitRate,
  });

  Uri downloadUrl(String id) => url('download', {'id': id});

  Uri coverUrl(String coverArt, {int size = 600}) => url('getCoverArt', {'id': coverArt, 'size': size});

  void close() => _http.close();
}
