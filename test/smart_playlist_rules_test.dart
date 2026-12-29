// The rules screen of a smart playlist: what it can't show (an order, a rule, a group made in another app) is kept
// as it was, and every rule's box shows its own text.
import 'dart:convert';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/ui/screens/playlist_edit.dart';
import 'package:encore_core/ui/screens/smart_playlist.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoDb implements LibraryDb {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// The rules the server was sent last.
Map<String, dynamic>? sent;

Future<void> _open(WidgetTester t, Map<String, dynamic> rules, {Widget? page}) async {
  t.view.physicalSize = const Size(1000, 2000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  sent = null;
  final client = MockClient((r) async {
    if (r.url.path == '/auth/login') return http.Response('{"token":"x"}', 200);
    if (r.method == 'PUT') sent = ((jsonDecode(r.body) as Map)['rules'] as Map).cast();
    if (r.url.path.contains('/rest/')) {
      return http.Response(jsonEncode({'subsonic-response': {'status': 'ok', 'playlist': {'id': 'sp', 'name': 'N'}}}), 200);
    }
    return http.Response('{"id":"sp"}', 200);
  });
  final subsonic = SubsonicClient(const Credentials('https://music.example.test', 'demo', 'demo'), httpClient: client);
  await t.pumpWidget(
    ProviderScope(
      overrides: [
        clientProvider.overrideWithValue(subsonic),
        repoProvider.overrideWithValue(Repo(subsonic, _NoDb(), false, const Settings())),
      ],
      child: MaterialApp(home: page ?? SmartPlaylistScreen(id: 'sp', name: 'N', rules: rules)),
    ),
  );
  await t.pump();
}

Future<Map<String, dynamic>?> _save(WidgetTester t) async {
  await t.tap(find.text('Save'));
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
  return sent;
}

List<String> _boxes(WidgetTester t) => [
  for (final e in find.descendant(of: find.byType(Card), matching: find.byType(EditableText)).evaluate())
    (e.widget as EditableText).controller.text,
];

void main() {
  const loved = {
    'is': {'loved': true},
  };
  Map<String, dynamic> rule(String op, String field, Object v) => {
    op: {field: v},
  };

  group('saved as it was:', () {
    for (final (name, r) in <(String, Map<String, dynamic>)>[
      ('one Encore could have made', {
        'all': [loved, rule('inTheRange', 'year', [1970, 1979])],
        'sort': 'playcount', 'order': 'desc', 'limit': 50,
      }),
      for (final s in ['dateloved', 'duration', 'genre', 'albumartist', '-year,title'])
        ('the order $s', {'all': [loved], 'sort': s, 'order': 'desc'}),
      ('no order', {'all': [loved]}),
      ('added between two dates', {
        'all': [rule('inTheRange', 'dateadded', ['2024-01-01', '2024-06-30'])],
        'sort': 'title', 'order': 'asc',
      }),
      ('rules with words the menus lack, and other settings', {
        'any': [loved, rule('endsWith', 'title', 'remix'), rule('isNot', 'loved', true)],
        'sort': 'title', 'order': 'asc', 'offset': 10,
      }),
    ]) {
      testWidgets(name, (t) async {
        await _open(t, r);
        expect(await _save(t), r);
      });
    }

    testWidgets('an "all" and an "any" group: neither is lost', (t) async {
      await _open(t, {'all': [loved], 'any': [rule('is', 'year', 1999), rule('is', 'year', 2001)], 'sort': 'title', 'order': 'asc'});
      expect(await _save(t), {
        'all': [
          loved,
          {'any': [rule('is', 'year', 1999), rule('is', 'year', 2001)]},
        ],
        'sort': 'title', 'order': 'asc',
      });
    });

    testWidgets('an order spelt with capitals is the one in the menu', (t) async {
      await _open(t, {'all': [loved], 'sort': 'lastPlayed', 'order': 'desc'});
      expect(find.text('Last played').hitTestable(), findsOneWidget);
      expect(await _save(t), {'all': [loved], 'sort': 'lastplayed', 'order': 'desc'});
    });
  });

  testWidgets('an order from another app can still be changed', (t) async {
    await _open(t, {'all': [loved], 'sort': '-year,title'});
    expect(find.text('As set in another app'), findsOneWidget);
    await t.tap(find.text('As set in another app'));
    await t.pumpAndSettle();
    await t.tap(find.text('Title').last);
    await t.pumpAndSettle();
    expect(await _save(t), {'all': [loved], 'sort': 'title', 'order': 'asc'});
  });

  testWidgets('a rule taken out: the ones below keep their own text', (t) async {
    await _open(t, {
      'all': [rule('contains', 'artist', 'Queen'), rule('contains', 'album', 'Jazz'), rule('is', 'year', 1978)],
      'sort': 'random',
    });
    await t.tap(find.byTooltip('Remove').first);
    await t.pump();
    expect(_boxes(t), ['Jazz', '1978']);
    expect((await _save(t))!['all'], [rule('contains', 'album', 'Jazz'), rule('is', 'year', 1978)]);
  });

  testWidgets('Edit rules twice in one visit to Edit: the second time shows what was just saved', (t) async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    final rules = {'all': [loved], 'sort': 'random', 'limit': 25};
    await _open(t, rules, page: PlaylistEditScreen(playlist: const Playlist(id: 'sp', name: 'N'), rules: rules));
    Future<void> edit() async {
      await t.tap(find.text('Edit rules'));
      await t.pumpAndSettle();
    }

    await edit();
    await t.enterText(find.widgetWithText(TextField, '25'), '50');
    await _save(t);
    await t.pumpAndSettle();
    expect(sent!['limit'], 50);
    await edit();
    expect(find.widgetWithText(TextField, '50'), findsOneWidget);
    expect((await _save(t))!['limit'], 50);
    await t.pumpAndSettle();
  });
}
