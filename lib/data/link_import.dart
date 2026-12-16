import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'account.dart';
import 'library.dart';
import 'subsonic.dart';

/// A playlist or an album by its link: paste what Share → Copy link gives you in Spotify, Apple Music, Deezer
/// or TIDAL, and your server (Conductor 1.10's importLink) reads it, makes the playlist with the songs you
/// have and asks for the ones you don't. The playlist remembers its link, so the same link updates it, and it
/// can be kept up to date. The matching is the server's: this only shows what it found and says go.

Map<String, dynamic> _m(dynamic v) => (v as Map?)?.cast<String, dynamic>() ?? const {};
List<Map<String, dynamic>> _l(dynamic v) => [for (final x in (v as List? ?? const [])) if (x is Map) x.cast<String, dynamic>()];
int _i(dynamic v) => (v as num?)?.toInt() ?? 0;

/// One playlist an import makes or updates.
class LinkList {
  const LinkList({this.id = '', this.name = '', this.isNew = true, this.songs = 0, this.missing = 0});
  final String id, name; // id: the playlist it updates, or the one it made (empty for a new one, before it's made)
  final bool isNew;
  final int songs, missing; // in your library · not in it

  factory LinkList.fromJson(Map<String, dynamic> j) => LinkList(
    id: '${j['id'] ?? ''}',
    name: '${j['name'] ?? ''}',
    isNew: j['new'] != false,
    songs: _i(j['songs']),
    missing: _i(j['missing']),
  );
}

/// A link being read, shown, or brought in (the server's import, as far as a link needs it).
class LinkImport {
  const LinkImport({
    this.id = '',
    this.status = '',
    this.error,
    this.lists = const [],
    this.albums = 0,
    this.albumSongs = 0,
    this.albumSongsHere = 0,
    this.missingTotal = 0,
    this.missing = const [],
    this.notes = const [],
  });
  final String id, status; // reading · preview · running · done · failed · undone
  final String? error;
  final List<LinkList> lists;
  final int albums; // albums it hearts
  final int albumSongs, albumSongsHere; // an album link's songs: in all · in your library
  final int missingTotal;
  final List<(String, String)> missing; // artist, title (the first of them)
  final List<String> notes;

  bool get working => status == 'reading' || status == 'running';
  bool get failed => status == 'failed';
  bool get isAlbum => lists.isEmpty && albumSongs > 0;

  /// Nothing in it this server could use.
  bool get empty => lists.isEmpty && albumSongs == 0;

  factory LinkImport.fromJson(Map<String, dynamic> j) {
    final r = _m(j['report']), ch = _m(r['changes']);
    return LinkImport(
      id: '${j['id'] ?? ''}',
      status: '${j['status'] ?? ''}',
      error: j['error'] as String?,
      lists: _l(ch['lists']).map(LinkList.fromJson).toList(),
      albums: _i(ch['albums']),
      albumSongs: _i(_m(r['found'])['albumSongs']),
      albumSongsHere: _i(_m(r['matched'])['albumSongs']),
      missingTotal: _i(r['missingTotal']),
      missing: [for (final s in _l(r['missing'])) ('${s['artist'] ?? ''}', '${s['title'] ?? ''}')],
      notes: [for (final n in (r['notes'] as List? ?? const [])) '$n'],
    );
  }
}

/// A playlist that came from a link.
class LinkedPlaylist {
  const LinkedPlaylist({
    this.playlistId = '',
    this.name = '',
    this.service = '',
    this.serviceName = '',
    this.url = '',
    this.title = '',
    this.songs = 0,
    this.have = 0,
    this.waiting = 0,
    this.notFound = 0,
    this.askMissing = false,
    this.keepSynced = false,
    this.synced,
    this.syncing = false,
    this.error,
  });
  final String playlistId, name, service, serviceName, url, title; // title: its name on the other service
  final int songs, have, waiting, notFound; // there · here · asked for, on their way · not found anywhere
  final bool askMissing, keepSynced, syncing;
  final DateTime? synced;
  final String? error; // why the last update didn't work (the playlist is as it was)

  factory LinkedPlaylist.fromJson(Map<String, dynamic> j) => LinkedPlaylist(
    playlistId: '${j['playlistId'] ?? ''}',
    name: '${j['name'] ?? ''}',
    service: '${j['service'] ?? ''}',
    serviceName: '${j['serviceName'] ?? j['service'] ?? ''}',
    url: '${j['url'] ?? ''}',
    title: '${j['title'] ?? ''}',
    songs: _i(j['songs']),
    have: _i(j['have']),
    waiting: _i(j['waiting']),
    notFound: _i(j['notFound']),
    askMissing: j['askMissing'] == true,
    keepSynced: j['keepSynced'] == true,
    synced: _i(j['synced']) > 0 ? DateTime.fromMillisecondsSinceEpoch(_i(j['synced'])) : null,
    syncing: j['syncing'] == true,
    error: (j['error'] as String?)?.isEmpty ?? true ? null : j['error'] as String,
  );
}

/// A service whose links the server reads; [note] says what it still needs (TIDAL: its API key).
class LinkService {
  const LinkService(this.id, this.name, {this.ready = true, this.note = ''});
  final String id, name, note;
  final bool ready;
}

class LinkedPlaylists {
  const LinkedPlaylists({
    this.playlists = const [],
    this.services = const [],
    this.canAsk = false,
    this.syncHours = 24,
    this.supported = true,
  });
  final List<LinkedPlaylist> playlists;
  final List<LinkService> services;
  final bool canAsk; // the server can get the songs you don't have
  final int syncHours; // how often a playlist kept up to date is read again; 0: never by itself
  final bool supported; // false: the server doesn't read links (not Conductor, or before 1.10)

  LinkedPlaylist? of(String playlistId) => playlists.where((p) => p.playlistId == playlistId).firstOrNull;

  /// "Spotify, Apple Music, Deezer or TIDAL": the ones that work as the server is set up.
  String get names {
    final n = [for (final s in services) if (s.ready) s.name];
    if (n.isEmpty) return 'Spotify, Apple Music, Deezer or TIDAL';
    return n.length == 1 ? n.single : '${n.sublist(0, n.length - 1).join(', ')} or ${n.last}';
  }

  factory LinkedPlaylists.fromJson(Map<String, dynamic> j) => LinkedPlaylists(
    playlists: _l(j['playlist']).map(LinkedPlaylist.fromJson).where((p) => p.playlistId.isNotEmpty).toList(),
    services: [
      for (final s in _l(j['service']))
        LinkService('${s['id'] ?? ''}', '${s['name'] ?? ''}', ready: s['ready'] != false, note: '${s['note'] ?? ''}'),
    ],
    canAsk: j['canAsk'] == true,
    syncHours: _i(j['syncHours']),
  );
}

/// The server's calls, on any [SubsonicClient].
extension LinkImportCalls on SubsonicClient {
  Future<LinkedPlaylists> linkedPlaylists() async =>
      LinkedPlaylists.fromJson(_m((await call('getLinkedPlaylists'))['linkedPlaylists']));

  /// Read [url]: answers at once, still reading; [waitForImport] is when it's read.
  Future<LinkImport> importLink(String url) async =>
      LinkImport.fromJson(_m((await call('importLink', {'url': url}))['import']));

  Future<LinkImport> getImport(String id) async => LinkImport.fromJson(_m((await call('getImport', {'id': id}))['import']));

  /// Bring in what was shown: the playlist, with the songs you don't have asked for or not.
  Future<LinkImport> startLinkImport(String id, {required bool getMissing, bool? keepSynced}) async => LinkImport.fromJson(
    _m((await call('startImport', {
      'id': id,
      'kinds': 'playlists,albums',
      'askMissing': getMissing ? 'all' : '0',
      'keepSynced': ?keepSynced,
    }))['import']),
  );

  /// Forget an import that was only looked at.
  Future<void> discardImport(String id) => call('deleteImport', {'id': id});

  /// Keep a linked playlist up to date or not, and/or read its link again now ([sync]); with [sync] the answer
  /// is the import that does it.
  Future<LinkImport?> updateLinkedPlaylist(String playlistId, {bool? keepSynced, bool sync = false}) async {
    final r = await call('updateLinkedPlaylist', {'id': playlistId, 'keepSynced': ?keepSynced, if (sync) 'sync': true});
    return r['import'] is Map ? LinkImport.fromJson(_m(r['import'])) : null;
  }

  /// The playlist stays as it is, and no longer follows its link.
  Future<void> unlinkPlaylist(String playlistId) => call('unlinkPlaylist', {'id': playlistId});

  /// Ask until [first] is no longer being read or brought in (a long playlist takes a while), and give how it
  /// ended. [every] is the pause between asks; after [limit] it gives the last answer, still working.
  Future<LinkImport> waitForImport(
    LinkImport first, {
    Duration every = const Duration(seconds: 1),
    Duration limit = const Duration(minutes: 10),
  }) async {
    var now = first;
    final end = DateTime.now().add(limit);
    while (now.working && now.id.isNotEmpty && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(every);
      now = await getImport(now.id);
    }
    return now;
  }
}

/// The playlists that came from a link, and what the server reads. `supported` is false on a server without it.
final linkedPlaylistsProvider = FutureProvider.autoDispose<LinkedPlaylists>((ref) async {
  ref.cacheFor(const Duration(minutes: 2));
  final c = ref.watch(clientProvider);
  if (c == null) return const LinkedPlaylists(supported: false);
  try {
    return await c.linkedPlaylists();
  } on SubsonicException catch (e) {
    if (e.code == 70 || e.message.contains(' 404') || e.message.startsWith('Unknown method')) return const LinkedPlaylists(supported: false);
    rethrow;
  }
});

/// Where this playlist came from, or null when it wasn't read from a link.
final linkedPlaylistProvider = Provider.autoDispose.family<LinkedPlaylist?, String>(
  (ref, id) => ref.watch(linkedPlaylistsProvider).value?.of(id),
);
