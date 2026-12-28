// What a look through every phone screen turned up: titles, tabs and buttons that were cut short on a small phone
// with large text, a heading over nothing, and the pages that said they were empty in a bare line of text.
// Run as the phone (see test/support/phone_rig.dart).
import 'dart:ui' show Size;

import 'package:encore_core/ui/widgets.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/widgets.dart' show RichText, ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Tab;

import '../support/phone_rig.dart';

/// The smallest phone still sold, with the phone's text set a size up.
const _small = Size(320, 568);
const _large = 1.3;

/// Whether the text [f] finds is all there: on one line, with no "…" and nothing clipped.
bool _whole(WidgetTester t, Finder f) {
  final p = t.renderObject<RenderParagraph>(find.descendant(of: f, matching: find.byType(RichText)).first);
  return !p.didExceedMaxLines &&
      p.size.height <= p.getMaxIntrinsicHeight(double.infinity) + 0.5 && // as tall as one line
      p.size.width + 0.5 >= p.getMaxIntrinsicWidth(double.infinity);
}

void main() {
  setUpAll(setUpPhoneRig);

  for (final (path, title) in [
    ('/podcasts/add', 'Add podcast'),
    ('/getting', 'Getting your songs'),
    ('/local', 'On this device'),
  ]) {
    testWidgets('"$title" gets smaller before it is cut short', (t) async {
      if (!asPhone) return;
      await pumpPhone(t, path, size: _small, textScale: _large);
      expect(_whole(t, find.widgetWithText(PageTitle, title)), isTrue);
    });
  }

  testWidgets('on a common phone a title is as big as every other page\'s', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/getting');
    final style = t.widget<RichText>(
      find.descendant(of: find.byType(PageTitle), matching: find.byType(RichText)),
    ).text.style!;
    expect(style.fontSize, 22);
  });

  // a title too long even when drawn smaller shows its short form; with room, the whole of it
  for (final (path, title, short) in [
    ('/queue', 'Queue · 6 songs', 'Queue'),
    ('/concerts', 'Marquee · Concerts near you', 'Concerts near you'),
  ]) {
    testWidgets('"$title" is "$short" on a small phone', (t) async {
      if (!asPhone) return;
      await pumpPhone(t, path, size: _small, textScale: _large);
      expect(_whole(t, find.widgetWithText(PageTitle, short)), isTrue);
    });
    testWidgets('"$title" in full on a common phone', (t) async {
      if (!asPhone) return;
      await pumpPhone(t, path);
      expect(_whole(t, find.widgetWithText(PageTitle, title)), isTrue);
    });
  }

  testWidgets('Add podcast: "Feed address" is an icon where its words would squeeze the title', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/podcasts/add', size: _small, textScale: _large);
    expect(find.text('Feed address'), findsNothing);
    expect(find.byTooltip('Feed address'), findsOneWidget);
  });

  testWidgets('Add podcast: "Feed address" in words on a common phone', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/podcasts/add');
    expect(find.text('Feed address'), findsOneWidget);
  });

  testWidgets('Your listening: Week, Month, Year and All time each stay on one line', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/stats', size: _small, textScale: _large);
    for (final name in ['Week', 'Month', 'Year', 'All time']) {
      expect(_whole(t, find.widgetWithText(OneLine, name)), isTrue, reason: name);
    }
  });

  testWidgets('Discover: a mood\'s name stays on one line on a narrow phone', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/discover', size: const Size(360, 740));
    expect(_whole(t, find.widgetWithText(OneLine, 'Melancholy')), isTrue);
  });

  testWidgets('Your listening writes its numbers as Curtain Call does', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/stats');
    expect(find.text('1,284'), findsOneWidget);
    expect(find.text('1284'), findsNothing);
  });

  testWidgets('Following: "New releases" is all there on a small phone', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/following', size: _small, textScale: _large);
    expect(_whole(t, find.widgetWithText(Tab, 'New releases')), isTrue);
  });

  testWidgets('the player: where the sound plays is its icon alone when there is no room for its name', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/player', size: _small, textScale: _large);
    expect(find.byKey(const ValueKey('output-icon')), findsOneWidget);
    expect(find.byTooltip('Playing on This phone'), findsOneWidget);
  });

  testWidgets('the player: where the sound plays by name on a common phone', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/player');
    expect(find.text('This phone'), findsOneWidget);
    expect(find.byKey(const ValueKey('output-icon')), findsNothing);
  });

  testWidgets('Your account: no "This account" heading with nothing under it', (t) async {
    if (!asPhone) return;
    // Navidrome keeps no library of your own and (here) nothing is downloaded
    await pumpPhone(t, '/account');
    expect(find.text('Accounts on this phone'), findsOneWidget);
    expect(find.text('This account'), findsNothing);
  });

  testWidgets('radio stations show their address without its https://', (t) async {
    if (!asPhone) return;
    await pumpPhone(t, '/radio');
    expect(find.text('example.com'), findsWidgets);
    expect(find.textContaining('https://'), findsNothing);
  });

  // empty pages say so with an icon, a title and what to do
  for (final (path, server, playing, title) in [
    ('/podcasts/add', 'normal', true, 'Find a podcast'),
    ('/radio', 'empty', true, 'No radio stations yet'),
    ('/library?tab=1', 'empty', true, 'No podcasts yet'),
    ('/player', 'normal', false, 'Nothing playing'),
  ]) {
    testWidgets('"$title" is an empty page like the others', (t) async {
      if (!asPhone) return;
      await pumpPhone(t, path, server: server, playing: playing);
      expect(find.widgetWithText(EmptyState, title), findsOneWidget);
    });
  }
}
