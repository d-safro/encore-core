// The phone's lists and the menus of their songs, on a pretend server that keeps hearts and ratings. Run as the
// phone (see test/support/phone_rig.dart).
import 'dart:convert';
import 'dart:math' show max;
import 'dart:ui' show Tristate;

import 'package:encore_core/app.dart' show openNewEpisodes;
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart' show clientProvider;
import 'package:encore_core/data/library.dart' show DownloadsNotifier, DownloadsState, heartsProvider;
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/ui/screens/player.dart' show PlayerScreen;
import 'package:encore_core/ui/screens/podcasts.dart' show PodcastScreen;
import 'package:encore_core/ui/sheets.dart' show MenuTile;
import 'package:encore_core/ui/state.dart' show albumProvider;
import 'package:encore_core/ui/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../support/phone_rig.dart';

/// The pretend server with hearts and ratings that stay, and a note of what was asked.
class _Server {
  final hearts = <String>{};
  final ratings = <String, int>{};
  final asked = <String>[];
  Duration writes = Duration.zero; // how long a heart takes
  bool failing = false; // hearts aren't taken

  Object? _dressed(Object? v) => switch (v) {
    Map() when v['title'] != null && '${v['id']}'.startsWith('s') => {
      for (final e in v.entries) if (e.key != 'starred') '${e.key}': e.value,
      if (hearts.contains(v['id'])) 'starred': '2026-01-01T00:00:00Z',
      'userRating': ratings[v['id']] ?? 0,
    },
    Map() => {for (final e in v.entries) '${e.key}': _dressed(e.value)},
    List() => [for (final x in v) _dressed(x)],
    _ => v,
  };

  late final _rest = fakeServer();
  late final client = SubsonicClient(
    const Credentials('https://music.example.test', 'demo', 'demo'),
    httpClient: MockClient((req) async {
      final m = req.url.pathSegments.last.replaceAll('.view', '');
      final q = {...req.url.queryParameters, if (req.method == 'POST') ...Uri.splitQueryString(req.body)};
      asked.add('$m ${q['id'] ?? ''}'.trim());
      Object? body;
      switch (m) {
        case 'star' || 'unstar':
          await Future<void>.delayed(writes);
          if (failing) return http.Response('no', 500);
          m == 'star' ? hearts.add(q['id']!) : hearts.remove(q['id']);
          body = const {};
        case 'setRating':
          ratings[q['id']!] = int.parse(q['rating']!);
          body = const {};
        case 'getStarred2':
          await Future<void>.delayed(const Duration(milliseconds: 60));
          body = {
            'starred2': {'song': [for (final id in hearts) FakePlaylists.song(id)]},
          };
      }
      if (body == null) {
        final all = http.Request(req.method, req.url)
          ..headers.addAll(req.headers)
          ..bodyBytes = req.bodyBytes;
        final r = await http.Response.fromStream(await _rest.send(all));
        if (!(r.headers['content-type'] ?? '').contains('json')) return r;
        body = ((jsonDecode(r.body) as Map)['subsonic-response']);
      }
      return http.Response(
        jsonEncode({'subsonic-response': {'status': 'ok', 'version': '1.16.1', ..._dressed(body) as Map}}),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    }),
  );
}

class _Account extends Notifier<SubsonicClient?> {
  SubsonicClient _of(String user) =>
      SubsonicClient(Credentials('https://music.example.test', user, 'pw'), httpClient: fakeServer());
  @override
  SubsonicClient? build() => _of('ann');
  void use(String user) => state = _of(user);
}

Finder _more(String title) => find.descendant(
  of: find.ancestor(of: find.text(title), matching: find.byType(SongTile)).first,
  matching: find.byTooltip('More'),
);

Future<void> _menu(WidgetTester t, String song) async {
  await t.ensureVisible(_more(song));
  await settle(t);
  await t.tap(_more(song));
  await settle(t);
}

Future<void> _choose(WidgetTester t, String song, String item) async {
  await _menu(t, song);
  await t.ensureVisible(find.text(item));
  await settle(t);
  await t.tap(find.text(item));
}

/// Two albums and a playlist kept downloaded, with a song on its way.
class _Coming extends DownloadsNotifier {
  @override
  DownloadsState build() =>
      const DownloadsState(pins: {'album:al1', 'album:al2', 'playlist:pl1'}, progress: {'s9-9': 0});
  void step(double v) => state = state.copy(progress: {'s9-9': v});
  void arrived(String id) => state = state.copy(files: {...state.files, id: '/$id'});
}

String _title(String id) => FakePlaylists.song(id)['title'] as String;

ProviderContainer _box(WidgetTester t) => ProviderScope.containerOf(t.element(find.byType(Scaffold).first));

void main() {
  setUpAll(setUpPhoneRig);

  group('a list keeps its place', () {
    ScrollPosition at(WidgetTester t) => t
        .state<ScrollableState>(find.descendant(of: find.byType(LazyListView), matching: find.byType(Scrollable)).first)
        .position;

    testWidgets('when one of its songs is un-liked', (t) async {
      if (!asPhone) return;
      final server = _Server();
      server.hearts.addAll([for (var i = 0; i < 60; i++) 's${i % 18}-${i ~/ 18}']);
      await pumpPhone(t, '/liked', client: server.client);
      at(t).jumpTo(1500);
      await settle(t);
      await _choose(t, t.widget<SongTile>(find.byType(SongTile).at(3)).song.title, 'Unlike');
      final place = at(t).pixels;
      var gone = false;
      for (var i = 0; i < 40; i++) {
        await t.pump(const Duration(milliseconds: 20));
        gone |= find.byType(LazyListView).evaluate().isEmpty;
      }
      expect(server.hearts, hasLength(59));
      expect(server.asked.where((a) => a == 'getStarred2'), hasLength(2), reason: 'the list was asked for again');
      expect(gone, false, reason: 'a spinner in place of the list');
      expect(place, greaterThan(1000));
      expect(at(t).pixels, place);
    });

    testWidgets('but not when another account is used', (t) async {
      if (!asPhone) return;
      var shown = const AsyncData('Ann\'s music') as AsyncValue<String>;
      late StateSetter set;
      final account = NotifierProvider<_Account, SubsonicClient?>(_Account.new);
      final box = ProviderContainer(overrides: [clientProvider.overrideWith((ref) => ref.watch(account))]);
      addTearDown(box.dispose);
      await t.pumpWidget(UncontrolledProviderScope(
        container: box,
        child: MaterialApp(
          home: StatefulBuilder(
            builder: (_, s) {
              set = s;
              return AsyncView(shown, Text.new);
            },
          ),
        ),
      ));
      // ignore: invalid_use_of_internal_member
      AsyncValue<String> again() => const AsyncLoading<String>().copyWithPrevious(shown, isRefresh: false);
      set(() => shown = again());
      await t.pump();
      expect(find.text('Ann\'s music'), findsOneWidget);
      box.read(account.notifier).use('ben');
      set(() => shown = again());
      await t.pump();
      expect(find.text('Ann\'s music'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });

    testWidgets('and is not asked for again, when a setting changes that it has nothing to do with', (t) async {
      if (!asPhone) return;
      final server = _Server();
      await pumpPhone(t, '/album/al5', client: server.client);
      server.asked.clear();
      _box(t).read(settingsProvider.notifier).update({'autoplay': false, 'speed': 1.1});
      await settle(t);
      expect(server.asked, isNot(contains('getAlbum al5')));
      // one it does have to do with
      _box(t).read(settingsProvider.notifier).update({'showLookup': false});
      await settle(t);
      expect(server.asked, contains('getAlbum al5'));
    });
  });

  testWidgets('a message with Undo goes away by itself', (t) async {
    if (!asPhone) return;
    playlistStore = FakePlaylists([FakePlaylist('pl1', 'Trip', ['s0-0'])]);
    addTearDown(() => playlistStore = null);
    await pumpPhone(t, '/album/al1');
    await _choose(t, _title('s1-1'), 'Add to playlist');
    await settle(t);
    await t.tap(find.text('Trip'));
    await settle(t);
    expect(find.text('Undo'), findsOneWidget);
    await t.pump(const Duration(seconds: 6));
    await settle(t);
    expect(find.text('Undo'), findsNothing);
    expect(playlistStore!.lists['pl1']!.songs, ['s0-0', 's1-1']);
  });

  testWidgets('a heart is kept when the page is left before the server has answered', (t) async {
    if (!asPhone) return;
    final server = _Server()..hearts.add('s2-0');
    final router = await pumpPhone(t, '/liked', client: server.client);
    router.push('/album/al1');
    await settle(t);
    server.writes = const Duration(milliseconds: 1500);
    await _choose(t, _title('s1-1'), 'Like');
    await t.pump(const Duration(milliseconds: 400));
    router.pop();
    await settle(t);
    await t.pump(const Duration(seconds: 2));
    await settle(t);
    expect(server.hearts, contains('s1-1'));
    expect(_box(t).read(heartsProvider)['s1-1'], true);
    expect(find.widgetWithText(SongTile, _title('s1-1')), findsOneWidget, reason: 'it joins Liked songs');
  });

  testWidgets('a heart that could not be saved says so, on whatever page you are by then', (t) async {
    if (!asPhone) return;
    final server = _Server()..failing = true;
    final router = await pumpPhone(t, '/liked', client: server.client);
    router.push('/album/al1');
    await settle(t);
    server.writes = const Duration(milliseconds: 1500);
    await _choose(t, _title('s1-1'), 'Like');
    await t.pump(const Duration(milliseconds: 400));
    router.pop();
    await settle(t);
    await t.pump(const Duration(seconds: 1));
    expect(find.textContaining("Couldn't update"), findsOneWidget);
  });

  testWidgets('a rating given from a list is in its menu, and Save leaves it', (t) async {
    if (!asPhone) return;
    final server = _Server();
    final router = await pumpPhone(t, '/album/al1', client: server.client);
    final song = _title('s1-1');
    await _choose(t, song, 'Rate');
    await settle(t);
    await t.tap(find.byTooltip('4 stars'));
    await t.pump();
    await t.tap(find.text('Save'));
    await settle(t);
    expect(server.ratings, {'s1-1': 4});
    await _choose(t, song, 'Rating: 4/5');
    await settle(t);
    await t.tap(find.text('Save'));
    await settle(t);
    expect(server.ratings, {'s1-1': 4});
    // changed on another device since: what the server says now is what counts
    server.ratings['s1-1'] = 2;
    _box(t).invalidate(albumProvider('al1'));
    await settle(t);
    await _menu(t, song);
    expect(find.text('Rating: 2/5'), findsOneWidget);
    router.pop();
    await settle(t);
  });

  for (final admin in [false, true]) {
    testWidgets('Add to playlist offers the ones that take songs${admin ? ' (an admin)' : ''}', (t) async {
      if (!asPhone) return;
      fakeAdmin = admin;
      playlistStore = FakePlaylists([
        FakePlaylist('pl1', 'Mine', []),
        FakePlaylist('pl2', 'Ann\'s', [], owner: 'ann', public: true),
        FakePlaylist('pl3', 'Smart', [])..readonly = true,
        FakePlaylist('pl4', 'Daily Mix', []),
      ])..mixes.add('pl4');
      addTearDown(() {
        playlistStore = null;
        fakeAdmin = false;
      });
      await pumpPhone(t, '/album/al1');
      await _choose(t, _title('s1-1'), 'Add to playlist');
      await settle(t);
      final offered = [for (final x in t.widgetList<ListTile>(find.byType(ListTile))) (x.title as Text?)?.data];
      expect(offered.where({'Mine', 'Ann\'s', 'Smart', 'Daily Mix'}.contains), ['Mine', if (admin) 'Ann\'s']);
    });
  }

  testWidgets('an episode in the queue has only what an episode can do in its menu', (t) async {
    if (!asPhone) return;
    const episode = PodcastEpisode(id: 'pe-1', channelId: 'pc1', title: 'The Episode', show: 'The Show', duration: 1800);
    await pumpPhone(t, '/queue', queue: [Song.fromJson(songJson(1, 1)), episode.toSong()]);
    List<String?> items() => [
      for (final m in t.widgetList<MenuTile>(find.byType(MenuTile))) (m.title as Text).data,
    ];
    await t.longPress(find.text('The Episode'));
    await settle(t);
    expect(items(), ['Play next', 'Add to queue', 'Download for offline', 'Remove from queue', 'Go to show', 'Details']);
    await t.tap(find.text('Go to show'));
    await settle(t);
    expect(find.byType(PodcastScreen), findsOneWidget);
  });

  testWidgets('Downloads asks the server nothing while songs come in', (t) async {
    if (!asPhone) return;
    final server = _Server();
    final downloads = _Coming();
    await pumpPhone(t, '/downloads', client: server.client, downloads: () => downloads);
    expect(find.text('0 of 9 songs downloaded'), findsOneWidget);
    expect(server.asked, containsAll(['getAlbum al1', 'getAlbum al2', 'getPlaylist pl1']));
    server.asked.clear();
    for (var i = 1; i <= 5; i++) {
      downloads.step(i / 10);
      await t.pump(const Duration(milliseconds: 400));
    }
    expect(server.asked, isEmpty);
    downloads.arrived('s1-0');
    await settle(t);
    expect(find.text('1 of 9 songs downloaded'), findsOneWidget);
    expect(server.asked, isEmpty);
  });

  for (final path in ['/home', '/artist/ar1', '/stats']) {
    for (final scale in [1.0, 1.3, 1.5, 1.69, 2.0]) {
      testWidgets('text at $scale: the last line under the cards of $path is whole', (t) async {
        await pumpPhone(t, path, size: const Size(412, 8000), textScale: scale);
        var rows = 0;
        for (final s in find.byType(Shelf).evaluate()) {
          final row = find.descendant(of: find.byWidget(s.widget), matching: find.byType(ListView));
          if (row.evaluate().isEmpty) continue;
          rows++;
          final texts = find.descendant(of: row, matching: find.byType(Text)).evaluate();
          final bottom = [for (final x in texts) t.getRect(find.byWidget(x.widget).first).bottom].reduce(max);
          expect(bottom, lessThanOrEqualTo(t.getRect(row).bottom), reason: (s.widget as Shelf).title);
        }
        expect(rows, greaterThan(0));
      });
    }
  }

  testWidgets('Reduce animations: the full player is in place at once, and gone at once', (t) async {
    final router = await pumpPhone(t, '/home', settings: {'reduceMotion': true});
    router.push('/player');
    await t.pump();
    await t.pump(const Duration(milliseconds: 1));
    expect(t.getTopLeft(find.byType(PlayerScreen)).dy, 0);
    router.pop();
    await t.pump();
    await t.pump(const Duration(milliseconds: 1));
    expect(find.byType(PlayerScreen), findsNothing);
  });

  for (final from in ['/home', '/library?tab=2', '/library']) {
    testWidgets('new episodes tapped in the notifications, at $from: Podcasts, each time', (t) async {
      final router = await pumpPhone(t, from);
      TabController tabs() => DefaultTabController.of(t.element(find.byType(TabBarView)));
      openNewEpisodes(router);
      await settle(t);
      expect(tabs().index, 1);
      await t.tap(find.text('Albums'));
      await settle(t);
      expect(tabs().index, 2);
      if (asPhone) {
        router.go('/library'); // the Library of the bar at the bottom: stays where it is (a computer has none)
        await settle(t);
        expect(tabs().index, 2);
      }
      openNewEpisodes(router);
      await settle(t);
      expect(tabs().index, 1);
      await t.tap(find.text('Albums'));
      await settle(t);
      openNewEpisodes(router);
      await settle(t);
      expect(tabs().index, 1);
    });
  }

  testWidgets('the accent colours have names, a place to touch, and one is the chosen one', (t) async {
    final h = t.ensureSemantics();
    await pumpPhone(t, '/appearance', size: const Size(412, 3000), settings: {'themeSource': 'fixed'});
    final dots = find.byWidgetPredicate((w) => w is InkWell && find.descendant(of: find.byWidget(w), matching: find.byType(CircleAvatar)).evaluate().isNotEmpty);
    expect(dots, findsNWidgets(12));
    final names = <String>{};
    var chosen = 0;
    for (var i = 0; i < 12; i++) {
      final d = t.getSemantics(dots.at(i)).getSemanticsData();
      names.add(d.label);
      if (d.flagsCollection.isSelected == Tristate.isTrue) chosen++;
      expect(t.getSize(dots.at(i)).shortestSide, greaterThanOrEqualTo(46));
    }
    h.dispose();
    expect(names.where((n) => n.isNotEmpty), hasLength(12));
    expect(chosen, 1);
  });
}
