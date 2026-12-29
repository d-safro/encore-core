import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'account.dart';
import 'events.dart';
import 'library.dart';
import 'models.dart';
import 'song_details.dart' show detailsChangedProvider;
import 'subsonic.dart';

/// A library for each account (Conductor's `encore.library`, from 1.11). An account either shares the server's
/// library (everything on it) or has its own: only the songs it added, out of the same files. A song that's on
/// the server and not in your library still plays; it comes marked ([Song.inLibrary] false) and "Add to my
/// library" makes it yours. A song joins your own library when you heart it, rate it 4 or 5, put it in a playlist
/// of yours or ask for it.

/// What your library is, and what it holds.
class LibraryInfo {
  const LibraryInfo({this.own = false, this.songs = 0, this.albums = 0, this.artists = 0, this.serverSongs = 0});

  /// Your own library (only what you added), not the server's shared one.
  final bool own;
  final int songs, albums, artists;

  /// How many songs the server has in all.
  final int serverSongs;

  factory LibraryInfo.fromJson(Map<String, dynamic> j) => LibraryInfo(
    own: j['own'] == true,
    songs: (j['songCount'] as num?)?.toInt() ?? 0,
    albums: (j['albumCount'] as num?)?.toInt() ?? 0,
    artists: (j['artistCount'] as num?)?.toInt() ?? 0,
    serverSongs: (j['serverSongCount'] as num?)?.toInt() ?? 0,
  );
}

/// How an account that gets its own library starts.
enum LibraryStart {
  /// With everything it sees now: nothing disappears, and from here on it grows by what the account adds.
  everything('shared'),

  /// With only what is its own: its hearts, the songs it rated 4 or 5, and the songs of its playlists.
  mine('mine');

  const LibraryStart(this.wire);
  final String wire;
}

/// Someone with an account on the server.
class Person {
  const Person({required this.name, this.admin = false, this.ownLibrary = false, this.displayName = '', this.avatar = ''});
  final String name;
  final bool admin, ownLibrary;

  /// The name they chose (Conductor's `encore.account`); '' when none, or the server keeps none.
  final String displayName;

  /// Their chosen picture's token (`encore.account`: it changes with each picture); '' for none: their letter shows.
  final String avatar;

  /// What to call them: the name they chose, else the username.
  String get shownName => displayName.trim().isEmpty ? name : displayName.trim();

  factory Person.fromJson(Map<String, dynamic> j) => Person(
    name: '${j['username'] ?? ''}',
    admin: j['adminRole'] == true,
    ownLibrary: j['ownLibrary'] == true,
    displayName: '${j['displayName'] ?? ''}',
    avatar: '${j['avatar'] ?? ''}',
  );
}

Map<String, dynamic> _m(Object? v) => v is Map ? v.cast<String, dynamic>() : <String, dynamic>{};

extension LibraryCalls on SubsonicClient {
  Future<LibraryInfo> myLibrary() async => LibraryInfo.fromJson(_m((await call('getLibrary'))['library']));

  /// Put songs in your library ([ids]: songs, or an album's or artist's id for all their songs). Returns how
  /// many were new to it.
  Future<int> addToLibrary(List<String> ids) async =>
      (_m((await call('addToLibrary', {'id': ids}))['library'])['added'] as num?)?.toInt() ?? 0;

  /// Take them out of your library. The files stay on the server. Returns how many went, and how many couldn't
  /// (songs of the shared library, for an account that shares it).
  Future<(int removed, int shared)> removeFromLibrary(List<String> ids) async {
    final r = _m((await call('removeFromLibrary', {'id': ids}))['library']);
    return ((r['removed'] as num?)?.toInt() ?? 0, (r['shared'] as num?)?.toInt() ?? 0);
  }

  /// Have your own library ([own]) or share the server's. [username]: someone else's (admins).
  Future<LibraryInfo> setLibrary({required bool own, LibraryStart start = LibraryStart.everything, String? username}) async =>
      LibraryInfo.fromJson(
        _m((await call('setLibrary', {'own': own, if (own) 'start': start.wire, 'username': ?username}))['library']),
      );

  /// An album with every song of it the server has, yours or not (each marked).
  Future<Album> wholeAlbum(String id) async =>
      Album.fromJson(_m((await call('getAlbum', {'id': id, 'library': 'server'}))['album']));

  /// An artist with every album of theirs the server has.
  Future<Artist> wholeArtist(String id) async =>
      Artist.fromJson(_m((await call('getArtist', {'id': id, 'library': 'server'}))['artist']));

  /// The account you're signed in with.
  Future<Person> me() async => Person.fromJson(_m((await call('getUser', {'username': creds.username}))['user']));

  /// Everyone with an account (admins; others get error 50).
  Future<List<Person>> people() async {
    final list = _m((await call('getUsers'))['users'])['user'];
    return [if (list is List) for (final x in list) Person.fromJson(_m(x))]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  /// A new account. [ownLibrary]: it starts with an empty library of its own, not the shared one.
  Future<void> addPerson(String name, String password, {bool admin = false, bool ownLibrary = true}) => callPost(
    'createUser',
    {'username': name, 'password': password, 'email': '', 'adminRole': admin, 'ownLibrary': ownLibrary},
  );

  Future<void> setPersonPassword(String name, String password) =>
      callPost('changePassword', {'username': name, 'password': password});

  Future<void> setPersonAdmin(String name, bool admin) => call('updateUser', {'username': name, 'adminRole': admin});

  Future<void> removePerson(String name) => call('deleteUser', {'username': name});
}

/// What was added to or taken out of your library since the lists on screen were fetched: song id -> in it now.
/// (The lists themselves say so once they're fetched again.)
class LibraryMarksNotifier extends Notifier<Map<String, bool>> {
  @override
  Map<String, bool> build() {
    ref.watch(clientProvider); // another server or account: nothing is known
    return const {};
  }

  void set(Iterable<String> ids, bool mine) => state = {...state, for (final id in ids) id: mine};
}

final libraryMarksProvider = NotifierProvider<LibraryMarksNotifier, Map<String, bool>>(LibraryMarksNotifier.new);

/// Every song of an album that the server has, for an account whose library has only some of them.
final wholeAlbumProvider = FutureProvider.autoDispose.family<Album, String>((ref, id) async {
  final c = ref.watch(clientProvider);
  if (c == null) throw Exception('Not signed in');
  ref.watch(libraryMarksProvider);
  ref.listen(detailsChangedProvider, (_, _) => ref.invalidateSelf());
  final a = await c.wholeAlbum(id);
  return Album(
    id: a.id,
    name: a.name,
    artist: a.artist,
    artistId: a.artistId,
    coverArt: a.coverArt,
    genre: a.genre,
    year: a.year,
    songCount: a.songCount,
    duration: a.duration,
    starred: a.starred,
    inLibrary: a.inLibrary,
    created: a.created,
    userRating: a.userRating,
    songs: a.songs.where((s) => !s.isLookup).toList(),
  );
});

/// Whether the server gives each account a library (`encore.library`).
final libraryOfferedProvider = FutureProvider<bool>((ref) async {
  final c = ref.watch(clientProvider);
  if (c == null) return false;
  final names = await c.openSubsonicExtensions();
  if (names.isEmpty) {
    final again = Timer(const Duration(seconds: 30), ref.invalidateSelf); // no answer: ask again soon
    ref.onDispose(again.cancel);
  }
  return names.contains('encore.library');
});

/// Your library on this server; null when the server has one library for everyone (not Conductor, or an older one).
final myLibraryProvider = FutureProvider<LibraryInfo?>((ref) async {
  final c = ref.watch(clientProvider);
  if (c == null || !await ref.watch(libraryOfferedProvider.future)) return null;
  try {
    return await c.myLibrary();
  } catch (_) {
    return null;
  }
});

/// Goes up when someone's picture or name changed (Conductor's `profile` live event, or a change made here):
/// what shows people (you, People) is asked for again.
class ProfileVersion extends Notifier<int> {
  @override
  int build() => 0;
  void bump() => state++;
}

final profileVersionProvider = NotifierProvider<ProfileVersion, int>(ProfileVersion.new);

/// Someone's picture or name changed, here or on another device (`profile`, sent to everyone signed in): watched
/// by the app.
final profileChangesProvider = Provider<void>((ref) {
  final live = ref.watch(liveEventsProvider);
  final sub = live?.events.where((e) => e.type == 'profile').listen((_) => ref.read(profileVersionProvider.notifier).bump());
  ref.onDispose(() => sub?.cancel());
});

/// The account you're signed in with, as the server knows it (an admin or not); null until it has answered.
final meProvider = FutureProvider<Person?>((ref) async {
  ref.watch(profileVersionProvider);
  final c = ref.watch(clientProvider);
  if (c == null) return null;
  try {
    return await c.me();
  } catch (e) {
    if (nothingKnown(e)) {
      final again = Timer(const Duration(seconds: 30), ref.invalidateSelf); // no answer: ask again soon
      ref.onDispose(again.cancel);
    }
    return null;
  }
});

/// Your library changed (a song added or taken out, here or on another device, or it became your own or the shared
/// one): what's shown is asked for again, and the copy on this device is made again, a moment later so a run of
/// changes makes one. Watched by the app.
final libraryChangesProvider = Provider<void>((ref) {
  final live = ref.watch(liveEventsProvider);
  Timer? soon;
  final sub = live?.events.where((e) => e.type == 'library').listen((_) {
    soon?.cancel();
    soon = Timer(const Duration(seconds: 2), () {
      ref.invalidate(myLibraryProvider);
      unawaited(ref.read(syncProvider.notifier).syncAgain());
    });
  });
  ref.onDispose(() {
    soon?.cancel();
    sub?.cancel();
  });
});
