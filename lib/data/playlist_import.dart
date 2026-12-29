import 'dart:convert';

import 'models.dart';
import 'subsonic.dart';

/// Import a playlist from another app (Library > Playlists > Import): the exports those apps and tools make,
/// matched against your library; songs you don't have can be got (⬇, the server downloads them), and the
/// playlist is made on your server like any other.
///
/// Read: CSV (Exportify, TuneMyMusic, Soundiiz and the like: a title and an artist column), Spotify's own
/// "Download your data" JSON (Playlist1.json: every playlist; YourLibrary.json: liked songs), M3U / M3U8
/// (#EXTINF lines, else file names) and plain text (one "Artist - Title" a line).

class ImportEntry {
  const ImportEntry(this.title, this.artist, {this.album = ''});
  final String title, artist, album;
  @override
  String toString() => '$artist - $title';
}

class ImportedPlaylist {
  const ImportedPlaylist(this.name, this.entries);
  final String name;
  final List<ImportEntry> entries;
}

String _baseName(String file) {
  final n = file.split(RegExp(r'[\\/]')).last;
  final dot = n.lastIndexOf('.');
  return dot > 0 ? n.substring(0, dot) : n;
}

/// The playlists in a file (several from Spotify's JSON; one otherwise, named after the file).
List<ImportedPlaylist> parsePlaylistFile(String fileName, String text) {
  final name = _baseName(fileName);
  final t = text.replaceFirst('﻿', '').trim();
  if (t.isEmpty) return const [];
  if (t.startsWith('{') || t.startsWith('[')) {
    try {
      return _spotifyJson(jsonDecode(t), name);
    } catch (_) {
      return const [];
    }
  }
  final lower = fileName.toLowerCase();
  if (lower.endsWith('.m3u') || lower.endsWith('.m3u8') || t.startsWith('#EXTM3U')) {
    return [ImportedPlaylist(name, _m3u(t))];
  }
  if (lower.endsWith('.csv') || lower.endsWith('.tsv')) {
    final csv = _csv(t, separator: lower.endsWith('.tsv') ? '\t' : null);
    if (csv.isNotEmpty) return [ImportedPlaylist(name, csv)];
  }
  return [ImportedPlaylist(name, _lines(t))];
}

List<ImportedPlaylist> _spotifyJson(Object? j, String name) {
  ImportEntry? track(Object? x) {
    if (x is! Map) return null;
    final m = x['track'] is Map ? x['track'] as Map : x;
    final title = '${m['trackName'] ?? m['track'] ?? m['name'] ?? ''}'.trim();
    final artist = '${m['artistName'] ?? m['artist'] ?? ''}'.trim();
    if (title.isEmpty) return null;
    return ImportEntry(title, artist, album: '${m['albumName'] ?? m['album'] ?? ''}'.trim());
  }

  if (j is Map && j['playlists'] is List) {
    return [
      for (final p in j['playlists'] as List)
        if (p is Map)
          ImportedPlaylist('${p['name'] ?? name}', [for (final i in (p['items'] as List? ?? const [])) ?track(i)]),
    ];
  }
  if (j is Map && j['tracks'] is List) {
    return [ImportedPlaylist('Liked songs from Spotify', [for (final i in j['tracks'] as List) ?track(i)])];
  }
  if (j is List) return [ImportedPlaylist(name, [for (final i in j) ?track(i)])];
  return const [];
}

/// A file name out of a web address ("Bj%C3%B6rk"), read; any other "%" stays as it is ("100% Pure Love").
String _decoded(String s) => s.replaceAllMapped(RegExp(r'(?:%[0-9a-fA-F]{2})+'), (m) {
  try {
    return Uri.decodeComponent(m[0]!);
  } catch (_) {
    return m[0]!;
  }
});

List<ImportEntry> _m3u(String t) {
  final out = <ImportEntry>[];
  String? info;
  for (final raw in const LineSplitter().convert(t)) {
    final l = raw.trim();
    if (l.startsWith('#EXTINF')) {
      final comma = l.indexOf(',');
      info = comma > 0 ? l.substring(comma + 1).trim() : null;
    } else if (l.isNotEmpty && !l.startsWith('#')) {
      final e = _artistTitle(info ?? _decoded(_baseName(l)));
      if (e != null) out.add(e);
      info = null;
    }
  }
  return out;
}

List<ImportEntry> _lines(String t) => [
  for (final l in const LineSplitter().convert(t)) ?_artistTitle(l.trim()),
];

/// "Artist - Title" (or "03. Artist - Title"); a line with no " - " is a title alone.
ImportEntry? _artistTitle(String s) {
  var x = s.replaceFirst(RegExp(r'^\d{1,3}[.)\s-]+\s*'), '').trim();
  if (x.isEmpty) return null;
  for (final sep in [' – ', ' — ', ' - ']) {
    final i = x.indexOf(sep);
    if (i > 0) return ImportEntry(x.substring(i + sep.length).trim(), x.substring(0, i).trim());
  }
  return ImportEntry(x, '');
}

/// CSV with a header naming the title and the artist columns.
List<ImportEntry> _csv(String t, {String? separator}) {
  final rows = parseCsv(t, separator: separator ?? (t.split('\n').first.contains(';') && !t.split('\n').first.contains(',') ? ';' : ','));
  if (rows.length < 2) return const [];
  final head = [for (final h in rows.first) h.trim().toLowerCase()];
  // the first name that's a header exactly, else one a header starts with (never an id / uri / url column:
  // Exportify's "Track URI" isn't the title)
  int find(List<String> names) {
    bool idLike(String h) => RegExp(r'\b(uri|url|id|isrc|link)\b').hasMatch(h);
    for (final n in names) {
      final i = head.indexOf(n);
      if (i >= 0) return i;
    }
    for (final n in names) {
      final i = head.indexWhere((h) => h.startsWith(n) && !idLike(h));
      if (i >= 0) return i;
    }
    return -1;
  }
  final ti = find(['track name', 'track title', 'title', 'song name', 'song', 'track', 'name']);
  final ar = find(['artist name', 'artist(s)', 'artists', 'artist', 'creator', 'performer']);
  final al = find(['album name', 'album title', 'album']);
  if (ti < 0) return const [];
  return [
    for (final r in rows.skip(1))
      if (r.length > ti && r[ti].trim().isNotEmpty)
        ImportEntry(
          r[ti].trim(),
          ar >= 0 && r.length > ar ? r[ar].split(RegExp(r'[;,]')).first.trim() : '', // the first of several artists
          album: al >= 0 && r.length > al ? r[al].trim() : '',
        ),
  ];
}

/// RFC 4180-ish: quoted fields with commas, quotes ("") and new lines.
List<List<String>> parseCsv(String t, {String separator = ','}) {
  final rows = <List<String>>[];
  var row = <String>[];
  final f = StringBuffer();
  var quoted = false;
  for (var i = 0; i < t.length; i++) {
    final c = t[i];
    if (quoted) {
      if (c == '"') {
        if (i + 1 < t.length && t[i + 1] == '"') {
          f.write('"');
          i++;
        } else {
          quoted = false;
        }
      } else {
        f.write(c);
      }
    } else if (c == '"') {
      quoted = true;
    } else if (c == separator) {
      row.add(f.toString());
      f.clear();
    } else if (c == '\n' || c == '\r') {
      if (c == '\r' && i + 1 < t.length && t[i + 1] == '\n') i++;
      row.add(f.toString());
      f.clear();
      if (row.any((x) => x.isNotEmpty)) rows.add(row);
      row = <String>[];
    } else {
      f.write(c);
    }
  }
  row.add(f.toString());
  if (row.any((x) => x.isNotEmpty)) rows.add(row);
  return rows;
}

// ── Matching ──
/// For comparing: lower case, no "(Remastered 2011)" / "- Live" / "feat." parts, letters and digits only. (Whether it
/// is the same version is asked apart: [bestMatch].)
String normTitle(String s) {
  var x = s.toLowerCase();
  x = x.replaceAll(RegExp(r'\s*[\(\[][^\)\]]*(remaster|version|edit|mix|live|mono|stereo|feat|ft\.|deluxe|bonus)[^\)\]]*[\)\]]'), '');
  x = x.replaceAll(RegExp(r'\s+-\s+.*(remaster|version|edit|live|mono|stereo).*$'), '');
  x = x.replaceAll(RegExp(r'\s+(feat\.?|ft\.?|featuring)\s+.*$'), '');
  return x.replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), '');
}

String normArtist(String s) =>
    s.toLowerCase().replaceFirst(RegExp(r'^the\s+'), '').replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), '');

/// What makes a song another recording of it, in the brackets or after the dash of its title (as Conductor has it:
/// catalog/text.rs). What isn't here is the same recording: "Remastered", "Radio Edit", "Mono", "feat. …".
final _recordings = {
  for (final (word, re) in [
    ('live', r'\blive\b|\bin concert\b|концерт'),
    ('acoustic', r'acoustic|unplugged|акусти'),
    ('instrumental', r'\binstrumental|инструментал'),
    ('karaoke', r'karaoke|караоке'),
    ('demo', r'\bdemos?\b|(^|[^\p{L}])демо'),
    ('alternate', r'\balt(ernat(e|ive))?\b|\bouttakes?\b|\btake \d'),
    ('rehearsal', r'\brehearsal|репетиц'),
    ('reprise', r'\breprise\b'),
    ('extended', r'\bextended\b'),
    ('acapella', r'\ba ?c+ap+el+a\b'),
    ('orchestral', r'\borchestral\b|\bsymphonic\b'),
    ('nightcore', r'\bnightcore\b'),
    ('sped up', r'\bsped[ -]up\b'),
    ('slowed', r'\bslowed\b'),
    ('8 bit', r'\b8[ -]?bit\b'),
    ('re-recorded', r'\bre-?record(ed|ing)\b|\btaylor.?s version\b'),
  ])
    word: RegExp(re, unicode: true),
};
final _mix = RegExp(r'\b(remix(es)?|rmx|mix)\b|ремикс');

/// Words beside "mix" that don't say whose it is.
final _mixPlain = RegExp(
  r'^(remix(es)?|rmx|mix|ремикс|\d.*|the|original|album|single|radio|stereo|mono|main|new|edit|version|extended|anniversary|remaster(ed)?)$',
);

/// Which recording a title names: the words above, and whose remix it is (empty: doesn't say; null: not a remix).
(Set<String>, Set<String>?) _recording(String title) {
  final words = <String>{};
  Set<String>? remix;
  for (final m in RegExp(r'[(\[]([^)\]]*)[)\]]|\s[-–]\s+([^(\[]+)').allMatches(title.toLowerCase())) {
    final s = (m[1] ?? m[2]!).replaceFirst(RegExp(r'\b(feat|ft)\b.*|\bfeaturing\b.*'), '');
    words.addAll([for (final e in _recordings.entries) if (e.value.hasMatch(s)) e.key]);
    if (_mix.hasMatch(s)) {
      final by = {
        for (final w in s.split(RegExp(r'[^\p{L}\p{N}]+', unicode: true)))
          if (w.isNotEmpty && !_mixPlain.hasMatch(w)) w,
      };
      // ("2009 Mix", "Original Mix": the song itself; "Remix" alone is a remix by someone)
      if (by.isNotEmpty || (s.contains('remix') && !s.contains(RegExp(r'\d'))) || s.contains('ремикс')) remix = by;
    }
  }
  return (words, remix);
}

/// Whether [s] is the recording the entry names. A live album's songs are often called just by their names, so its
/// album counts for "live" too (not a deluxe edition's: it may have both).
bool _sameRecording(ImportEntry e, Song s) {
  final (a, byA) = _recording(e.title);
  final (b, byB) = _recording(s.title);
  if (a.contains('live') != b.contains('live')) {
    final plain = a.contains('live') ? s.album : e.album;
    final same =
        normTitle(e.album).isNotEmpty &&
        normTitle(e.album) == normTitle(s.album) &&
        !RegExp(r'deluxe|expanded|bonus|anniversary|edition', caseSensitive: false).hasMatch('${e.album} ${s.album}');
    if (same || RegExp(r'^live$|\blive (at|in|from|on)\b|\bin concert\b|\bunplugged\b|концерт').hasMatch(plain.toLowerCase())) {
      a.add('live');
      b.add('live');
    }
  }
  final mix = byA == null || byB == null ? byA == byB : byA.containsAll(byB) || byB.containsAll(byA);
  return mix && a.length == b.length && a.containsAll(b);
}

/// The best song for an entry among search results: same title (and artist, when known) and not another version of it
/// (live, a remix, a re-recording…); one in your library before one you don't have (⬇), and one titled just so first.
Song? bestMatch(ImportEntry e, List<Song> found) {
  final t = normTitle(e.title), a = normArtist(e.artist);
  bool artistOk(Song s) {
    if (a.isEmpty) return true;
    final x = normArtist(s.artist);
    return x.isNotEmpty && (x.contains(a) || a.contains(x));
  }
  bool titled(Song s) => s.title.trim().toLowerCase() == e.title.trim().toLowerCase();
  final same = [for (final s in found) if (normTitle(s.title) == t && artistOk(s) && _sameRecording(e, s)) s];
  final mine = [for (final s in same) if (!s.isLookup) s];
  final from = mine.isEmpty ? same : mine;
  return from.where(titled).firstOrNull ?? from.firstOrNull;
}

/// Look an entry up on your server (its search also finds songs you don't have, through music-lookup). Null: it isn't
/// there; a question that failed throws.
Future<Song?> matchEntry(SubsonicClient c, ImportEntry e) async {
  final r = await c.search('${e.artist} ${e.title}'.trim(), artistCount: 0, albumCount: 0, songCount: 15);
  return bestMatch(e, r.songs) ??
      (e.artist.isEmpty ? null : bestMatch(e, (await c.search(e.title, artistCount: 0, albumCount: 0, songCount: 25)).songs));
}
