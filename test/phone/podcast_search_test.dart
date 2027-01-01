// Search lists the podcasts you follow and their episodes, remembers the ones you open, and offers to look for the
// ones you don't follow. Run as the phone (see test/support/phone_rig.dart).
import 'dart:async';

import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/podcasts.dart';
import 'package:encore_core/ui/screens/search.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:material_ui/material_ui.dart';

import '../fake_audio.dart';
import '../support/phone_rig.dart';

Future<GoRouter> _search(WidgetTester t, String q) async {
  final router = await pumpPhone(t, '/search', size: const Size(412, 4000));
  await t.enterText(find.byType(EditableText).first, q);
  await settle(t);
  await settle(t);
  return router;
}

Finder _on(Finder f) => find.descendant(of: find.byType(SearchScreen), matching: f);

void main() {
  setUpAll(() async {
    JustAudioPlatform.instance = FakeAudio();
    await setUpPhoneRig();
  });

  testWidgets('a show is found by its name, opens, and is remembered', (t) async {
    final router = await _search(t, 'listening room');
    expect(_on(find.byType(PodcastCard)), findsOneWidget);
    expect(_on(find.byType(EpisodeTile)), findsNothing);
    await shot(t, 'dark/search-podcast');
    await t.tap(_on(find.byType(PodcastCard)));
    await settle(t);
    expect(router.routerDelegate.currentConfiguration.last.matchedLocation, '/podcast/pc0');
    expect([for (final r in recentSearches()) (r.kind, r.id)].first, ('podcast', 'pc0'));
  }, skip: !asPhone);

  testWidgets('episodes are found by their title: five, and the rest when asked', (t) async {
    await _search(t, 'episode');
    expect(_on(find.byType(EpisodeTile)), findsNWidgets(5));
    await t.tap(_on(find.textContaining('Show more (')));
    await settle(t);
    expect(_on(find.byType(EpisodeTile)).evaluate().length, greaterThan(5));
  }, skip: !asPhone);

  testWidgets('an episode played from search is remembered', (t) async {
    await _search(t, 'different at night');
    await t.tap(_on(find.byType(EpisodeTile)).first);
    await settle(t);
    final r = recentSearches().first;
    expect((r.kind, r.song?.id), ('episode', r.id));
    unawaited(audioHandler.stop()); // (its timers would outlive the test)
    await settle(t);
  }, skip: !asPhone);

  testWidgets("podcasts you don't follow are looked for with the same words, when asked", (t) async {
    final router = await _search(t, 'city & sea');
    await t.tap(_on(find.text('Find new podcasts')));
    await settle(t);
    final at = router.routerDelegate.currentConfiguration.last;
    expect(at.matchedLocation, '/podcasts/add');
    expect(
      find.descendant(of: find.byType(AddPodcastScreen), matching: find.text('city & sea')),
      findsOneWidget,
    );
  }, skip: !asPhone);

  testWidgets('a search for music by its filters leaves podcasts out', (t) async {
    await _search(t, 'artist:listening');
    expect(_on(find.byType(PodcastCard)), findsNothing);
    expect(_on(find.text('Find new podcasts')), findsNothing);
  }, skip: !asPhone);
}
