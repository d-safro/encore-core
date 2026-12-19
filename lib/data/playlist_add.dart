// The rules for adding many songs (a whole album, say) to a playlist, and for saving an edited one, kept apart
// from the screens so they can be tested.
import 'dart:math' as math;

/// Which of [adding] are already in the playlist, in the order they'd be added.
List<String> alreadyIn(List<String> playlistIds, List<String> adding) {
  final have = playlistIds.toSet();
  return [for (final id in adding) if (have.contains(id)) id];
}

/// What to send: everything, or only the songs the playlist doesn't have yet. The order stays the album's.
List<String> toSend(List<String> playlistIds, List<String> adding, {required bool skipDuplicates}) {
  if (!skipDuplicates) return adding;
  final have = playlistIds.toSet();
  final seen = <String>{};
  return [for (final id in adding) if (!have.contains(id) && seen.add(id)) id];
}

/// For Undo: the positions of the songs we added at the end of the playlist, or null when the playlist
/// changed since (then undoing could remove the wrong songs, so we don't).
List<int>? undoIndexes(List<String> nowIds, int lengthBefore, List<String> added) {
  if (nowIds.length != lengthBefore + added.length) return null;
  for (var i = 0; i < added.length; i++) {
    if (nowIds[lengthBefore + i] != added[i]) return null;
  }
  return [for (var i = 0; i < added.length; i++) lengthBefore + i];
}

/// What saving an edited playlist does. [ids] is the playlist as it will be; [keptAdded] the songs someone else
/// added while you were editing (Chorus, another device), kept at the end. It's written as [append] (added at the
/// end, first) and then [removeIndexes] (positions in the playlist as it was just before saving), never by
/// replacing the whole list: whatever happens between the two, no song is lost, and the first part of the list
/// that didn't change isn't touched.
class PlaylistSave {
  const PlaylistSave(this.ids, this.keptAdded, this.append, this.removeIndexes);
  final List<String> ids;
  final int keptAdded;
  final List<String> append;
  final List<int> removeIndexes;
  bool get changed => append.isNotEmpty || removeIndexes.isNotEmpty;
}

/// Saving an edited playlist without losing anyone else's changes: [before] is the playlist when you started
/// editing, [edited] how you left it, [now] how it is on the server just before saving. Songs added meanwhile are
/// kept (at the end, unless you added the same song yourself), songs removed meanwhile stay removed.
PlaylistSave planPlaylistSave({
  required List<String> before,
  required List<String> edited,
  required List<String> now,
}) {
  Map<String, int> count(List<String> l) {
    final m = <String, int>{};
    for (final id in l) {
      m[id] = (m[id] ?? 0) + 1;
    }
    return m;
  }

  final had = count(before), mine = count(edited), there = count(now);
  // what others added: the copies of a song beyond the ones there were, less the ones you added too
  final youAdded = {for (final e in mine.entries) e.key: math.max(0, e.value - (had[e.key] ?? 0))};
  final seen = <String, int>{};
  final added = <String>[];
  for (final id in now) {
    final k = seen[id] = (seen[id] ?? 0) + 1;
    if (k <= (had[id] ?? 0)) continue;
    if ((youAdded[id] ?? 0) > 0) {
      youAdded[id] = youAdded[id]! - 1;
      continue;
    }
    added.add(id);
  }
  // what others removed: that many copies of the song come out of yours too (the last ones)
  final gone = {for (final e in had.entries) e.key: math.max(0, e.value - (there[e.key] ?? 0))};
  final kept = <String>[];
  for (final id in edited.reversed) {
    if ((gone[id] ?? 0) > 0) {
      gone[id] = gone[id]! - 1;
      continue;
    }
    kept.add(id);
  }
  final ids = [...kept.reversed, ...added];
  // the longest start of the new list that's still in the old one in order stays; the rest is taken out and
  // added again at the end
  final remove = <int>[];
  var j = 0;
  for (var i = 0; i < now.length; i++) {
    if (j < ids.length && ids[j] == now[i]) {
      j++;
    } else {
      remove.add(i);
    }
  }
  return PlaylistSave(ids, added.length, ids.sublist(j), remove);
}

/// Where [id] is in [ids]: at [hint] when it's still there, else the copy of it nearest to [hint]; -1 when it's
/// gone (the playlist changed since it was shown).
int nearestIndex(List<String> ids, String id, int hint) {
  if (hint >= 0 && hint < ids.length && ids[hint] == id) return hint;
  var best = -1;
  for (var i = 0; i < ids.length; i++) {
    if (ids[i] == id && (best < 0 || (i - hint).abs() < (best - hint).abs())) best = i;
  }
  return best;
}
