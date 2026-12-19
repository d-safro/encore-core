// Every screen of the phone app, drawn on a common phone with a pretend server: nothing overflows or throws.
// Run as the phone (see test/support/phone_rig.dart); ENCORE_SHOTS=<folder> keeps a picture of each.
import 'dart:ui' show Size;

import 'package:encore_core/core/appearance.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/phone_rig.dart';

const _pages = {
  'home': '/home',
  'discover': '/discover',
  'library': '/library',
  'library-podcasts': '/library?tab=1',
  'library-albums': '/library?tab=2',
  'library-artists': '/library?tab=3',
  'library-songs': '/library?tab=4',
  'library-liked': '/library?tab=5',
  'library-genres': '/library?tab=6',
  'search': '/search',
  'search-results': '/search?q=light',
  'album': '/album/al2',
  'artist': '/artist/ar6',
  'playlist': '/playlist/pl2',
  'genre': '/genre/Jazz',
  'album-list': '/albums/newest?title=Recently%20added',
  'folders': '/folders',
  'radio': '/radio',
  'liked': '/liked',
  'following': '/following',
  'stats': '/stats',
  'import': '/import',
  'local': '/local',
  'concerts': '/concerts',
  'podcast-add': '/podcasts/add',
  'podcast': '/podcast/pc0',
  'settings': '/settings',
  'people': '/people',
  'account': '/account',
  'appearance': '/appearance',
  'equalizer': '/equalizer',
  'downloads': '/downloads',
  'player': '/player',
  'queue': '/queue',
  'audiobooks': '/audiobooks',
  'review': '/review',
  'getting': '/getting',
};

void main() {
  setUpAll(setUpPhoneRig);

  for (final theme in ['dark', 'light']) {
    for (final MapEntry(key: name, value: path) in _pages.entries) {
      testWidgets('$name ($theme)', (t) async {
        if (!asPhone) return;
        await pumpPhone(t, path, theme: theme);
        await shot(t, '$theme/$name');
      });
    }
  }

  // the smallest phones still sold, with the phone's text set a size up; and a phone held sideways
  // and the commonest narrow phone (360 wide) as it comes, where a row that only just fits 412 doesn't
  for (final (what, size, scale) in [
    ('small', const Size(320, 568), 1.3),
    ('narrow', const Size(360, 740), 1.0),
    ('sideways', const Size(915, 412), 1.0),
  ]) {
    for (final MapEntry(key: name, value: path) in _pages.entries) {
      testWidgets('$name ($what)', (t) async {
        if (!asPhone) return;
        await pumpPhone(t, path, size: size, textScale: scale);
        await shot(t, '$what/$name');
      });
    }
  }

  // Appearance's other looks: each changes the cards, the corners, the player and the bar above the tabs
  for (final look in [Look.compact, Look.artwork, Look.minimal]) {
    for (final name in ['home', 'library-albums', 'album', 'player', 'search-results']) {
      testWidgets('$name (${look.name})', (t) async {
        if (!asPhone) return;
        await pumpPhone(t, _pages[name]!, settings: look.changes);
        await shot(t, '${look.name}/$name');
      });
    }
  }

  testWidgets('signing in', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/login', signedIn: false, playing: false);
    await shot(t, 'dark/login');
  });

  // a new server: nothing in it, nothing playing
  for (final MapEntry(key: name, value: path) in {'home': '/home', 'library': '/library', 'search': '/search'}.entries) {
    testWidgets('$name (empty)', (t) async {
      if (!asPhone) return;
      await pumpPhone(t, path, server: 'empty', playing: false);
      await shot(t, 'empty/$name');
    });
  }
}
