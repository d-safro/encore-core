import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../playback/handler.dart';
import 'account.dart';
import 'events.dart';
import 'library.dart';
import 'my_library.dart';
import 'subsonic.dart';

/// "Fix details": a song's title, artist, album and the rest changed by hand, with suggested fixes, undo, and the
/// list of songs whose details look wrong (Conductor's `encore.tags`, from 1.12; admins only). The server writes
/// the change into the song's file, so every app sees it; every device hears (`songsChanged`) and reads its copy
/// of the library again ([songsChangedProvider]).

/// The details that can be changed, in the order they're shown.
const detailFields = ['title', 'artist', 'album', 'albumArtist', 'track', 'disc', 'year', 'genre'];

/// What each is called.
const detailNames = {
  'title': 'Title',
  'artist': 'Artist',
  'album': 'Album',
  'albumArtist': 'Album artist',
  'track': 'Track',
  'disc': 'Disc',
  'year': 'Year',
  'genre': 'Genre',
};

/// The ones that are numbers.
const detailNumbers = {'track', 'disc', 'year'};

/// The ones "the whole album" puts on every song of the album.
const albumDetails = ['album', 'albumArtist', 'year', 'genre'];

/// What can look wrong with a song's details, in words.
const detailProblemNames = {
  'noTitle': 'The title is the file\'s name',
  'noArtist': 'No artist',
  'garbled': 'Garbled letters',
  'artistInTitle': 'The artist is in the title',
  'numberInTitle': 'A track number is in the title',
  'junk': 'Junk in a name',
  'spelling': 'Spelt another way elsewhere',
  'noAlbum': 'No album',
};

Map<String, dynamic> _m(Object? v) => v is Map ? v.cast<String, dynamic>() : <String, dynamic>{};
List<String> _strs(Object? v) => v is List ? [for (final x in v) '$x'] : const [];
int _i(Object? v) => (v as num?)?.toInt() ?? 0;

/// Details as the server gives them (text and numbers), as text; one a song doesn't have is left out.
Map<String, String> _tags(Object? v) => {
  for (final e in _m(v).entries)
    if (e.value != null) e.key: '${e.value}',
};

/// "Title: ~~old~~ → new", for each detail [changes] would change in [now].
List<(String name, String was, String becomes)> detailChanges(Map<String, String> now, Map<String, String> changes) => [
  for (final k in detailFields)
    if (changes.containsKey(k) && (now[k] ?? '') != changes[k]) (detailNames[k]!, now[k] ?? '', changes[k]!),
];

/// The same, as one line of words: "Title: Hey Jude (was 07 Hey Jude), Artist: The Beatles". [was]: false leaves
/// out what it was (where that's shown beside it already).
String detailChangesText(Map<String, String> now, Map<String, String> changes, {bool was = true}) => [
  for (final (name, old, becomes) in detailChanges(now, changes))
    '$name: ${becomes.isEmpty ? 'nothing' : becomes}${!was || old.isEmpty ? '' : ' (was $old)'}',
].join(', ');

/// A song's details, where its file is, and whether they were changed here.
class SongDetails {
  const SongDetails({
    required this.id,
    this.tags = const {},
    this.path = '',
    this.library = '',
    this.coverArt = '',
    this.albumSongs = 1,
    this.edited = false,
    this.inFile = false,
    this.canUndo = false,
    this.canEdit = true,
    this.ignored = false,
    this.problems = const [],
    this.before = const {},
    this.changed = 0,
    this.keptOnServer = 0,
    this.note = '',
  });

  final String id, path, library, coverArt;
  final Map<String, String> tags; // by [detailFields]
  final int albumSongs; // the songs on its album, this one too
  final bool edited, inFile, canUndo, canEdit, ignored;
  final List<String> problems; // by [detailProblemNames]
  final Map<String, String> before; // what undo brings back
  final int changed, keptOnServer; // after a change: songs changed, and those whose file couldn't be written
  final String note;

  String get title => tags['title'] ?? '';
  String get artist => tags['artist'] ?? '';

  factory SongDetails.fromJson(Map<String, dynamic> j) => SongDetails(
    id: '${j['id'] ?? ''}',
    tags: _tags(j['tags']),
    path: '${j['path'] ?? ''}',
    library: '${j['library'] ?? ''}',
    coverArt: '${j['coverArt'] ?? ''}',
    albumSongs: _i(j['albumSongs']),
    edited: j['edited'] == true,
    inFile: j['inFile'] == true,
    canUndo: j['canUndo'] == true,
    canEdit: j['canEdit'] != false,
    ignored: j['ignored'] == true,
    problems: _strs(j['problems']),
    before: _tags(j['before']),
    changed: _i(j['changed']),
    keptOnServer: _i(j['keptOnServer']),
    note: '${j['note'] ?? ''}',
  );
}

/// One suggested fix: the details it would give, from where, and how sure the server is (0–100).
class DetailSuggestion {
  const DetailSuggestion({this.source = '', this.name = '', this.confidence = 0, this.tags = const {}, this.changes = const []});
  final String source, name;
  final int confidence;
  final Map<String, String> tags;
  final List<String> changes; // the details that would differ

  /// Only what it would change (a detail it would take out as '').
  Map<String, String> get fix => {for (final k in changes) k: tags[k] ?? ''};

  factory DetailSuggestion.fromJson(Map<String, dynamic> j) => DetailSuggestion(
    source: '${j['source'] ?? ''}',
    name: '${j['name'] ?? ''}',
    confidence: _i(j['confidence']),
    tags: _tags(j['tags']),
    changes: _strs(j['changes']),
  );
}

class DetailSuggestions {
  const DetailSuggestions({this.online = true, this.suggestions = const []});
  final bool online; // false: the server looks nothing up online, so these are only what it can tell by itself
  final List<DetailSuggestion> suggestions;

  factory DetailSuggestions.fromJson(Map<String, dynamic> j) => DetailSuggestions(
    online: j['online'] != false,
    suggestions: [
      for (final x in (j['suggestion'] is List ? j['suggestion'] as List : const []))
        if (x is Map) DetailSuggestion.fromJson(x.cast<String, dynamic>()),
    ],
  );
}

/// A song whose details look wrong, with the fix the server's rules would make (empty when they have none).
class ProblemSong {
  const ProblemSong({required this.id, this.tags = const {}, this.path = '', this.coverArt = '', this.problems = const [], this.fix = const {}});
  final String id, path, coverArt;
  final Map<String, String> tags, fix;
  final List<String> problems;

  String get title => tags['title'] ?? '';
  String get artist => tags['artist'] ?? '';

  factory ProblemSong.fromJson(Map<String, dynamic> j) => ProblemSong(
    id: '${j['id'] ?? ''}',
    tags: _tags(j['tags']),
    path: '${j['path'] ?? ''}',
    coverArt: '${j['coverArt'] ?? ''}',
    problems: _strs(j['problems']),
    fix: _tags(j['fix']),
  );
}

class ProblemList {
  const ProblemList({this.total = 0, this.ignored = 0, this.counts = const {}, this.songs = const []});
  final int total, ignored; // matching what was asked for; set aside as fine
  final Map<String, int> counts; // by kind, whatever kind was asked for
  final List<ProblemSong> songs;

  factory ProblemList.fromJson(Map<String, dynamic> j) => ProblemList(
    total: _i(j['total']),
    ignored: _i(j['ignored']),
    counts: {for (final e in _m(j['counts']).entries) e.key: _i(e.value)},
    songs: [
      for (final x in (j['song'] is List ? j['song'] as List : const []))
        if (x is Map) ProblemSong.fromJson(x.cast<String, dynamic>()),
    ],
  );
}

/// The `encore.tags` calls (admins; anyone else gets error 50).
extension SongDetailCalls on SubsonicClient {
  Future<SongDetails> songDetails(String id) async =>
      SongDetails.fromJson(_m((await call('getSongTags', {'id': id}))['songTags']));

  /// Suggested fixes, the likeliest first. [query]: look the song up by these words instead of its own details.
  /// Can take a while (the server asks Deezer and MusicBrainz).
  Future<DetailSuggestions> detailSuggestions(String id, {String? query}) async => DetailSuggestions.fromJson(
    _m((await call('getTagSuggestions', {'id': id, 'query': ?query}, null, const Duration(seconds: 60)))['tagSuggestions']),
  );

  /// Change only [changes] (a detail given as '' is taken out). [wholeAlbum]: the album's details go on every
  /// song of the album.
  Future<SongDetails> setSongDetails(String id, Map<String, String> changes, {bool wholeAlbum = false}) async =>
      SongDetails.fromJson(
        _m((await call('setSongTags', {'id': id, ...changes, if (wholeAlbum) 'wholeAlbum': true}, null, const Duration(seconds: 60)))['songTags']),
      );

  /// Take back what was changed here.
  Future<SongDetails> undoSongDetails(String id) async =>
      SongDetails.fromJson(_m((await call('undoSongTags', {'id': id}))['songTags']));

  /// The songs whose details look wrong, the gravest first. [ignored]: the ones set aside as fine instead.
  Future<ProblemList> detailProblems({String? kind, int offset = 0, int count = 50, bool ignored = false}) async =>
      ProblemList.fromJson(
        _m((await call('getTagProblems', {'kind': ?kind, 'offset': offset, 'count': count, if (ignored) 'ignored': true}))['tagProblems']),
      );

  /// These songs are fine the way they are ([ignore]), or are to be looked at again.
  Future<void> ignoreDetailProblems(List<String> ids, {bool ignore = true}) =>
      call('ignoreTagProblems', {'id': ids, 'ignore': ignore});
}

/// Whether the server can change songs' details (`encore.tags`).
final detailsOfferedProvider = FutureProvider<bool>((ref) async {
  final c = ref.watch(clientProvider);
  if (c == null) return false;
  final names = await c.openSubsonicExtensions();
  if (names.isEmpty) {
    final again = Timer(const Duration(seconds: 30), ref.invalidateSelf); // no answer: ask again soon
    ref.onDispose(again.cancel);
  }
  return names.contains('encore.tags');
});

/// Whether "Fix details" is shown: the server can, and you're one of its admins.
final canFixDetailsProvider = Provider<bool>(
  (ref) => (ref.watch(detailsOfferedProvider).value ?? false) && (ref.watch(meProvider).value?.admin ?? false),
);

/// Which songs to list: one kind of problem (null: any), or the ones set aside as fine.
typedef ProblemFilter = ({String? kind, bool ignored, int count});

/// The songs whose details look wrong.
final detailProblemsProvider = FutureProvider.autoDispose.family<ProblemList, ProblemFilter>((ref, f) async {
  final c = ref.watch(clientProvider);
  if (c == null) return const ProblemList();
  return c.detailProblems(kind: f.kind, ignored: f.ignored, count: f.count);
});

/// Goes up each time songs' details changed (here or on another device): what shows them asks again, and this
/// device's copy of the library follows, a moment later so a run of changes makes one, and with it the downloads'
/// and the queue's own copies of their songs.
class DetailsChanged extends Notifier<int> {
  Timer? _soon;

  @override
  int build() {
    ref.onDispose(() => _soon?.cancel());
    return 0;
  }

  void changed() {
    state++;
    _soon?.cancel();
    _soon = Timer(const Duration(seconds: 2), () {
      if (ref.mounted) unawaited(_follow());
    });
  }

  Future<void> _follow() async {
    final last = ref.read(syncProvider).last;
    await ref.read(syncProvider.notifier).syncAgain();
    if (!ref.mounted || ref.read(syncProvider).last == last) return; // (it didn't work out: nothing new is known)
    try {
      final db = ref.read(dbProvider);
      final ids = [for (final (s, _, _) in await db.downloads()) s.id];
      await db.refreshDownloads({for (final s in await db.songsByIds(ids)) s.id: s});
      final queued = {for (final s in audioHandler.songs) s.id: s};
      for (final s in await db.songsByIds(queued.keys.toList())) {
        final had = queued[s.id]!;
        if ((s.title, s.artist, s.album, s.coverArt) != (had.title, had.artist, had.album, had.coverArt)) audioHandler.updateSong(s);
      }
    } catch (_) {} // (the library was closed: another account)
  }
}

final detailsChangedProvider = NotifierProvider<DetailsChanged, int>(DetailsChanged.new);

/// Listens for `songsChanged` (an admin fixed songs' details, here or on another device). Watched by the app.
final songsChangedProvider = Provider<void>((ref) {
  final live = ref.watch(liveEventsProvider);
  final sub = live?.events
      .where((e) => e.type == 'songsChanged')
      .listen((_) => ref.read(detailsChangedProvider.notifier).changed());
  ref.onDispose(() => sub?.cancel());
});
