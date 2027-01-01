import 'models.dart';
import 'search_text.dart';

/// The podcasts you follow, ready to search by name on this device (so it works with any server, and offline):
/// shows by their name or whoever makes them, episodes by their title. It forgives as the search for music does
/// (search_text.dart). Plain Dart, no Flutter.
class PodcastNames {
  PodcastNames(this.shows, {this.complete = true, this.supported = true});

  final List<PodcastChannel> shows; // with their episodes
  /// Whether this is the server's whole answer (not the copy on this device, shown while that one comes).
  final bool complete;

  /// Whether the server does podcasts at all (Navidrome doesn't): no use offering more of them otherwise.
  final bool supported;

  static const none = PodcastsFound();

  late final Map<String, PodcastChannel> _show = {for (final s in shows) s.id: s};
  late final Map<String, PodcastEpisode> _episode = {
    for (final s in shows)
      for (final e in s.episodes) e.id: e,
  };

  late final _shows = SearchIndex(
    songs: [for (final s in shows) SearchEntry(s.id, fold(s.title), artist: fold(s.author), at: _at(s.latest))],
  );

  /// An episode is also known by its show's name, so "listening room cities" finds one about cities.
  late final _episodes = SearchIndex(
    songs: [
      for (final s in shows)
        for (final (title, maker) in [(fold(s.title), fold(s.author))])
          for (final e in s.episodes) SearchEntry(e.id, fold(e.title), album: title, artist: maker, at: _at(e.published)),
    ],
  );

  static int _at(DateTime? d) => d == null ? 0 : d.millisecondsSinceEpoch ~/ 1000;

  String? _asked;
  PodcastsFound _found = none;

  /// What matches, best first (of two as good, the newer). The filters (artist:, lyrics:, …) are about music:
  /// nothing then. Asking the same again costs nothing (a page asks each time it's drawn).
  PodcastsFound find(String text) {
    if (text == _asked) return _found;
    _asked = text;
    return _found = _find(SearchQuery.parse(text));
  }

  PodcastsFound _find(SearchQuery q) {
    if (shows.isEmpty || q.terms.isEmpty || q.hasFilters) return none;
    var found = _shows.songsNow(q, limit: 12, spare: false);
    var episodes = const <String>[];
    if (found.isEmpty) {
      episodes = _episodes.songsNow(q, limit: _most, spare: false);
      // a word too many ("… podcast"): the show without it
      if (episodes.isEmpty) found = _shows.songsNow(q, limit: 12);
    } else {
      // a show's name was typed: not every episode of it, only those that have the words in their own title
      final named = [
        for (final e in _episodes.songs)
          if (hasWords(e.name, q.terms)) e,
      ]..sort((a, b) => b.at - a.at);
      episodes = [for (final e in named.take(_most)) e.id];
    }
    final matches = [for (final id in found) _show[id]!];
    return PodcastsFound(
      shows: matches,
      episodes: [for (final id in episodes) _episode[id]!],
      exact: matches.any((s) => hasWords(fold('${s.title} ${s.author}'), q.terms)),
    );
  }

  static const _most = 50;
}

class PodcastsFound {
  const PodcastsFound({this.shows = const [], this.episodes = const [], this.exact = false});
  final List<PodcastChannel> shows;
  final List<PodcastEpisode> episodes;

  /// A show is called what was typed (not a guess at a misspelt word).
  final bool exact;
  bool get isEmpty => shows.isEmpty && episodes.isEmpty;
}
