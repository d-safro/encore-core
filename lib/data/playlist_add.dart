// The rules for adding many songs (a whole album, say) to a playlist, and for saving an edited one, kept apart
// from the screens so they can be tested.
import 'dart:math' as math;

import 'models.dart';
import 'subsonic.dart';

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
/// added while you were editing (Chorus, another device), kept at the end; [othersChanged] whether anyone changed
/// it at all meanwhile. It's sent as one updatePlaylist: [removeIndexes] (positions in the playlist as it was just
/// before saving, as Subsonic counts them: before the songs added in the same call) and [append] (added at the
/// end). The whole list is never replaced, and the start of it that didn't change isn't touched.
class PlaylistSave {
  const PlaylistSave(this.ids, this.keptAdded, this.append, this.removeIndexes, {this.othersChanged = false});
  final List<String> ids;
  final int keptAdded;
  final List<String> append;
  final List<int> removeIndexes;
  final bool othersChanged;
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
  var same = before.length == now.length;
  for (var i = 0; same && i < now.length; i++) {
    same = before[i] == now[i];
  }
  return PlaylistSave(ids, added.length, ids.sublist(j), remove, othersChanged: !same);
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

/// A ⬇ song on its way into a playlist: the server lists it at the end (Conductor adds it from its downloads, it
/// isn't one of the playlist's entries), so it's never counted, moved, removed or sent again (that would ask for
/// it once more).
bool isPendingSong(Song s) => s.isLookup || s.id.startsWith('dz-');

/// The playlist's own songs as the server lists them now, in order, without ⬇ ones. Positions in this list are
/// the ones updatePlaylist's songIndexToRemove counts (songs whose file is missing aren't listed, and the server
/// keeps them).
Future<List<String>> playlistEntryIds(SubsonicClient c, String id) async =>
    [for (final s in (await c.playlist(id)).songs) if (!isPendingSong(s)) s.id];

/// Sends [plan] as one updatePlaylist (removals counted before the additions, as every server does); never
/// replaces the whole list. Nothing changes when it fails.
Future<void> sendPlaylistSave(SubsonicClient c, String id, PlaylistSave plan) async {
  if (!plan.changed) return;
  await c.updatePlaylist(
    id,
    add: plan.append.isEmpty ? null : plan.append,
    removeIndexes: plan.removeIndexes.isEmpty ? null : plan.removeIndexes,
  );
}

/// Saves [edited] (the songs as you left them, from [before]) after reading the playlist again, so a song someone
/// added meanwhile stays (see planPlaylistSave).
Future<PlaylistSave> savePlaylistSongs(SubsonicClient c, String id, List<String> before, List<String> edited) async {
  final now = await playlistEntryIds(c, id);
  final plan = planPlaylistSave(before: before, edited: edited, now: now);
  await sendPlaylistSave(c, id, plan);
  return plan;
}

/// Puts [songId] back at [at] (Undo of a removal): a plain add when that's the end, else the songs after it are
/// taken out and added again behind it, in the same one call.
Future<void> insertIntoPlaylist(SubsonicClient c, String id, String songId, int at) async {
  final now = await playlistEntryIds(c, id);
  final i = at.clamp(0, now.length);
  final plan = planPlaylistSave(before: now, edited: [...now.take(i), songId, ...now.skip(i)], now: now);
  await sendPlaylistSave(c, id, plan);
}
