// A pretend Navidrome for the phone UI tests (test/phone): made-up artists, albums, playlists and podcasts, answered
// through a MockClient so the real SubsonicClient and screens run unchanged.
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:http/testing.dart';

/// Where made-up cover pictures are (phone_rig.dart's makeCovers), or empty: covers then draw their placeholder.
var coverFolder = '';
String cover(int i) => coverFolder.isEmpty ? '' : 'file:$coverFolder/${i % coverCount}.png';
const coverCount = 40;

const _artistNames = [
  'Marisol Vega',
  'The Lantern Hours',
  'Kofi Mensah-Achterberg',
  'Northbound Static',
  'Ilse Johansson',
  'Paper Satellites',
  'Dr. Ambrose & The Midnight Orchestra of Unreasonably Long Names',
  'Yuki Tanabe',
  'Low Tide Choir',
  'Ravel Okonkwo',
  'Glass Harbour',
  'Ana Lucía Ferreira',
];

const _albumNames = [
  'Salt & Static',
  'Weathervane',
  'Everything I Meant to Say Before the Lights Came Up (Deluxe Anniversary Edition)',
  'Night Ferry',
  'Copper Rain',
  'Small Hours',
  'Orbit of the Quiet Moon',
  'Fieldnotes',
  'Harbour Lights',
  'The Long Way Round',
  'Blue Season',
  'Afterglow / Undertow',
  'Paper Houses',
  'Lumen',
  'Northern Lines',
  'Echo Chamber Music',
  'Sundial',
  'Velvet Hour',
];

const _songWords = [
  'Lighthouse',
  'Coming Home Again',
  'Paper Moon',
  'A Song for the Ones Who Stayed Up Waiting Until the Morning Came (Extended Mix)',
  'Gravity',
  'Undertow',
  'Glasshouse',
  'Slow Burn',
  'Neon Rivers',
  'Satellite Heart',
  'Late Bloom',
  'Static on the Line',
  'Wildflower',
  'Over the Water',
  'Ghosts in the Hallway',
  'Hold Still',
];

Map<String, dynamic> artistJson(int i) => {
  'id': 'ar$i',
  'name': _artistNames[i % _artistNames.length],
  'coverArt': cover(20 + i),
  'albumCount': 1 + i % 4,
};

int albumArtist(int a) => a % _artistNames.length;

Map<String, dynamic> songJson(int album, int track) {
  final a = albumArtist(album);
  return {
    'id': 's$album-$track',
    'title': _songWords[(album * 3 + track) % _songWords.length],
    'album': _albumNames[album % _albumNames.length],
    'albumId': 'al$album',
    'artist': _artistNames[a],
    'artistId': 'ar$a',
    'coverArt': cover(album),
    'track': track + 1,
    'discNumber': 1,
    'year': 2008 + album % 17,
    'duration': 150 + (album * 37 + track * 53) % 240,
    'suffix': 'flac',
    'bitRate': 1011,
    'genre': _genres[album % _genres.length],
    'playCount': (album * 7 + track * 3) % 40,
    if ((album + track) % 5 == 0) 'starred': '2025-01-01T00:00:00Z',
  };
}

Map<String, dynamic> albumJson(int i, {bool songs = false}) => {
  'id': 'al$i',
  'name': _albumNames[i % _albumNames.length],
  'artist': _artistNames[albumArtist(i)],
  'artistId': 'ar${albumArtist(i)}',
  'coverArt': cover(i),
  'year': 2008 + i % 17,
  'genre': _genres[i % _genres.length],
  'songCount': 8 + i % 6,
  'duration': 2400 + i * 97,
  'playCount': i * 11,
  'created': '2025-0${1 + i % 9}-1${i % 9}T10:00:00Z',
  if (songs) 'song': [for (var t = 0; t < 8 + i % 6; t++) songJson(i, t)],
};

const _genres = ['Indie Folk', 'Electronic', 'Jazz', 'Ambient', 'Alternative Rock', 'Soul', 'Classical', 'Hip-Hop'];

const playlistNames = [
  'Morning Coffee',
  'Deep Focus',
  'Road Trip 2025 — the long version with every song anyone asked for',
  'Rainy Sunday',
  'Workout',
  'Late Night Drive',
  'Dinner Party',
  'Liked from Radio',
];

Map<String, dynamic> playlistJson(int i, {bool songs = false}) {
  final entries = [for (var k = 0; k < 14; k++) songJson((i * 5 + k) % 18, k % 8)];
  return {
    'id': 'pl$i',
    'name': playlistNames[i % playlistNames.length],
    'comment': i == 0 ? 'Gentle songs to start the day' : '',
    'owner': 'demo',
    'public': i.isEven,
    'songCount': entries.length,
    'duration': entries.fold<int>(0, (n, s) => n + (s['duration'] as int)),
    'coverArt': cover(30 + i),
    'changed': '2026-10-0${1 + i % 9}T12:00:00Z',
    if (songs) 'entry': entries,
  };
}

Map<String, dynamic> episodeJson(int ch, int e) => {
  'id': 'ep$ch-$e',
  'channelId': 'pc$ch',
  'title': e == 1
      ? 'Episode ${120 - e}: Why every city sounds different at night, and what that tells us about ourselves'
      : 'Episode ${120 - e}: ${_songWords[(ch + e) % _songWords.length]}',
  'description': 'A conversation about sound, memory and the places we listen. With a guest from the field.',
  'publishDate': '2026-11-${(20 - e).toString().padLeft(2, '0')}T06:00:00Z',
  'duration': 1800 + e * 240,
  'coverArt': cover(10 + ch),
  'status': 'completed',
  'streamId': 'st$ch-$e',
};

const _shows = ['The Listening Room', 'Field Recordings Weekly', 'Liner Notes', 'Half-Speed Mastering'];

Map<String, dynamic> channelJson(int i, {bool episodes = false}) => {
  'id': 'pc$i',
  'url': 'https://example.com/feed$i.xml',
  'title': _shows[i % _shows.length],
  'author': _artistNames[(i + 3) % _artistNames.length],
  'description': 'Stories about music and the people who make it, every week.',
  'coverArt': cover(10 + i),
  'status': 'completed',
  'unplayed': i == 0 ? 3 : 0,
  'episodeCount': 6,
  'episode': [if (episodes) for (var e = 0; e < 6; e++) episodeJson(i, e)],
};

/// 'normal', 'empty' (a new server: nothing in it) or 'error' (every request fails).
var serverMode = 'normal';

/// What the pretend server says it is (the ping's `type`): 'navidrome', or 'conductor'.
var serverType = 'navidrome';

/// The pretend server keeps a picture and a name for each account (Conductor's `encore.account`).
var serverProfiles = false;

/// What it keeps: username -> {'displayName': ..., 'avatar': token}. Emptied by [resetProfiles].
final profiles = <String, Map<String, String>>{};

/// The pictures sent with setAvatar, in order, and every call of the encore.account kind (method + query).
final avatarsSent = <List<int>>[];
final profileCalls = <String>[];

void resetProfiles({bool on = false, Map<String, Map<String, String>> start = const {}}) {
  serverProfiles = on;
  profiles
    ..clear()
    ..addAll({for (final e in start.entries) e.key: {...e.value}});
  avatarsSent.clear();
  profileCalls.clear();
}

/// The people with an account on the pretend server.
const fakePeople = ['demo', 'kids', 'ann'];

Map<String, dynamic> _userJson(String u) => {
  'username': u,
  'adminRole': serverFixes || (u == 'demo' && (serverProfiles || fakeAdmin)),
  'ownLibrary': false,
  if (serverProfiles) ...{'displayName': profiles[u]?['displayName'] ?? '', 'avatar': profiles[u]?['avatar'] ?? ''},
};

var _avatarCount = 0;

/// The encore.account calls, as Conductor answers them (docs/api/encore.account.md): null for any other call.
http.Response? _profileCall(http.Request req, String method, Map<String, String> q) {
  if (!{'setAvatar', 'deleteAvatar', 'setProfile', 'getAvatar'}.contains(method)) return null;
  if (!serverProfiles) return null; // an older server: the calls aren't there (an empty answer below)
  profileCalls.add('$method ${[for (final e in q.entries) if (!{'u', 't', 's', 'v', 'c', 'f'}.contains(e.key)) '${e.key}=${e.value}'].join('&')}'.trim());
  http.Response failed(int code, String message) => http.Response(
    jsonEncode({'subsonic-response': {'status': 'failed', 'version': '1.16.1', 'error': {'code': code, 'message': message}}}),
    200,
  );
  http.Response user(String u) => http.Response(
    jsonEncode({'subsonic-response': {'status': 'ok', 'version': '1.16.1', 'type': serverType, 'user': _userJson(u)}}),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
  final me = q['u'] ?? 'demo';
  final who = q['username'] ?? me;
  if (!fakePeople.contains(who)) return failed(70, 'User not found');
  final admin = me == 'demo';
  switch (method) {
    case 'getAvatar':
      return http.Response.bytes(fakeAvatarPng(who), 200, headers: {'content-type': 'image/png'});
    case 'setAvatar':
      if (q.containsKey('username') && who != me) return failed(50, "You can only choose your own picture");
      final bytes = req.bodyBytes;
      if (bytes.length > 8 << 20) return http.Response('The picture is too large (8 MB at most)', 413);
      final jpeg = bytes.length > 3 && bytes[0] == 0xFF && bytes[1] == 0xD8;
      final png = bytes.length > 3 && bytes[0] == 0x89 && bytes[1] == 0x50;
      if (!jpeg && !png) return failed(10, 'The picture must be JPEG, PNG or WebP');
      avatarsSent.add(bytes);
      profiles.putIfAbsent(who, () => {})['avatar'] = 'tok${++_avatarCount}';
      return user(who);
    case 'deleteAvatar':
      if (who != me && !admin) return failed(50, 'Only an admin can take away someone else\'s picture');
      profiles.putIfAbsent(who, () => {})['avatar'] = '';
      return user(who);
    default: // setProfile
      if (who != me && !admin) return failed(50, 'Only an admin can change someone else\'s name');
      final name = q['displayName'];
      if (name == null) return user(who); // nothing to change
      if (name.trim().length > 64) return failed(10, 'The name is too long (64 characters at most)');
      profiles.putIfAbsent(who, () => {})['displayName'] = name.trim();
      return user(who);
  }
}

/// A made-up picture for [user]: two colours and a circle, different for each person.
List<int> fakeAvatarPng(String user) {
  final h = user.codeUnits.fold<int>(7, (a, b) => (a * 31 + b) % 360);
  final im = img.Image(width: 96, height: 96);
  for (var y = 0; y < 96; y++) {
    for (var x = 0; x < 96; x++) {
      final inside = (x - 48) * (x - 48) + (y - 38) * (y - 38) < 18 * 18 ||
          ((x - 48) * (x - 48)) / (34 * 34) + ((y - 100) * (y - 100)) / (36 * 36) < 1;
      final t = (x + y) / 192;
      im.setPixelRgb(
        x,
        y,
        inside ? 240 : (80 + 120 * t + h) % 256 ~/ 1,
        inside ? 214 : (140 - 60 * t) ~/ 1,
        inside ? 190 : (120 + h ~/ 3) % 256,
      );
    }
  }
  return img.encodePng(im);
}

/// The server says what it's getting (Conductor's encore.requests): a song looking, one downloading, one arrived.
var serverGets = false;

/// The server changes songs' details (Conductor's encore.tags), you're one of its admins, and a song that wasn't
/// found can be settled by hand (encore.requests version 2).
var serverFixes = false;

const _badTitle = '07 - The Beatles - Hey Jude (Official Video)';

Map<String, dynamic> _request(String id, String title, String state, {double progress = 0, String? songId}) => {
  'id': id, 'type': 'song', 'title': title, 'artist': _artistNames[1], 'album': '', 'duration': 200,
  'state': state, 'progress': progress, 'reasons': ['heart'], 'users': ['me'], 'trial': false, 'kept': true,
  'asked': '2026-11-23T10:00:00Z', 'actions': [], 'songId': ?songId,
  if (songId != null) 'arrived': '2026-11-23T11:00:00Z',
};

/// Playlists that change, for tests of making and editing them: while it's set, the playlist calls are answered
/// from it (and change it) in place of the made-up ones above, which never change. Every change is in [writes].
FakePlaylists? playlistStore;

class FakePlaylist {
  FakePlaylist(
    this.id,
    this.name,
    this.songs, {
    this.comment = '',
    this.public = false,
    this.owner = 'demo',
    Set<String>? missing,
    List<String>? pending,
  }) : missing = missing ?? {},
       pending = pending ?? [];
  final String id;
  String name, comment, owner;
  bool public;

  /// The playlist's entries: song ids, as songJson makes them (`s<album>-<track>`).
  final List<String> songs;

  /// Entries whose file is missing: kept, but not listed and not counted (as Conductor does).
  final Set<String> missing;

  /// ⬇ songs on their way (dz- ids): listed after the entries, not entries themselves.
  final List<String> pending;

  /// Its songs can't be changed by hand (a smart playlist).
  bool readonly = false;

  /// What getPlaylist lists, in order: the entries that aren't missing.
  List<String> get shown => [for (final id in songs) if (!missing.contains(id)) id];
}

/// Pretend playlists that change, answered the way Conductor does (src/api/userdata.rs): updatePlaylist counts
/// songIndexToRemove against the listed songs as they were before that call's songIdToAdd, skips missing ones and
/// keeps them; a dz- song added is a new download request; createPlaylist with playlistId replaces every entry
/// (missing ones too).
class FakePlaylists {
  FakePlaylists([Iterable<FakePlaylist> start = const []]) {
    for (final p in start) {
      lists[p.id] = p;
    }
  }
  final lists = <String, FakePlaylist>{};

  /// The ones that are your mixes (made anew by the server).
  final mixes = <String>{};

  /// Every change, as 'update pl1 -[2] +[s1-1]', 'replace pl1', 'create name', 'delete pl1', 'request dz-t-9'.
  final writes = <String>[];

  /// The next changes fail (the server answers an error) and change nothing.
  var failWrites = false;

  /// Runs just before the next getPlaylist answers (someone else changing it meanwhile), then is forgotten.
  void Function()? beforeNextRead;
  var _next = 100;

  /// A song's made-up details from its id.
  static Map<String, dynamic> song(String id) {
    final m = RegExp(r'^s(\d+)-(\d+)$').firstMatch(id);
    if (id.startsWith('dz-')) return {'id': id, 'title': 'Coming $id', 'artist': 'Someone'};
    return m == null ? {'id': id, 'title': id} : songJson(int.parse(m[1]!), int.parse(m[2]!));
  }

  Map<String, dynamic> json(FakePlaylist p, {bool songs = false}) => {
    'id': p.id,
    'name': p.name,
    'comment': p.comment,
    'owner': p.owner,
    'public': p.public,
    'readonly': p.readonly,
    'songCount': p.shown.length + p.pending.length,
    'duration': (p.shown.length + p.pending.length) * 200,
    'coverArt': '',
    if (songs) 'entry': [for (final id in [...p.shown, ...p.pending]) song(id)],
  };

  static const _writes = {'createPlaylist', 'updatePlaylist', 'deletePlaylist'};

  /// [all]: every value of each parameter (a playlist's songs come as songId=…&songId=…). Null: not a playlist call.
  Map<String, dynamic>? answer(String method, Map<String, List<String>> all) {
    String? one(String k) => all[k]?.firstOrNull;
    if (failWrites && _writes.contains(method)) throw const FakeServerError('The server had a problem');
    switch (method) {
      case 'getPlaylists':
        return {
          'playlists': {'playlist': [for (final p in lists.values) json(p)]},
        };
      case 'getPlaylist':
        final change = beforeNextRead;
        beforeNextRead = null;
        change?.call();
        final p = lists[one('id')];
        return p == null ? {} : {'playlist': json(p, songs: true)};
      case 'createPlaylist':
        final songs = all['songId'] ?? const [];
        final id = one('playlistId');
        writes.add(id == null ? 'create ${one('name')}' : 'replace $id');
        for (final s in songs.where((s) => s.startsWith('dz-'))) {
          writes.add('request $s');
        }
        if (id != null) {
          final p = lists[id]!;
          p.songs
            ..clear()
            ..addAll(songs.where((s) => !s.startsWith('dz-')));
          p.missing.clear();
          return {'playlist': json(p, songs: true)};
        }
        final p = FakePlaylist('pl${_next++}', one('name') ?? '', [...songs]);
        lists[p.id] = p;
        return {'playlist': json(p, songs: true)};
      case 'updatePlaylist':
        final p = lists[one('playlistId')]!;
        if (one('name') case final n?) p.name = n;
        if (one('comment') case final c?) p.comment = c;
        if (one('public') case final v?) p.public = v == 'true';
        final remove = [for (final i in all['songIndexToRemove'] ?? const <String>[]) int.parse(i)];
        final add = all['songIdToAdd'] ?? const <String>[];
        if (remove.isNotEmpty || add.isNotEmpty) {
          final keep = <String>[];
          var place = 0;
          for (final id in p.songs) {
            if (p.missing.contains(id)) {
              keep.add(id);
              continue;
            }
            if (!remove.contains(place)) keep.add(id);
            place++;
          }
          for (final s in add) {
            if (s.startsWith('dz-')) {
              writes.add('request $s');
              if (!p.pending.contains(s)) p.pending.add(s);
            } else {
              keep.add(s);
            }
          }
          p.songs
            ..clear()
            ..addAll(keep);
        }
        writes.add('update ${p.id}${remove.isEmpty ? '' : ' -$remove'}${add.isEmpty ? '' : ' +$add'}');
        return {};
      case 'deletePlaylist':
        lists.remove(one('id'));
        writes.add('delete ${one('id')}');
        return {};
    }
    return null;
  }
}

/// Thrown by a pretend answer to have the server say "failed" with [message].
class FakeServerError {
  const FakeServerError(this.message);
  final String message;
}

/// Whether the signed-in account is an admin (getUser's adminRole).
var fakeAdmin = false;

/// Answers for each Subsonic method. Unknown methods get an empty "ok".
Map<String, dynamic> answer(String method, Map<String, String> q, [Map<String, List<String>>? all]) {
  if (serverMode == 'empty' && method != 'ping') return {};
  if (playlistStore?.answer(method, all ?? {for (final e in q.entries) e.key: [e.value]}) case final a?) return a;
  switch (method) {
    case 'ping':
      return {};
    case 'getAlbumList2':
      final type = q['type'] ?? '';
      final size = int.tryParse(q['size'] ?? '') ?? 30;
      final shift = switch (type) { 'newest' => 3, 'frequent' => 7, 'recent' => 11, 'random' => 5, _ => 0 };
      return {
        'albumList2': {
          'album': [for (var i = 0; i < size.clamp(0, 18); i++) albumJson((i + shift) % 18)],
        },
      };
    case 'getAlbum':
      final i = int.tryParse((q['id'] ?? 'al0').substring(2)) ?? 0;
      return {'album': albumJson(i, songs: true)};
    case 'getArtists':
      return {
        'artists': {
          'index': [
            {'name': 'A', 'artist': [for (var i = 0; i < _artistNames.length; i++) artistJson(i)]},
          ],
        },
      };
    case 'getArtist':
      final i = int.tryParse((q['id'] ?? 'ar0').substring(2)) ?? 0;
      return {
        'artist': {
          ...artistJson(i),
          'album': [for (var a = 0; a < 18; a++) if (albumArtist(a) == i) albumJson(a)],
        },
      };
    case 'getArtistInfo2':
      return {
        'artistInfo2': {
          'biography':
              'Formed in a converted boathouse, they spent a decade playing small rooms up and down the coast before '
              'their third record found a wider audience. Their songs mix field recordings, brass and close harmonies.',
          'similarArtist': [for (var i = 1; i < 7; i++) artistJson(i)],
        },
      };
    case 'getTopSongs':
      return {
        'topSongs': {'song': [for (var t = 0; t < 10; t++) songJson(t % 3, t)]},
      };
    case 'getPlaylists':
      return {
        'playlists': {'playlist': [for (var i = 0; i < playlistNames.length; i++) playlistJson(i)]},
      };
    case 'getPlaylist':
      final i = int.tryParse((q['id'] ?? 'pl0').substring(2)) ?? 0;
      return {'playlist': playlistJson(i, songs: true)};
    case 'getStarred2':
      return {
        'starred2': {
          'song': [for (var k = 0; k < 20; k++) songJson(k % 18, k % 8)],
          'album': [for (var i = 0; i < 6; i++) albumJson(i)],
          'artist': [for (var i = 0; i < 4; i++) artistJson(i)],
        },
      };
    case 'search3':
      final query = (q['query'] ?? '').replaceAll('"', '');
      if (query.isEmpty) {
        return {
          'searchResult3': {'song': [for (var k = 0; k < 40; k++) songJson(k % 18, k % 8)]},
        };
      }
      return {
        'searchResult3': {
          'artist': [artistJson(0), artistJson(5), artistJson(9)],
          'album': [for (var i = 0; i < 8; i++) albumJson(i)],
          'song': [for (var k = 0; k < 12; k++) songJson(k % 18, k % 8)],
        },
      };
    case 'getGenres':
      return {
        'genres': {
          'genre': [
            for (var i = 0; i < _genres.length; i++) {'value': _genres[i], 'songCount': 40 + i * 13, 'albumCount': 3 + i},
          ],
        },
      };
    case 'getSongsByGenre':
      return {
        'songsByGenre': {'song': [for (var k = 0; k < 20; k++) songJson(k % 18, k % 8)]},
      };
    case 'getRandomSongs':
      return {
        'randomSongs': {'song': [for (var k = 0; k < 20; k++) songJson((k * 5) % 18, k % 8)]},
      };
    case 'getSimilarSongs2':
    case 'getSimilarSongs':
      return {
        method == 'getSimilarSongs2' ? 'similarSongs2' : 'similarSongs': {
          'song': [for (var k = 0; k < 12; k++) songJson((k * 3) % 18, k % 8)],
        },
      };
    case 'getPodcasts':
      final id = q['id'];
      return {
        'podcasts': {
          'channel': [
            for (var i = 0; i < _shows.length; i++)
              if (id == null || id == 'pc$i') channelJson(i, episodes: id != null || q['includeEpisodes'] == 'true'),
          ],
        },
      };
    case 'getNewestPodcasts':
      return {
        'newestPodcasts': {'episode': [for (var e = 0; e < 6; e++) episodeJson(e % 4, e)]},
      };
    case 'getInternetRadioStations':
      return {
        'internetRadioStations': {
          'internetRadioStation': [
            for (final (i, n) in ['Harbour FM', 'Jazz Lounge 24/7', 'Night Shift Ambient — commercial-free'].indexed)
              {'id': 'r$i', 'name': n, 'streamUrl': 'https://example.com/r$i', 'homePageUrl': 'https://example.com'},
          ],
        },
      };
    case 'getMusicFolders':
      return {
        'musicFolders': {
          'musicFolder': [
            {'id': 1, 'name': 'Music'},
          ],
        },
      };
    case 'getIndexes':
      return {
        'indexes': {
          'index': [
            {'name': 'A', 'artist': [for (var i = 0; i < 8; i++) {'id': 'd$i', 'name': _artistNames[i]}]},
          ],
        },
      };
    case 'getMusicDirectory':
      return {
        'directory': {
          'id': q['id'],
          'name': 'Folder',
          'child': [for (var i = 0; i < 6; i++) {'id': 'dd$i', 'title': _albumNames[i], 'isDir': true, 'coverArt': cover(i)}],
        },
      };
    case 'getLyricsBySongId':
      return {
        'lyricsList': {
          'structuredLyrics': [
            {
              'synced': true,
              'lang': 'eng',
              'line': [
                for (var i = 0; i < 24; i++)
                  {
                    'start': i * 4000,
                    'value': [
                      'The harbour lights are low tonight',
                      'And every boat is coming home',
                      'I kept the window open wide',
                      'So you would never walk alone',
                    ][i % 4],
                  },
              ],
            },
          ],
        },
      };
    case 'getMixes':
      return {
        'mixes': {
          'kind': [
            {'kind': 'daily', 'enabled': true},
            {'kind': 'discover', 'enabled': true},
          ],
          'mix': [
            for (var i = 0; i < 5; i++)
              if (playlistStore?.mixes.contains('pl$i') ?? true) {
                'kind': i == 0 ? 'discover' : 'daily',
                'playlistId': 'pl$i',
                'name': i == 0 ? 'Discover Weekly' : 'Daily Mix $i',
                'comment': '${_artistNames[i]}, ${_artistNames[i + 1]} and more',
                'coverArt': cover(30 + i),
              },
          ],
        },
      };
    case 'getConcerts':
      return {
        'concerts': {
          'city': 'Lisbon',
          'source': 'MusicBrainz',
          'show': [
            for (var i = 0; i < 6; i++)
              {
                'artist': _artistNames[i],
                'date': '2026-12-${(5 + i * 3).toString().padLeft(2, '0')}',
                'venue': i == 2 ? 'Coliseu dos Recreios — Grande Sala (standing only)' : 'Musicbox',
                'city': 'Lisbon',
                'url': 'https://example.com/show$i',
                'first': 1,
              },
          ],
        },
      };
    case 'getListeningStats':
    case 'getListeningReview':
      return {
        method == 'getListeningStats' ? 'listeningStats' : 'listeningReview': {
          'period': q['period'] ?? 'month',
          'plays': 1284,
          'minutes': 4410,
          'songs': 612,
          'artistCount': 143,
          'albumCount': 201,
          'newArtists': 18,
          'from': DateTime(2026, 11, 1).millisecondsSinceEpoch,
          'to': DateTime(2026, 11, 30).millisecondsSinceEpoch,
          'song': [for (var k = 0; k < 10; k++) {...songJson(k, k % 8), 'plays': 40 - k * 3}],
          'artist': [for (var i = 0; i < 10; i++) {...artistJson(i), 'plays': 90 - i * 7, 'minutes': 300 - i * 20}],
          'album': [for (var i = 0; i < 10; i++) {...albumJson(i), 'plays': 50 - i * 4}],
          'day': [
            for (var d = 1; d <= 22; d++)
              {'date': '2026-11-${d.toString().padLeft(2, '0')}', 'minutes': 60 + (d * 37) % 160},
          ],
          'hour': [for (var h = 0; h < 24; h++) (h >= 7 && h <= 23) ? 20 + (h * 13) % 90 : 4],
          'genre': [for (var i = 0; i < 5; i++) {'name': _genres[i], 'minutes': 900 - i * 140}],
          'streak': {'days': 23, 'from': '2026-10-31'},
          'peakHour': 21,
          'firstSong': songJson(2, 1),
          'discoveries': [for (var k = 0; k < 5; k++) {...songJson(k + 5, k), 'plays': 12 - k}],
          'discoveryCount': 31,
        },
      };
    case 'getPlayQueue':
      return {};
    case 'getOpenSubsonicExtensions':
      return {
        'openSubsonicExtensions': [
          if (serverGets || serverFixes) {'name': 'encore.requests', 'versions': [1, if (serverFixes) 2]},
          if (serverFixes) {'name': 'encore.tags', 'versions': [1]},
          if (serverProfiles) {'name': 'encore.account', 'versions': [1]},
        ],
      };
    case 'getUser':
      return {'user': _userJson(q['username'] ?? q['u'] ?? 'demo')};
    case 'getUsers':
      return {'users': {'user': [for (final u in fakePeople) _userJson(u)]}};
    case 'getTagProblems':
      return {
        'tagProblems': {
          'total': 3, 'offset': 0, 'ignored': 1,
          'counts': {'noTitle': 1, 'noArtist': 2, 'garbled': 1, 'artistInTitle': 1, 'numberInTitle': 1, 'junk': 1, 'spelling': 0, 'noAlbum': 1},
          'song': [
            {
              'id': 't1', 'tags': {'title': _badTitle}, 'path': 'Downloads/07 - The Beatles - Hey Jude (Official Video).mp3',
              'coverArt': cover(1), 'duration': 431, 'problems': ['noArtist', 'artistInTitle', 'numberInTitle', 'junk', 'noAlbum'],
              'fix': {'title': 'Hey Jude', 'artist': 'The Beatles', 'track': 7},
            },
            {
              'id': 't2', 'tags': {'title': 'Halo', 'artist': 'BeyoncÃ©', 'album': 'I Am... Sasha Fierce'},
              'path': 'Beyonce/I Am... Sasha Fierce/02 Halo.flac', 'coverArt': cover(2), 'duration': 261,
              'problems': ['garbled'], 'fix': {'artist': 'Beyoncé'},
            },
            {
              'id': 't3', 'tags': {'title': 'track03'}, 'path': 'Downloads/track03.mp3', 'coverArt': '', 'duration': 180,
              'problems': ['noTitle', 'noArtist'], 'fix': <String, dynamic>{},
            },
          ],
        },
      };
    case 'getSongTags':
      return {
        'songTags': {
          'id': 't1', 'tags': {'title': _badTitle, 'album': 'Singles'},
          'path': 'Downloads/07 - The Beatles - Hey Jude (Official Video).mp3', 'library': 'Music', 'suffix': 'mp3',
          'duration': 431, 'coverArt': cover(1), 'albumId': 'al1', 'albumSongs': 4, 'edited': true, 'inFile': true,
          'canUndo': true, 'canEdit': true, 'writesFiles': true, 'ignored': false,
          'problems': ['noArtist', 'artistInTitle', 'numberInTitle', 'junk'], 'before': {'title': _badTitle, 'album': 'Unknown'},
        },
      };
    case 'getTagSuggestions':
      return {
        'tagSuggestions': {
          'id': 't1', 'query': '', 'online': true, 'sources': ['deezer', 'musicbrainz', 'tidy'],
          'suggestion': [
            {
              'source': 'deezer', 'name': 'Deezer', 'confidence': 90,
              'tags': {'title': 'Hey Jude', 'artist': 'The Beatles', 'album': 'Past Masters', 'albumArtist': 'The Beatles', 'track': 7, 'disc': 1, 'year': 1988, 'genre': 'Rock'},
              'changes': ['title', 'artist', 'album', 'albumArtist', 'track', 'disc', 'year', 'genre'],
            },
            {
              'source': 'tidy', 'name': 'Tidied up', 'confidence': 70,
              'tags': {'title': 'Hey Jude', 'artist': 'The Beatles', 'album': 'Singles', 'track': 7},
              'changes': ['title', 'artist', 'track'],
            },
          ],
        },
      };
    case 'getRequests':
      final done = (q['state'] ?? '') == 'done';
      final list = done
          ? [_request('dz-t-3', 'Arrived Song', 'done', progress: 100, songId: songJson(0, 0)['id'] as String)]
          : [
              _request('dz-t-1', 'Looking Song', 'searching'),
              _request('dz-t-2', 'Moving Song', 'downloading', progress: 55),
              if (serverFixes)
                {
                  ..._request('dz-t-4', 'Missing Song', 'notfound'),
                  'canMatch': true, 'query': 'light',
                  'actions': ['retry', 'cancel', 'setAside', 'upload'],
                },
            ];
      return {
        'requests': {
          'total': list.length, 'offset': 0, 'onTrial': 0, 'downloadsPaused': false, 'canPick': false,
          'counts': {'searching': 1, 'downloading': 1, 'done': 1, if (serverFixes) 'notfound': 1},
          'request': list,
        },
      };
    default:
      return {};
  }
}

http.Client fakeServer() => MockClient((req) async {
  final method = req.url.pathSegments.isEmpty ? '' : req.url.pathSegments.last;
  final q = {...req.url.queryParameters};
  final all = {...req.url.queryParametersAll};
  // (setAvatar's body is the picture, not a form)
  if (req.method == 'POST' && method != 'setAvatar' && req.body.isNotEmpty) {
    q.addAll(Uri.splitQueryString(req.body));
    all.addAll(Uri(query: req.body).queryParametersAll);
  }
  if (!req.url.path.contains('/rest/')) return http.Response('{}', 404);
  if (_profileCall(req, method, q) case final r?) return r;
  // Navidrome doesn't let apps manage accounts: HTTP 501, no Subsonic answer
  if (method == 'changePassword' && serverType == 'navidrome') return http.Response('Not implemented', 501);
  if (serverMode == 'error' && !req.url.path.endsWith('/ping')) {
    return http.Response(
      jsonEncode({
        'subsonic-response': {
          'status': 'failed',
          'version': '1.16.1',
          'error': {'code': 0, 'message': 'The server had a problem (database is locked)'},
        },
      }),
      200,
    );
  }
  Map<String, dynamic> answered;
  try {
    answered = answer(method, q, all);
  } on FakeServerError catch (e) {
    return http.Response(
      jsonEncode({
        'subsonic-response': {
          'status': 'failed',
          'version': '1.16.1',
          'error': {'code': 0, 'message': e.message},
        },
      }),
      200,
    );
  }
  final body = {
    'subsonic-response': {'status': 'ok', 'version': '1.16.1', 'type': serverType, 'openSubsonic': true, ...answered},
  };
  return http.Response(jsonEncode(body), 200, headers: {'content-type': 'application/json; charset=utf-8'});
});
