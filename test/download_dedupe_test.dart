import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Song s(String title, int? duration, {String artist = 'Test Band', String id = 'x'}) =>
      Song(id: id, title: title, artist: artist, duration: duration);
  bool same(Song a, Song b) => DownloadsNotifier.sameRecording(a, b);

  test('the same recording twice is stored once: lengths within 2 s', () {
    expect(same(s('Test Song', 200), s('Test Song', 202)), isTrue);
    expect(same(s('Test Song', 200), s('Test Song', 203)), isFalse);
    expect(same(s('Test Song (2011 Remaster)', 200), s('Test Song', 201)), isTrue);
    expect(same(s('Test Song - Remastered 2009', 200), s('Test Song', 200)), isTrue);
  });

  test("an unknown length isn't taken for the same", () {
    expect(same(s('Test Song', null), s('Test Song', 200)), isFalse);
    expect(same(s('Test Song', null), s('Test Song', null)), isFalse);
  });

  test('edits, versions, mixes and live takes are other recordings', () {
    for (final other in [
      'Test Song (Radio Edit)',
      'Test Song (Acoustic Version)',
      'Test Song (Live)',
      'Test Song (Club Mix)',
      'Test Song - Single Version',
      'Test Song (2011 Remastered Version)',
      'Test Song - Live 2009 Remaster',
    ]) {
      expect(same(s(other, 200), s('Test Song', 200)), isFalse, reason: other);
    }
    expect(same(s('Test Song (Radio Edit)', 200), s('Test Song (Radio Edit)', 201)), isTrue);
  });

  test("songs that only share a name aren't the same recording", () {
    // an Intro on every album, and names with nothing in them
    for (final (a, b) in [
      ('Intro', 'Intro'),
      ('Interlude 2', 'Interlude 2'),
      ('Untitled', 'Untitled'),
      ('?', '...'),
      ('Track 01', 'Track 01'),
      ('II. Allegro ma non troppo', 'II. Allegro ma non troppo'),
      ('Test Song (Live)', 'Test Song (Live)'),
    ]) {
      expect(same(s(a, 60), s(b, 60)), isFalse, reason: a);
    }
    expect(same(s('Test Song', 60, artist: ''), s('Test Song', 60, artist: '')), isFalse);
    expect(same(s('Introducing the Band', 60), s('Introducing the Band', 60)), isTrue);
    expect(same(s('1979', 260), s('1979', 260)), isTrue);
  });

  test("the recording's own code tells where the name doesn't; two places on one album are two songs", () {
    Song at(String album, int track, {String isrc = '', String title = 'Intro'}) => Song(
      id: '$album$track', title: title, artist: 'Test Band', albumId: album, track: track, duration: 60, isrc: isrc,
    );
    expect(same(at('a', 1, isrc: 'XX1'), at('b', 1, isrc: 'XX1')), isTrue);
    expect(same(at('a', 1, isrc: 'XX1'), at('b', 1, isrc: 'XX2')), isFalse);
    expect(same(at('a', 1, title: 'Test Song'), at('a', 9, title: 'Test Song')), isFalse);
    expect(same(at('a', 1, title: 'Test Song'), at('b', 9, title: 'Test Song')), isTrue);
  });
}
