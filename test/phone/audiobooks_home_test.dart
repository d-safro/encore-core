// Audiobooks on Home, the way Podcasts are there (New episodes): a row only when signed in to Audiobookshelf
// and it has books, the ones you're listening to first, its title opening every book. Runs as the desktop
// (plain `flutter test`) and as the phone (`--dart-define=ENCORE_FORM=phone`).
import 'dart:convert';

import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/audiobooks.dart';
import 'package:encore_core/ui/screens/audiobooks.dart';
import 'package:encore_core/ui/widgets.dart' show Shelf;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/phone_rig.dart';

const _books = [
  Book(id: 'b1', title: 'The Salt Road', author: 'Marisol Vega', duration: 36000),
  Book(id: 'b2', title: 'Harbour Lights', author: 'Glass Harbour', duration: 20000, position: 9000, progress: 0.45),
  Book(id: 'b3', title: 'Fieldnotes', author: 'Ilse Johansson', duration: 18000, finished: true, progress: 1),
  Book(id: 'b4', title: 'Night Ferry', author: 'Yuki Tanabe', duration: 30000, position: 27000, progress: 0.9),
];

List<Book> _withCovers(List<Book> l) => [
  for (final (i, b) in l.indexed)
    Book(
      id: b.id,
      title: b.title,
      author: b.author,
      duration: b.duration,
      position: b.position,
      progress: b.progress,
      finished: b.finished,
      cover: cover(i + 7),
    ),
];

class _SignedIn extends AbsAccountNotifier {
  @override
  AbsAccount? build() => const AbsAccount('https://abs.example.test', 'tok', user: 'demo');
}

class _SignedOut extends AbsAccountNotifier {
  @override
  AbsAccount? build() => null;
}

Finder get _row => find.byType(AudiobooksShelf);

Future<void> _toRow(WidgetTester t) async {
  final title = find.descendant(of: _row, matching: find.text('Audiobooks'));
  await t.scrollUntilVisible(title, 300, scrollable: find.byType(Scrollable).first);
  await settle(t);
}

/// Just [page] at text size [scale], signed in to Audiobookshelf with [_books].
Future<void> _pumpAlone(WidgetTester t, double scale, Widget page) async {
  SharedPreferences.setMockInitialValues({});
  prefs = await SharedPreferences.getInstance();
  await t.pumpWidget(
    ProviderScope(
      overrides: [absAccountProvider.overrideWith(_SignedIn.new), booksProvider.overrideWith((ref) async => _books)],
      child: MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: phoneSize, textScaler: TextScaler.linear(scale)),
          child: page,
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
}

void main() {
  setUpAll(setUpPhoneRig);

  testWidgets('signed in with books: Home has an Audiobooks row, the ones you are listening to first', (t) async {
    final router = await pumpPhone(
      t,
      '/home',
      overrides: [
        absAccountProvider.overrideWith(_SignedIn.new),
        booksProvider.overrideWith((ref) async => _withCovers(_books)),
      ],
    );
    await _toRow(t);
    await shot(t, 'home-audiobooks');
    expect(find.descendant(of: _row, matching: find.text('Continue listening')), findsOneWidget);
    final cards = t.widget<Shelf>(find.descendant(of: _row, matching: find.byType(Shelf))).children;
    final titles = [for (final c in cards) (c as BookCard).b.title];
    // started (most of the way through first), then not started, then finished
    expect(titles, ['Night Ferry', 'Harbour Lights', 'The Salt Road', 'Fieldnotes']);
    expect(find.descendant(of: _row, matching: find.text('10 h 00 min')), findsOneWidget); // not started: its length
    await t.drag(find.descendant(of: _row, matching: find.byType(ListView)), const Offset(-800, 0));
    await settle(t);
    expect(find.descendant(of: _row, matching: find.text('Finished')), findsOneWidget); // at the end
    // "See all" by the row's title opens every book
    await t.tap(find.descendant(of: _row, matching: find.text('See all')));
    await settle(t);
    expect(router.state.uri.path, '/audiobooks');
  });

  // The cards overflowed in the test font (CI's plain `flutter test` has no ../encore typeface), and would have
  // at a larger text size: the row's height now follows the text, whatever the font and size. An overflow fails
  // the test. (Home's row alone: some other parts of Home don't fit at these sizes yet.)
  for (final scale in [1.5, 2.0]) {
    testWidgets('large text ($scale×): Home\'s Audiobooks row fits each card\'s title and time', (t) async {
      await _pumpAlone(t, scale, const Scaffold(body: SingleChildScrollView(child: AudiobooksShelf())));
      for (final title in ['Night Ferry', 'Harbour Lights']) {
        final card = find.ancestor(of: find.text(title), matching: find.byType(BookCard));
        expect(t.getRect(card).bottom, greaterThanOrEqualTo(t.getRect(find.text(title)).bottom), reason: title);
      }
      expect(find.text('50 min left'), findsOneWidget);
      expect(find.text('3 h 03 min left'), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('large text ($scale×): the Audiobooks page\'s Continue listening row fits too', (t) async {
      await _pumpAlone(t, scale, const AudiobooksScreen());
      expect(find.text('Continue listening'), findsOneWidget);
      expect(find.text('50 min left'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('a book on the row opens its page', (t) async {
    final router = await pumpPhone(
      t,
      '/home',
      overrides: [
        absAccountProvider.overrideWith(_SignedIn.new),
        booksProvider.overrideWith((ref) async => _books),
        bookProvider.overrideWith((ref, id) async => _books.firstWhere((b) => b.id == id)),
      ],
    );
    await _toRow(t);
    await t.tap(find.descendant(of: _row, matching: find.text('Night Ferry')));
    await settle(t);
    expect(router.state.uri.path, '/audiobook/b4');
  });

  testWidgets('no Audiobookshelf: no Audiobooks row on Home', (t) async {
    await pumpPhone(t, '/home', overrides: [absAccountProvider.overrideWith(_SignedOut.new)]);
    await shot(t, 'home-no-audiobookshelf');
    expect(find.text('Continue listening'), findsNothing);
    expect(find.descendant(of: _row, matching: find.byType(BookCard)), findsNothing);
    expect(find.descendant(of: _row, matching: find.text('Audiobooks')), findsNothing);
  });

  testWidgets('Audiobookshelf with no books: no row (like New episodes with nothing new)', (t) async {
    await pumpPhone(
      t,
      '/home',
      overrides: [
        absAccountProvider.overrideWith(_SignedIn.new),
        booksProvider.overrideWith((ref) async => const <Book>[]),
      ],
    );
    expect(find.descendant(of: _row, matching: find.text('Audiobooks')), findsNothing);
  });

  testWidgets('Audiobookshelf not answering: the row shows the books kept on this device', (t) async {
    final kept = {
      'id': 'k1',
      'title': 'Copper Rain',
      'author': 'Low Tide Choir',
      'duration': 7200.0,
      'tracks': <Object>[],
    };
    await pumpPhone(
      t,
      '/home',
      extraPrefs: {
        'bookDownloads': jsonEncode([kept]),
      },
      overrides: [
        absAccountProvider.overrideWith(_SignedIn.new),
        booksProvider.overrideWith((ref) async => throw 'Audiobookshelf answered 502'),
      ],
    );
    await _toRow(t);
    expect(find.descendant(of: _row, matching: find.text('Copper Rain')), findsOneWidget);
  });

  testWidgets('Audiobookshelf not answering and nothing kept: no row', (t) async {
    await pumpPhone(
      t,
      '/home',
      overrides: [
        absAccountProvider.overrideWith(_SignedIn.new),
        booksProvider.overrideWith((ref) async => throw 'no internet'),
      ],
    );
    expect(find.descendant(of: _row, matching: find.text('Audiobooks')), findsNothing);
  });

  testWidgets('Settings keeps the Audiobookshelf account, and says the books are on Home', (t) async {
    await pumpPhone(t, '/settings', overrides: [absAccountProvider.overrideWith(_SignedIn.new)]);
    final account = find.text('Audiobookshelf · demo');
    await t.scrollUntilVisible(account, 300, scrollable: find.byType(Scrollable).first);
    expect(find.text('Sign out'), findsOneWidget);
    expect(find.textContaining('Your books are on Home'), findsOneWidget);
    expect(find.text('Your audiobooks'), findsNothing); // the old way in, now Home's row
  });

  test('settings untouched: Home has no Audiobooks switch to forget', () {
    expect(const Settings().homeSections.contains('audiobooks'), isFalse);
  });

  testWidgets('Audiobookshelf ended the sign-in: Home and the Audiobooks page say so, and take the password again', (t) async {
    for (final page in [const Scaffold(body: SingleChildScrollView(child: AudiobooksShelf())), const AudiobooksScreen()]) {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      await t.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [absAccountProvider.overrideWith(_SignedIn.new), booksProvider.overrideWith((ref) async => throw const AbsSignedOut())],
          child: MaterialApp(home: page),
        ),
      );
      await t.pump(const Duration(milliseconds: 50));
      expect(find.text('Sign in to Audiobookshelf again'), findsOneWidget);
      await t.pump(const Duration(seconds: 1)); // and it stays while the list is tried again
      expect(t.takeException(), isNull);
      await t.tap(find.text('Sign in'));
      await t.pump(const Duration(milliseconds: 500));
      expect(find.widgetWithText(TextField, 'https://abs.example.test'), findsOneWidget); // only the password to type
      expect(find.widgetWithText(TextField, 'demo'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 5));
    }
  });
}
