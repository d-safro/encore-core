import 'dart:convert';

import '../core/settings.dart';

// Where you stopped in the podcast episodes heard on this device. The server keeps your place too (and that's what
// your other devices go by), but a page that stayed open still has the place from when it loaded, and what's heard
// while the server is away can only be told to it later.

/// A place in an episode: [position] ms (0 when [played], as the server keeps it), as it was at [at] (ms since
/// 1970); [sent]: the server knows it.
class EpisodePlace {
  const EpisodePlace(this.position, {this.played = false, required this.at, this.sent = false});
  final int position, at;
  final bool played, sent;

  Map<String, dynamic> toJson() => {'position': position, 'played': played, 'at': at, 'sent': sent};
  static EpisodePlace? fromJson(Object? j) => j is Map && j['position'] is num && j['at'] is num
      ? EpisodePlace(
          (j['position'] as num).toInt(),
          played: j['played'] == true,
          at: (j['at'] as num).toInt(),
          sent: j['sent'] == true,
        )
      : null;
}

const _key = 'episodePlaces'; // per server (see data/account.dart)
const _bookKey = 'bookPlaces'; // the places in audiobooks that Audiobookshelf was told last, by book id

Map<String, EpisodePlace> episodePlaces({bool books = false}) {
  try {
    final j = jsonDecode(prefs.getString(books ? _bookKey : _key) ?? '{}') as Map;
    return {for (final e in j.entries) '${e.key}': ?EpisodePlace.fromJson(e.value)};
  } catch (_) {
    return {};
  }
}

/// Keeps [place] for the episode [id] (null: forgets it). The oldest go once there are many, but none that the
/// server hasn't been told.
void keepEpisodePlace(String id, EpisodePlace? place, {bool book = false}) {
  final all = episodePlaces(books: book)..remove(id);
  if (place != null) all[id] = place;
  final old = [for (final e in all.entries) if (e.value.sent) e.key]..sort((a, b) => all[a]!.at.compareTo(all[b]!.at));
  for (final k in old.take(all.length - 200 < 0 ? 0 : all.length - 200)) {
    all.remove(k);
  }
  prefs.setString(book ? _bookKey : _key, jsonEncode({for (final e in all.entries) e.key: e.value.toJson()}));
}

/// The server has been told [place] (kept as told, unless you've heard more meanwhile).
void episodePlaceSent(String id, EpisodePlace place) {
  if (episodePlaces()[id]?.at != place.at) return;
  keepEpisodePlace(id, EpisodePlace(place.position, played: place.played, at: place.at, sent: true));
}

/// An episode goes into the queue: the place its page shows ([position] ms) is where its turn starts, when nothing is
/// known here yet.
void episodePlaceSeen(String id, int position) {
  if (position <= 0 || episodePlaces().containsKey(id)) return;
  keepEpisodePlace(id, EpisodePlace(position, at: DateTime.now().millisecondsSinceEpoch, sent: true));
}

/// Whether the server's place ([position] ms) goes before [mine]: another device moved it. One it hasn't been
/// told yet only loses to a place further on.
bool serverPlaceWins(EpisodePlace mine, int position) =>
    mine.sent ? position != mine.position : !mine.played && position > mine.position;
