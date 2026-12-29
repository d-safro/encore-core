// The phone app (its tab bar, router and screens) with a pretend server and a pretend player, for widget tests of
// the phone's UI and for pictures of its screens. Nothing touches the network, real settings or a server.
//
// The tests run on a computer, where the app lays itself out as the desktop's, so they are run as the phone:
//   flutter test --dart-define=ENCORE_FORM=phone test/phone
// (without the define they skip themselves). Add ENCORE_SHOTS=<folder> to keep a picture of every screen there.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:encore_core/app.dart';
import 'package:encore_core/core/platform.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/artist_extra.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/follows.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/local_files.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/online_art.dart';
import 'package:encore_core/data/shows.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/ui/screens/player.dart';
import 'package:encore_core/ui/account_switcher.dart' show avatarCache;

import 'avatar_cache.dart';
import 'fake_server.dart';

export 'fake_server.dart';

/// Whether this run lays the app out as the phone's (see the top of this file).
bool get asPhone => !isDesktop;

/// Where pictures of the screens go (ENCORE_SHOTS), or null: no pictures.
final String? shotsFolder = Platform.environment['ENCORE_SHOTS'];

/// A common phone: 412 x 915, with a status bar above and the gesture bar below.
const phoneSize = Size(412, 915);
const _ratio = 2.0;

const _creds = Credentials('https://music.example.test', 'demo', 'demo');

class _Account extends AccountNotifier {
  @override
  Future<Credentials?> build() async => _creds;
}

class _SignedOut extends AccountNotifier {
  @override
  Future<Credentials?> build() async => null;
}

class _Downloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

class _Releases extends ReleasesNotifier {
  @override
  List<Release> build() => [
    for (var i = 0; i < 3; i++)
      Release(artistId: 'ar$i', artist: 'Artist $i', title: 'Release $i', date: '2026-11-${10 + i}'),
  ];
}

class _Local extends LocalLibraryNotifier {
  @override
  LocalLibrary build() => LocalLibrary(
    loaded: true,
    tracks: [
      for (var i = 0; i < 4; i++)
        LocalTrack(uri: '/music/t$i.flac', title: 'Local $i', artist: i.isEven ? 'Band' : '', duration: 100 + i),
    ],
  );
}

/// A player that says it's playing a queue, without any sound.
class _Handler extends EncoreAudioHandler {
  _Handler(super.container, this.fake, {this.queued = const {}});
  final List<Song> fake;
  final Set<String> queued; // the songs "you added" (Next in queue)
  @override
  bool isQueued(String id) => queued.contains(id);
  @override
  Song? get currentSong => fake.isEmpty ? null : fake.first;
  @override
  List<Song> get songs => fake;

  void announce() {
    if (fake.isEmpty) return;
    MediaItem item(Song s) => MediaItem(id: s.id, title: s.title, artist: s.artist, duration: const Duration(minutes: 3));
    queue.add([for (final s in fake) item(s)]);
    mediaItem.add(item(fake.first));
    playbackState.add(PlaybackState(
      processingState: AudioProcessingState.ready,
      queueIndex: 0,
      updatePosition: const Duration(seconds: 62),
    ));
  }
}

bool _ready = false;

/// What the phone's keystore holds (key -> value), e.g. `accounts` for more saved accounts. Emptied by [pumpPhone].
final phoneKeyring = <String, String>{};
final _boundary = GlobalKey();

/// The apps' own typeface and icons live in the apps: the phone app is expected next to this folder (../encore),
/// as the README's "Working on it" has it. Without it, text is drawn in the test font.
const _appFonts = '../encore/assets/fonts';

/// Once per test file (setUpAll): the typeface, a database and the plugins the screens ask for.
Future<void> setUpPhoneRig() async {
  if (_ready) return;
  _ready = true;
  // one variable font (Inter.ttf), or in an older copy of the app a file for each weight
  final files = [
    File('$_appFonts/Inter.ttf'),
    for (final w in [400, 500, 600, 700]) File('$_appFonts/Inter-$w.ttf'),
  ].where((f) => f.existsSync()).toList();
  if (files.isNotEmpty) {
    final inter = FontLoader('Inter');
    for (final f in files.first.path.endsWith('Inter.ttf') ? [files.first] : files) {
      inter.addFont(Future.value(ByteData.view(f.readAsBytesSync().buffer)));
    }
    await inter.load();
  }
  // the icons, for pictures (tests alone don't need them drawn)
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  final icons = File('$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
  if (flutterRoot != null && icons.existsSync()) {
    final l = FontLoader('MaterialIcons')..addFont(Future.value(ByteData.view(icons.readAsBytesSync().buffer)));
    await l.load();
  }
  final tmp = await Directory.systemTemp.createTemp('encore-phone-test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('plugins.flutter.io/path_provider'),
    (call) async => tmp.path,
  );
  // the phone's keystore: nothing in it unless a test puts it in [phoneKeyring] (the audiobooks sign-in and the
  // saved accounts look there)
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
    (call) async => call.method == 'read' ? phoneKeyring[(call.arguments as Map?)?['key']] : null,
  );
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfiNoIsolate;
  await databaseFactory.setDatabasesPath(tmp.path);
  libraryDb = await LibraryDb.open(file: 'phone-test.db');
  avatarCache = FakeAvatarCache(Directory('${tmp.path}/avatars')..createSync());
  if (shotsFolder != null) {
    coverFolder = '${tmp.path}/covers';
    _makeCovers(coverFolder);
  }
}

/// Made-up covers: two colours fading into each other with a shape on top, so pictures of the screens look
/// like a library and not a wall of placeholders.
void _makeCovers(String folder) {
  Directory(folder).createSync(recursive: true);
  const side = 240;
  for (var i = 0; i < coverCount; i++) {
    final rnd = math.Random(i * 7919 + 13);
    HSVColor c(double h, double s, double v) => HSVColor.fromAHSV(1, h % 360, s, v);
    final h = rnd.nextDouble() * 360;
    final a = c(h, 0.55 + rnd.nextDouble() * 0.3, 0.45 + rnd.nextDouble() * 0.4).toColor();
    final b = c(h + 40 + rnd.nextDouble() * 80, 0.5 + rnd.nextDouble() * 0.3, 0.25 + rnd.nextDouble() * 0.5).toColor();
    final d = c(h + 180, 0.25, 0.95).toColor();
    int ch(double v) => (v * 255).round().clamp(0, 255);
    final im = img.Image(width: side, height: side);
    final cx = side * (0.3 + rnd.nextDouble() * 0.4), cy = side * (0.3 + rnd.nextDouble() * 0.4);
    final rad = side * (0.14 + rnd.nextDouble() * 0.16);
    final kind = i % 3;
    for (var y = 0; y < side; y++) {
      for (var x = 0; x < side; x++) {
        final t = ((x + y) / (2 * side)).clamp(0.0, 1.0);
        var col = Color.lerp(a, b, t)!;
        final dist = math.sqrt((x - cx) * (x - cx) + (y - cy) * (y - cy));
        final on = switch (kind) {
          0 => dist < rad,
          1 => (dist / 14).floor().isEven && dist < rad * 2.2,
          _ => (x - cx).abs() < rad * 0.5 || (y - cy).abs() < rad * 0.18,
        };
        if (on) col = Color.lerp(col, d, kind == 1 ? 0.35 : 0.8)!;
        im.setPixelRgb(x, y, ch(col.r), ch(col.g), ch(col.b));
      }
    }
    File('$folder/$i.png').writeAsBytesSync(img.encodePng(im));
  }
}

/// Shows the phone app at [path] (signed in, a song playing) and waits for the page to load. [theme]: 'dark' or
/// 'light'. [settings]: Settings fields to change, as stored. Returns the router, to go elsewhere.
Future<GoRouter> pumpPhone(
  WidgetTester t,
  String path, {
  Size size = phoneSize,
  String theme = 'dark',
  String server = 'normal',
  String serverKind = 'navidrome',
  Map<String, Map<String, String>>? profiles,
  bool playing = true,
  bool signedIn = true,
  double textScale = 1,
  Map<String, Object?> settings = const {},
  Map<String, Object> extraPrefs = const {},
  Map<String, String> keyring = const {},
  List<Override> overrides = const [],
  Set<String> queued = const {},
  PlayContext? playContext,
  SubsonicClient? client, // a pretend server of the test's own
  DownloadsNotifier Function()? downloads,
  List<Song>? queue, // what's playing (first) and next
  ArtistExtra extra = const ArtistExtra(),
}) async {
  phoneKeyring
    ..clear()
    ..addAll(keyring);
  SharedPreferences.setMockInitialValues({
    'connectDevices': false,
    'settings': jsonEncode({...const Settings().toJson(), 'appTheme': theme, ...settings}),
    ...extraPrefs,
  });
  prefs = await SharedPreferences.getInstance();
  serverMode = server;
  serverType = serverKind;
  resetProfiles(on: profiles != null, start: profiles ?? const {});
  t.view.physicalSize = size * _ratio;
  t.view.devicePixelRatio = _ratio;
  // the status bar and the gesture bar: screens keep clear of both
  t.view.padding = const FakeViewPadding(top: 28 * _ratio, bottom: 20 * _ratio);
  t.view.viewPadding = const FakeViewPadding(top: 28 * _ratio, bottom: 20 * _ratio);
  t.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearAllTestValues);
  final oldShadows = debugDisableShadows;
  debugDisableShadows = shotsFolder == null;
  addTearDown(() => debugDisableShadows = oldShadows);
  final container = ProviderContainer(
    overrides: [
      accountProvider.overrideWith(signedIn ? _Account.new : _SignedOut.new),
      clientProvider.overrideWithValue(client ?? (signedIn ? SubsonicClient(_creds, httpClient: fakeServer()) : null)),
      offlineProvider.overrideWithValue(false),
      downloadsProvider.overrideWith(downloads ?? _Downloads.new),
      releasesProvider.overrideWith(_Releases.new),
      localLibraryProvider.overrideWith(_Local.new),
      onlineArtProvider.overrideWith((ref, k) async => null),
      artSchemeProvider.overrideWith((ref, k) async => null),
      artistExtraProvider.overrideWith((ref, k) async => extra),
      artistWikiProvider.overrideWith((ref, k) async => ('', '')),
      artistShowsProvider.overrideWith((ref, k) async => const <Show>[]),
      followedShowsProvider.overrideWith((ref) => Stream.value((const <Show>[], true))),
      ...overrides,
    ],
  );
  addTearDown(container.dispose);
  final h = _Handler(
    container,
    queue ?? (playing ? [for (var k = 0; k < 6; k++) Song.fromJson(songJson(k, k % 4))] : const []),
    queued: queued,
  )..playContext = playContext;
  audioHandler = h;
  h.announce();
  final router = container.read(routerProvider);
  final s = container.read(settingsProvider);
  ThemeData themed(Brightness b) => encoreTheme(ColorScheme.fromSeed(seedColor: Color(s.accentColor), brightness: b), s);
  await t.pumpWidget(RepaintBoundary(
    key: _boundary,
    child: UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        debugShowCheckedModeBanner: false,
        themeMode: theme == 'light' ? ThemeMode.light : ThemeMode.dark,
        theme: themed(Brightness.light),
        darkTheme: themed(Brightness.dark),
        routerConfig: router,
        builder: (ctx, child) => MediaQuery(
          data: MediaQuery.of(ctx).copyWith(disableAnimations: true),
          child: child!,
        ),
      ),
    ),
  ));
  await t.pump();
  if (!signedIn) {
    // the router sends a signed-out phone to the sign-in page itself
  } else if (path.startsWith('/library') || path.startsWith('/search') || path == '/discover') {
    router.go(path);
  } else if (path != '/home') {
    router.push(path);
  }
  await settle(t);
  // let go of the app and its timers when the test ends
  addTearDown(() async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 5));
  });
  return router;
}

/// Lets requests answer and the page build (pretend time; animations are off). With pictures on, also lets
/// the covers be read from their files, which takes real time.
Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 120));
    if (shotsFolder != null) await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
  }
  await t.pump();
}

/// Keeps a picture of what's on the screen as [name].png in ENCORE_SHOTS (nothing without it).
Future<void> shot(WidgetTester t, String name) async {
  final folder = shotsFolder;
  if (folder == null) return;
  await t.runAsync(() async {
    final b = _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final ui.Image image = await b.toImage(pixelRatio: _ratio);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    final f = File('$folder/$name.png')..createSync(recursive: true);
    f.writeAsBytesSync(data!.buffer.asUint8List());
    image.dispose();
  });
}
