// Saving an edited playlist: what's sent so nobody's changes are lost (planPlaylistSave), and finding a song's
// row again after the playlist changed (nearestIndex).
import 'package:encore_core/data/playlist_add.dart';
import 'package:flutter_test/flutter_test.dart';

/// What the server has after the save is sent: [append] first, then [removeIndexes] out of the list as it was.
List<String> apply(List<String> now, PlaylistSave s) {
  final out = [...now, ...s.append];
  for (final i in [...s.removeIndexes]..sort((a, b) => b - a)) {
    out.removeAt(i);
  }
  return out;
}

void main() {
  PlaylistSave plan(List<String> before, List<String> edited, List<String> now) =>
      planPlaylistSave(before: before, edited: edited, now: now);

  test('nothing changed: nothing is sent', () {
    final s = plan(['a', 'b'], ['a', 'b'], ['a', 'b']);
    expect(s.changed, isFalse);
    expect(s.ids, ['a', 'b']);
  });

  test('a song taken out: only its position is sent', () {
    final s = plan(['a', 'b', 'c'], ['a', 'c'], ['a', 'b', 'c']);
    expect(s.append, isEmpty);
    expect(s.removeIndexes, [1]);
    expect(apply(['a', 'b', 'c'], s), ['a', 'c']);
  });

  test('songs added at the end: only they are sent', () {
    final s = plan(['a'], ['a', 'x', 'y'], ['a']);
    expect(s.append, ['x', 'y']);
    expect(s.removeIndexes, isEmpty);
  });

  test('a song moved: the list ends up in the new order', () {
    final now = ['a', 'b', 'c', 'd'];
    final s = plan(now, ['d', 'a', 'b', 'c'], now);
    expect(apply(now, s), ['d', 'a', 'b', 'c']);
    final t = plan(now, ['b', 'c', 'd', 'a'], now);
    expect(t.removeIndexes, [0]);
    expect(t.append, ['a']);
  });

  test('a song someone added while you edited is kept, at the end', () {
    final s = plan(['a', 'b', 'c'], ['c', 'a'], ['a', 'b', 'c', 'friend']);
    expect(s.keptAdded, 1);
    expect(s.ids, ['c', 'a', 'friend']);
    expect(apply(['a', 'b', 'c', 'friend'], s), ['c', 'a', 'friend']);
  });

  test("a song someone took out meanwhile stays out, though you didn't touch it", () {
    final s = plan(['a', 'b', 'c'], ['a', 'b', 'c', 'x'], ['a', 'c']);
    expect(s.ids, ['a', 'c', 'x']);
    expect(apply(['a', 'c'], s), ['a', 'c', 'x']);
  });

  test('you and a friend added the same song: it is there once', () {
    final s = plan(['a'], ['a', 'x'], ['a', 'x']);
    expect(s.keptAdded, 0);
    expect(s.ids, ['a', 'x']);
    expect(s.changed, isFalse);
  });

  test('a song in twice: taking out one copy keeps the other', () {
    final s = plan(['a', 'b', 'a'], ['a', 'b'], ['a', 'b', 'a']);
    expect(s.removeIndexes, [2]);
    expect(apply(['a', 'b', 'a'], s), ['a', 'b']);
  });

  test('nearestIndex: where it was, else the nearest copy, else -1', () {
    expect(nearestIndex(['a', 'b', 'c'], 'b', 1), 1);
    expect(nearestIndex(['x', 'a', 'b', 'c'], 'b', 1), 2);
    expect(nearestIndex(['b', 'a', 'a', 'a', 'b'], 'b', 3), 4);
    expect(nearestIndex(['a', 'c'], 'b', 1), -1);
  });

  test('othersChanged: only when the playlist on the server differs from where you started', () {
    expect(plan(['a', 'b'], ['b', 'a'], ['a', 'b']).othersChanged, isFalse);
    expect(plan(['a', 'b'], ['b', 'a'], ['a', 'b', 'c']).othersChanged, isTrue);
    expect(plan(['a', 'b'], ['b', 'a'], ['a']).othersChanged, isTrue);
  });
}
