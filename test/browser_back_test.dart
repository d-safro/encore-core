import 'package:encore_core/core/browser_back.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

/// The browser's Back with something open over the page (lib/core/browser_back.dart), against a pretend browser
/// that keeps its history the way Flutter's web engine does.
class _Browser {
  _Browser(this.tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.navigation, (call) async {
      if (call.method != 'routeInformationUpdated') return null;
      final m = (call.arguments as Map).cast<String, Object?>();
      if (m['replace'] == true) {
        entries[at] = m;
      } else {
        entries.removeRange(at + 1, entries.length);
        entries.add(m);
        at++;
      }
      return null;
    });
  }
  final WidgetTester tester;

  /// The first is the site that was open before Encore.
  final entries = <Map<String, Object?>?>[null, {}];
  int at = 1;

  bool get left => at == 0;

  Future<void> go(int by) async {
    if (at + by < 0 || at + by >= entries.length) return;
    at += by;
    if (left) return;
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/navigation',
      const JSONMethodCodec().encodeMethodCall(
        MethodCall('pushRouteInformation', {'location': entries[at]!['uri'], 'state': entries[at]!['state']}),
      ),
      (_) {},
    );
  }

  Future<void> press(int by) async {
    await go(by);
    await tester.pumpAndSettle();
  }
}

void main() {
  late _Browser browser;
  late GoRouter router;

  Future<void> start(WidgetTester tester) async {
    browser = _Browser(tester);
    final back = BrowserBack(goBack: () => browser.go(-1), historyPlace: () => browser.at);
    Widget page(String name) => Scaffold(
      body: Builder(
        builder: (context) => Column(
          children: [
            Text(name),
            TextButton(
              onPressed: () => showModalBottomSheet<void>(
                context: context,
                builder: (sheet) => Column(
                  children: [
                    Text('$name menu'),
                    TextButton(
                      onPressed: () {
                        Navigator.pop(sheet);
                        context.push('/album');
                      },
                      child: const Text('Go to album'),
                    ),
                    TextButton(
                      onPressed: () => showDialog<void>(context: context, builder: (_) => const Text('Sure?')),
                      child: const Text('Delete'),
                    ),
                  ],
                ),
              ),
              child: const Text('More'),
            ),
          ],
        ),
      ),
    );
    router = GoRouter(
      initialLocation: '/home',
      observers: [back],
      routes: [
        ShellRoute(
          builder: (_, _, child) => child,
          routes: [
            GoRoute(path: '/home', builder: (_, _) => page('Home')),
            GoRoute(path: '/album', builder: (_, _) => page('Album')),
          ],
        ),
        GoRoute(path: '/login', builder: (_, _) => page('Login')),
      ],
    );
    back.attach(router);
    addTearDown(back.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  testWidgets('Back closes the menu, then leaves', (tester) async {
    await start(tester);
    await tap(tester, 'More');
    await browser.press(-1);
    expect(find.text('Home menu'), findsNothing);
    expect(find.text('Home'), findsOneWidget);
    expect(browser.left, isFalse);
    await browser.press(-1);
    expect(browser.left, isTrue);
  });

  testWidgets('a dialog over a menu: Back closes one after the other, and the page stays', (tester) async {
    await start(tester);
    router.push('/album');
    await tester.pumpAndSettle();
    await tap(tester, 'More');
    await tap(tester, 'Delete');
    await browser.press(-1);
    expect(find.text('Sure?'), findsNothing);
    expect(find.text('Album menu'), findsOneWidget);
    await browser.press(-1);
    expect(find.text('Album menu'), findsNothing);
    expect(find.text('Album'), findsOneWidget);
    await browser.press(-1);
    expect(find.text('Home'), findsOneWidget);
  });

  testWidgets('a menu closed another way costs no extra Back', (tester) async {
    await start(tester);
    for (var i = 0; i < 3; i++) {
      await tap(tester, 'More');
      await tester.tapAt(const Offset(5, 5)); // beside it
      await tester.pumpAndSettle();
      expect(find.text('Home menu'), findsNothing);
    }
    expect(browser.entries, hasLength(3), reason: 'one entry more, however often a menu was open');
    await tap(tester, 'More');
    await tap(tester, 'Go to album');
    await browser.press(-1);
    expect(find.text('Home'), findsOneWidget);
    await browser.press(-1);
    expect(browser.left, isTrue);
  });

  testWidgets('Forward after a menu was closed with Back changes nothing, and Back still works', (tester) async {
    await start(tester);
    await tap(tester, 'More');
    await browser.press(-1);
    await browser.press(1);
    expect(browser.left, isFalse);
    expect(find.text('Home'), findsOneWidget);
    await browser.press(-1);
    expect(browser.left, isTrue);
  });

  testWidgets('a menu that went away with its part of the app: Back still leaves the page', (tester) async {
    await start(tester);
    router.go('/album');
    await tester.pumpAndSettle();
    await tap(tester, 'More');
    router.go('/login'); // signed out meanwhile
    await tester.pumpAndSettle();
    expect(find.text('Album menu'), findsNothing);
    router.go('/album');
    await tester.pumpAndSettle();
    await tap(tester, 'More');
    await browser.press(-1);
    expect(find.text('Album menu'), findsNothing);
    for (var i = 0; i < 3 && router.state.uri.path == '/album'; i++) {
      await browser.press(-1);
    }
    expect(router.state.uri.path, '/login');
  });
}
