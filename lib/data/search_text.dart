import 'dart:async';

/// Search that forgives, for the names kept on this device: the copy of the library (db.dart), the files on the
/// device (local_files.dart), playlists and genres. It follows the same rules as Conductor's own search, so
/// what you get offline, or from a server that only finds exact words, is what Conductor would have found:
///
///  - case, accents, apostrophes and other signs don't matter ("beyonce", "dont stop", "acdc", "pink");
///  - a misspelt word finds the nearest word the library has ("beatls yestrday");
///  - every word has to be somewhere (title, artist or album); the best matches come first;
///  - a query with a word too many still finds the rest;
///  - `artist:` `album:` `title:` `genre:` `year:` narrow it down, and `lyrics:` asks for words of a song.
///
/// No Flutter in here: plain Dart, so it's tested without a device.

// ── folding ──

const _plain = <String, String>{
  'a': 'àáâãäåāăąǎạảấầẩẫậắằẳẵặ',
  'c': 'çćĉċč',
  'd': 'ďđð',
  'e': 'èéêëēĕėęěẹẻẽếềểễệ',
  'g': 'ĝğġģ',
  'h': 'ĥħ',
  'i': 'ìíîïĩīĭįıǐỉị',
  'j': 'ĵ',
  'k': 'ķ',
  'l': 'ĺļľŀł',
  'n': 'ñńņňŉ',
  'o': 'òóôõöøōŏőǒọỏốồổỗộớờởỡợơ',
  'r': 'ŕŗř',
  's': 'śŝşšș',
  't': 'ţťŧț',
  'u': 'ùúûüũūŭůűųǔụủứừửữựư',
  'w': 'ŵ',
  'y': 'ýÿŷỳỵỷỹ',
  'z': 'źżž',
  'ss': 'ß',
  'ae': 'æ',
  'oe': 'œ',
  'th': 'þ',
  // (as the server does: the marks on these letters don't count either)
  'и': 'й',
  'е': 'ё',
  'α': 'ά',
  'ε': 'έ',
  'η': 'ή',
  'ι': 'ίϊΐ',
  'ο': 'ό',
  'υ': 'ύϋΰ',
  'ω': 'ώ',
};

final Map<int, String> _plainOf = {
  for (final e in _plain.entries)
    for (final r in e.value.runes) r: e.key,
};

final _letterOrDigit = RegExp(r'[\p{L}\p{N}]', unicode: true);
final _letter = RegExp(r'\p{L}', unicode: true);
final _digit = RegExp(r'\p{N}', unicode: true);
final _mark = RegExp(r'\p{M}', unicode: true);

bool _isLower(int c) => c >= 0x61 && c <= 0x7a;
bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
bool _alpha(int c) => _isLower(c) || (c > 0x7f && _letter.hasMatch(String.fromCharCode(c)));
bool _numeric(int c) => _isDigit(c) || (c > 0x7f && _digit.hasMatch(String.fromCharCode(c)));

/// A name as search compares it: lower case, accents and apostrophes gone, `&` as "and", every other sign a
/// space, one space between words. "Beyoncé" → "beyonce", "AC/DC" → "ac dc", "Don't" → "dont", "P!nk" → "pink",
/// "Ke$ha" → "kesha".
String fold(String s) {
  final r = s.toLowerCase().runes.toList();
  final out = StringBuffer();
  var open = false; // a word is being written (the last thing written isn't a space)
  void space() {
    if (open) out.write(' ');
    open = false;
  }

  void put(String t) {
    out.write(t);
    open = true;
  }

  for (var i = 0; i < r.length; i++) {
    final c = r[i];
    if (_isLower(c) || _isDigit(c)) {
      out.writeCharCode(c);
      open = true;
      continue;
    }
    if (c == 0x20) {
      space();
      continue;
    }
    final before = i == 0 ? 0x20 : r[i - 1], after = i + 1 < r.length ? r[i + 1] : 0x20;
    switch (c) {
      case 0x27 || 0x2019 || 0x2018 || 0x2bc || 0x60 || 0xb4: // ' ’ ‘ ʼ ` ´
        break;
      case 0x26: // &
        space();
        out.write('and ');
        open = false;
      // letters written as signs: P!nk, Ke$ha, A$AP, $uicideboy$ (but not "$100", "Wham!")
      case 0x21 when _alpha(before) && _alpha(after):
        put('i');
      case 0x24 when _alpha(after) || (_alpha(before) && !_numeric(after)):
        put('s');
      default:
        final plain = _plainOf[c];
        if (plain != null) {
          put(plain);
        } else if (c < 0x80) {
          space();
        } else {
          final ch = String.fromCharCode(c);
          if (_mark.hasMatch(ch)) {
            // an accent written on its own: gone
          } else if (_letterOrDigit.hasMatch(ch)) {
            put(ch);
          } else {
            space();
          }
        }
    }
  }
  return out.toString().trimRight();
}

/// How many single-letter slips (one changed, added, dropped, or two swapped) turn [a] into [b], when that's
/// at most [max] (else null).
int? slips(String a, String b, int max) {
  final n = a.length, m = b.length;
  if ((n - m).abs() > max) return null;
  var before = List<int>.filled(m + 1, 0), prev = List<int>.generate(m + 1, (j) => j), cur = List<int>.filled(m + 1, 0);
  for (var i = 1; i <= n; i++) {
    cur[0] = i;
    var least = i;
    final ai = a.codeUnitAt(i - 1);
    for (var j = 1; j <= m; j++) {
      final bj = b.codeUnitAt(j - 1);
      var d = prev[j - 1] + (ai == bj ? 0 : 1);
      if (prev[j] + 1 < d) d = prev[j] + 1;
      if (cur[j - 1] + 1 < d) d = cur[j - 1] + 1;
      if (i > 1 && j > 1 && ai == b.codeUnitAt(j - 2) && a.codeUnitAt(i - 2) == bj && before[j - 2] + 1 < d) {
        d = before[j - 2] + 1;
      }
      cur[j] = d;
      if (d < least) least = d;
    }
    if (least > max) return null;
    final t = before;
    before = prev;
    prev = cur;
    cur = t;
  }
  return prev[m] <= max ? prev[m] : null;
}

// ── what was typed ──

/// What was typed, taken apart: the words (each folded; a "quoted phrase" stays together) and the filters.
class SearchQuery {
  SearchQuery._();

  final List<String> terms = [];
  final List<String> artist = [], album = [], title = [], genre = [];
  (int, int)? years;

  /// `lyrics:` and what follows it: the songs' words are searched instead of their names.
  String? lyrics;

  static final _space = RegExp(r'\s');
  static const _keys = {'artist', 'album', 'title', 'song', 'track', 'genre', 'year', 'lyrics', 'lyric'};

  /// The value at the start of [s] (quoted, or up to the next space), and what follows it.
  static (String, String) _value(String s) {
    if (s.startsWith('"')) {
      final end = s.indexOf('"', 1);
      return end < 0 ? (s.substring(1), '') : (s.substring(1, end), s.substring(end + 1));
    }
    final end = s.indexOf(_space);
    return end < 0 ? (s, '') : (s.substring(0, end), s.substring(end));
  }

  static (int, int)? _years(String v) {
    v = v.trim().toLowerCase();
    int? year(String s) {
      final y = int.tryParse(s.trim());
      return y != null && y >= 1000 && y <= 9999 ? y : null;
    }

    if (v.endsWith('s')) {
      // a decade: 1990s, 90s, 00s
      final d = v.substring(0, v.length - 1);
      int? from;
      if (d.length == 4) {
        from = year(d);
      } else if (d.length == 2) {
        final n = int.tryParse(d);
        if (n != null && n >= 0) from = n < 30 ? 2000 + n : 1900 + n;
      }
      return from != null && from % 10 == 0 ? (from, from + 9) : null;
    }
    for (final sep in const ['..', '-', '–']) {
      final i = v.indexOf(sep);
      if (i < 0) continue;
      final a = year(v.substring(0, i)), b = year(v.substring(i + sep.length));
      if (a == null || b == null) return null;
      return a <= b ? (a, b) : (b, a);
    }
    final y = year(v);
    return y == null ? null : (y, y);
  }

  factory SearchQuery.parse(String q) {
    final out = SearchQuery._();
    var rest = q.trim();
    while (rest.isNotEmpty) {
      final wordEnd = rest.indexOf(_space);
      final word = wordEnd < 0 ? rest : rest.substring(0, wordEnd);
      final colon = word.indexOf(':');
      final key = colon < 0 ? '' : word.substring(0, colon).toLowerCase();
      if (!_keys.contains(key)) {
        final (v, r) = _value(rest);
        final f = fold(v);
        if (f.isNotEmpty) out.terms.add(f);
        rest = r.trimLeft();
        continue;
      }
      final after = rest.substring(colon + 1).trimLeft();
      if (key.startsWith('lyric')) {
        // everything after it (or just what's in quotes, when more follows)
        final (v, r) = after.startsWith('"') ? _value(after) : (after, '');
        if (v.trim().isNotEmpty) out.lyrics = v.trim();
        rest = r.trimLeft();
        continue;
      }
      final (v, r) = _value(after);
      rest = r.trimLeft();
      if (key == 'year') {
        out.years = _years(v) ?? out.years;
        continue;
      }
      final f = fold(v);
      if (f.isEmpty) continue;
      (switch (key) {
        'artist' => out.artist,
        'album' => out.album,
        'genre' => out.genre,
        _ => out.title,
      }).add(f);
    }
    return out;
  }

  /// Whether a filter on the names is set.
  bool get narrows => artist.isNotEmpty || album.isNotEmpty || title.isNotEmpty || genre.isNotEmpty || years != null;

  /// Whether anything but `lyrics:` was typed.
  bool get hasNames => terms.isNotEmpty || narrows;

  /// Whether it uses anything only a search that knows the filters understands.
  bool get hasFilters => narrows || lyrics != null;
}

// ── the words there are ──

class _Word {
  _Word(this.key, this.term);
  final String key; // as it's compared: a folded word, or a name's words run together ("acdc")
  final String term; // what to look for when it stands in for a misspelt word ("ac dc")
  int count = 0;
}

class _Vocab {
  _Vocab(Map<String, _Word> words) : _w = words.values.toList()..sort((a, b) => a.key.compareTo(b.key));
  final List<_Word> _w;

  /// How often [w] is there as a whole word, and whether a word starts with it.
  (int, bool) knows(String w) {
    var lo = 0, hi = _w.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_w[mid].key.compareTo(w) < 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo >= _w.length) return (0, false);
    final x = _w[lo];
    return x.key == w ? (x.count, true) : (0, x.key.startsWith(w));
  }

  /// The words nearest to [w] (one slip for 4 or 5 letters, two from 6), the nearest and most common first.
  List<(String, int)> near(String w) {
    if (w.length < 4) return const [];
    final max = w.length <= 5 ? 1 : 2;
    final found = <(int, int, String)>[];
    for (final x in _w) {
      if ((x.key.length - w.length).abs() > max) continue;
      final d = slips(w, x.key, max);
      // two slips: only with the same first letter (fewer far-fetched guesses)
      if (d == 1 || (d == 2 && x.key.codeUnitAt(0) == w.codeUnitAt(0))) found.add((d!, x.count, x.term));
    }
    if (found.isEmpty) return const [];
    found.sort((a, b) {
      if (a.$1 != b.$1) return a.$1 - b.$1;
      if (a.$2 != b.$2) return b.$2 - a.$2;
      return a.$3.compareTo(b.$3);
    });
    final best = found.first.$1;
    return [for (final f in found.where((f) => f.$1 == best).take(5)) (f.$3, f.$1)];
  }

  /// What may stand in for [w]: nothing for a word that's there (or the start of one, still being typed),
  /// unless [always]; a rare word also brings a much more common near one ("beetles" → "beatles").
  List<(String, int)> standIns(String w, bool always) {
    if (w.contains(' ')) return const [];
    final (count, starts) = knows(w);
    if (!always && count == 0 && starts) return const [];
    final n = near(w);
    if (always || count == 0) return n;
    if (count >= 3) return const [];
    final much = count * 10 > 10 ? count * 10 : 10;
    return [
      for (final t in n)
        if (knows(t.$1).$1 >= much) t,
    ];
  }
}

// ── matching ──

/// Where [term] is in [field] (both folded): 4 as a whole word (or words), 3 at the start of one, 2 inside one,
/// 0 nowhere.
int _place(String field, String term) {
  if (term.isEmpty || term.length > field.length) return 0;
  var best = 0;
  for (var i = field.indexOf(term); i >= 0; i = field.indexOf(term, i + 1)) {
    final starts = i == 0 || field.codeUnitAt(i - 1) == 0x20;
    final end = i + term.length;
    final ends = end == field.length || field.codeUnitAt(end) == 0x20;
    final t = starts && ends ? 4 : (starts ? 3 : 2);
    if (t > best) best = t;
    if (best == 4) break;
  }
  return best;
}

/// Whether [tight] (no spaces) is whole words of [field] run together: "acdc" in "ac dc", "ledzeppelin" in
/// "led zeppelin live".
bool _runTogether(String field, String tight) {
  final first = tight.codeUnitAt(0);
  starts:
  for (var start = 0; start < field.length; start++) {
    if (field.codeUnitAt(start) != first || (start > 0 && field.codeUnitAt(start - 1) != 0x20)) continue;
    var i = start, j = 0, crossed = false;
    while (j < tight.length) {
      if (i >= field.length) continue starts;
      final c = field.codeUnitAt(i);
      if (c == 0x20) {
        crossed = true;
      } else if (c == tight.codeUnitAt(j)) {
        j++;
      } else {
        continue starts;
      }
      i++;
    }
    if (crossed && (i == field.length || field.codeUnitAt(i) == 0x20)) return true;
  }
  return false;
}

/// One thing to look for, with what may stand in for it when it's misspelt.
class _Term {
  _Term(this.text, this.alts) : tight = text.replaceAll(' ', '');
  final String text, tight;
  final List<(String, int)> alts;

  /// How well it's in [field]: 100 a whole word, 80 the start of one, 50 inside one, 30 words run together,
  /// 40 / 20 a near word (one slip / two), 0 not there.
  int hit(String field) {
    switch (_place(field, text)) {
      case 4:
        return 100;
      case 3:
        return 80;
      case 2:
        return 50;
    }
    if (tight.length >= 3 && _runTogether(field, tight)) return 30;
    var best = 0;
    for (final (alt, d) in alts) {
      if (_place(field, alt) >= 3 && 60 - 20 * d > best) best = 60 - 20 * d;
    }
    return best;
  }
}

/// A song, album or artist as search sees it (its names folded with [fold]).
class SearchEntry {
  const SearchEntry(this.id, this.name, {this.artist = '', this.album = '', this.genre = '', this.year = 0, this.at = 0});
  final String id;
  final String name; // a song's title, an album's or an artist's name
  final String artist, album, genre;
  final int year;
  final int at; // when it came out, where the newer of two that match as well comes first (podcasts)
}

/// What to look for, ready to match.
class _Plan {
  _Plan(SearchQuery q, _Vocab vocab, bool always, this.spare)
    : terms = [for (final t in q.terms) _Term(t, vocab.standIns(t, always))],
      artist = [for (final t in q.artist) _Term(t, vocab.standIns(t, always))],
      album = [for (final t in q.album) _Term(t, vocab.standIns(t, always))],
      title = [for (final t in q.title) _Term(t, vocab.standIns(t, always))],
      genre = q.genre,
      years = q.years,
      joined = q.terms.join(' ');

  final List<_Term> terms, artist, album, title;
  final List<String> genre;
  final (int, int)? years;
  final String joined; // the words together, for "the name is exactly this"
  final int spare; // how many of the words may be missing

  bool get corrected => terms.any((t) => t.alts.isNotEmpty);

  /// The words' score over the fields (each with its weight, in hundredths), or -1 when too many are missing.
  int _words(String a, int wa, [String b = '', int wb = 0, String c = '', int wc = 0]) {
    var total = 0, missing = 0;
    for (final t in terms) {
      var s = t.hit(a) * wa ~/ 100;
      if (wb > 0) {
        final x = t.hit(b) * wb ~/ 100;
        if (x > s) s = x;
      }
      if (wc > 0) {
        final x = t.hit(c) * wc ~/ 100;
        if (x > s) s = x;
      }
      if (s == 0 && ++missing > spare) return -1;
      total += s;
    }
    return total;
  }

  /// A filter's score in its field, or -1 when one of its words isn't there.
  static int _filter(List<_Term> terms, String field) {
    var total = 0;
    for (final t in terms) {
      final s = t.hit(field);
      if (s == 0) return -1;
      total += s ~/ 4;
    }
    return total;
  }

  bool _yearGenre(SearchEntry e) {
    final y = years;
    if (y != null && (e.year < y.$1 || e.year > y.$2)) return false;
    for (final g in genre) {
      if (_place(e.genre, g) == 0) return false;
    }
    return true;
  }

  /// Extra for a name that is what was typed, or starts with it.
  int _exact(String name) {
    if (joined.isEmpty) return 0;
    if (name == joined) return 150;
    if (name.length > joined.length && name.startsWith(joined) && name.codeUnitAt(joined.length) == 0x20) return 60;
    return 0;
  }

  /// A song's score, or -1 when it doesn't match.
  int song(SearchEntry s) {
    if (!_yearGenre(s)) return -1;
    final words = _words(s.name, 100, s.artist, 85, s.album, 60);
    if (words < 0) return -1;
    final t = _filter(title, s.name), ar = _filter(artist, s.artist), al = _filter(album, s.album);
    if (t < 0 || ar < 0 || al < 0) return -1;
    return words + t + ar + al + _exact(s.name);
  }

  int albumScore(SearchEntry a) {
    if (title.isNotEmpty || !_yearGenre(a)) return -1;
    final words = _words(a.name, 100, a.artist, 80);
    if (words < 0) return -1;
    final ar = _filter(artist, a.artist), al = _filter(album, a.name);
    if (ar < 0 || al < 0) return -1;
    return words + ar + al + _exact(a.name);
  }

  int artistScore(SearchEntry a) {
    if (title.isNotEmpty || album.isNotEmpty || genre.isNotEmpty || years != null) return -1;
    final words = _words(a.name, 100);
    if (words < 0) return -1;
    final ar = _filter(artist, a.name);
    if (ar < 0) return -1;
    return words + ar + _exact(a.name);
  }

  /// A plain name's score (a playlist, a genre): every word in it.
  int nameScore(String name) {
    if (terms.isEmpty) return -1;
    final words = _words(name, 100);
    return words < 0 ? -1 : words + _exact(name);
  }
}

/// What matched, best first: ids.
class SearchFound {
  SearchFound({this.songs = const [], this.albums = const [], this.artists = const [], this.loose = false});
  final List<String> songs, albums, artists;

  /// Not found as typed: a near word stood in for one, or one was left out.
  final bool loose;
  bool get isEmpty => songs.isEmpty && albums.isEmpty && artists.isEmpty;
}

/// Lets the app draw a frame now and then during a long search (a very large library on a slow phone).
class Breath {
  final _sw = Stopwatch()..start();
  Future<void> take() async {
    if (_sw.elapsedMilliseconds < 8) return;
    await Future<void>.delayed(Duration.zero);
    _sw.reset();
  }
}

/// Names to search, folded once, with the words in them.
class SearchIndex {
  SearchIndex._(this.songs, this.albums, this.artists, this._vocab);

  final List<SearchEntry> songs, albums, artists;
  final _Vocab _vocab;

  static const _chunk = 2048;

  /// From names already folded. (The same artist and album names come once a song: fold them once, see
  /// [Folder].)
  factory SearchIndex({
    List<SearchEntry> songs = const [],
    List<SearchEntry> albums = const [],
    List<SearchEntry> artists = const [],
    Iterable<String> names = const [],
  }) {
    final words = <String, _Word>{};
    void count(String name) {
      for (final w in name.split(' ')) {
        if (w.length >= 3) (words[w] ??= _Word(w, w)).count++;
      }
    }

    final named = <String>{};
    for (final s in songs) {
      count(s.name);
      named.add(s.artist);
    }
    for (final a in albums) {
      count(a.name);
      named.add(a.artist);
    }
    for (final a in artists) {
      named.add(a.name);
    }
    for (final n in names) {
      count(n);
    }
    // every artist named (their words count once an artist, not once a song)
    for (final name in named) {
      if (name.isEmpty) continue;
      count(name);
      // a name of a few words is also known run together: "acdc", "ledzeppelin"
      final n = ' '.allMatches(name).length + 1;
      if (n >= 2 && n <= 4) (words[name.replaceAll(' ', '')] ??= _Word(name.replaceAll(' ', ''), name)).count++;
    }
    return SearchIndex._(songs, albums, artists, _Vocab(words));
  }

  List<_Plan> _plans(SearchQuery q, {bool spare = true}) => [
    _Plan(q, _vocab, false, 0), // as typed (words the library doesn't have: the nearest it has)
    _Plan(q, _vocab, true, 0), // every word may be a near one
    if (spare && q.terms.length >= 3) _Plan(q, _vocab, true, 1), // and one may be missing
  ];

  static List<String> _best(List<SearchEntry> all, List<int> at, List<int> scores, int limit) {
    final order = List<int>.generate(at.length, (i) => i)
      ..sort((x, y) {
        if (scores[x] != scores[y]) return scores[y] - scores[x];
        final a = all[at[x]], b = all[at[y]];
        if (a.at != b.at) return b.at - a.at;
        final n = a.name.compareTo(b.name);
        return n != 0 ? n : a.id.compareTo(b.id);
      });
    return [for (final i in order.take(limit)) all[at[i]].id];
  }

  /// What matches, best first. Tried as typed (misspelt words corrected); when that finds nothing at all, with
  /// every word allowed a near one; then, for three words or more, with one of them missing.
  Future<SearchFound> find(SearchQuery q, {int songs = 100, int albums = 50, int artists = 30}) async {
    if (!q.hasNames) return SearchFound();
    final breath = Breath();
    final plans = _plans(q);
    for (var p = 0; p < plans.length; p++) {
      final plan = plans[p];
      final sAt = <int>[], sScore = <int>[], alAt = <int>[], alScore = <int>[], arAt = <int>[], arScore = <int>[];
      for (var from = 0; from < this.songs.length; from += _chunk) {
        _scan(this.songs, plan.song, from, sAt, sScore);
        await breath.take();
      }
      for (var from = 0; from < this.albums.length; from += _chunk) {
        _scan(this.albums, plan.albumScore, from, alAt, alScore);
        await breath.take();
      }
      for (var from = 0; from < this.artists.length; from += _chunk) {
        _scan(this.artists, plan.artistScore, from, arAt, arScore);
        await breath.take();
      }
      if (sAt.isEmpty && alAt.isEmpty && arAt.isEmpty && p + 1 < plans.length) continue;
      return SearchFound(
        songs: _best(this.songs, sAt, sScore, songs),
        albums: _best(this.albums, alAt, alScore, albums),
        artists: _best(this.artists, arAt, arScore, artists),
        loose: p > 0 || plan.corrected,
      );
    }
    return SearchFound();
  }

  static void _scan(List<SearchEntry> all, int Function(SearchEntry) score, int from, List<int> at, List<int> scores) {
    final to = from + _chunk < all.length ? from + _chunk : all.length;
    for (var i = from; i < to; i++) {
      final s = score(all[i]);
      if (s >= 0) {
        at.add(i);
        scores.add(s);
      }
    }
  }

  /// The songs that match, best first, at once (for a short list: the files on this device). Without [spare],
  /// every word has to be there.
  List<String> songsNow(SearchQuery q, {int limit = 100, bool spare = true}) {
    if (!q.hasNames) return const [];
    for (final plan in _plans(q, spare: spare)) {
      final at = <int>[], scores = <int>[];
      for (var from = 0; from < songs.length; from += _chunk) {
        _scan(songs, plan.song, from, at, scores);
      }
      if (at.isNotEmpty) return _best(songs, at, scores, limit);
    }
    return const [];
  }
}

/// Folds names, remembering the ones it has seen (an artist's name comes once a song).
class Folder {
  final _seen = <String, String>{};
  String call(String s) => _seen[s] ??= fold(s);
}

/// The [names] that have every word of [text] (misspelt or not), best first: for short lists searched as they
/// are (playlists, genres). Gives their places in [names].
List<int> matchNames(String text, List<String> names) {
  final q = SearchQuery.parse(text);
  if (q.terms.isEmpty || q.hasFilters) return const [];
  final folded = [for (final n in names) fold(n)];
  final index = SearchIndex(names: folded);
  for (final plan in [_Plan(q, index._vocab, false, 0), _Plan(q, index._vocab, true, 0)]) {
    final hits = <(int, int)>[];
    for (var i = 0; i < folded.length; i++) {
      final s = plan.nameScore(folded[i]);
      if (s >= 0) hits.add((s, i));
    }
    if (hits.isEmpty) continue;
    hits.sort((a, b) => a.$1 != b.$1 ? b.$1 - a.$1 : folded[a.$2].compareTo(folded[b.$2]));
    return [for (final h in hits) h.$2];
  }
  return const [];
}

// ── the words of a song ──

/// A song found by its lyrics, with the line that has the words.
class LyricFind<T> {
  const LyricFind(this.item, this.line);
  final T item;
  final String line;
}

/// Whether [text] (folded) has every one of the [words] (folded) as a word of its own; the last may be the
/// start of one (it's still being typed).
bool hasWords(String text, List<String> words) {
  for (var i = 0; i < words.length; i++) {
    final p = _place(text, words[i]);
    if (p != 4 && !(p == 3 && i == words.length - 1)) return false;
  }
  return true;
}

/// The best line of [lines] for the [words] (folded): how many of them it has (0: none), and which line.
/// The last word may be the start of one (it's still being typed).
(int, String) bestLyricLine(List<String> words, Iterable<String> lines) {
  var best = 0, line = '';
  for (final l in lines) {
    if (l.trim().isEmpty) continue;
    final f = fold(l);
    var n = 0;
    for (var i = 0; i < words.length; i++) {
      final p = _place(f, words[i]);
      if (p == 4 || (p == 3 && i == words.length - 1)) n++;
    }
    if (n > best) {
      best = n;
      line = l.trim();
      if (best == words.length) break;
    }
  }
  return (best, line);
}
