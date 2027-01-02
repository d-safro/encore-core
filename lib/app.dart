import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:dynamic_color/dynamic_color.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'core/appearance.dart';
import 'core/browser_back.dart';
import 'core/platform.dart';
import 'core/settings.dart';
import 'data/follows.dart';
import 'data/episode_alerts.dart';
import 'data/account.dart';
import 'data/devices.dart';
import 'data/events.dart' show liveEventsProvider;
import 'core/host.dart';
import 'data/sync.dart';
import 'data/song_details.dart';
import 'data/song_removal.dart';
import 'data/my_library.dart';
import 'data/library.dart';
import 'data/local_link.dart';
import 'data/usb_link.dart';
import 'data/wear_link.dart';
import 'playback/handler.dart';
import 'ui/screens/following.dart';
import 'ui/screens/appearance.dart';
import 'ui/screens/browse.dart';
import 'ui/screens/discover.dart';
import 'ui/screens/home.dart';
import 'ui/screens/library.dart';
import 'ui/screens/podcaster.dart';
import 'ui/screens/podcasts.dart';
import 'ui/screens/radio.dart' show SongRadioPage;
import 'ui/screens/login.dart';
import 'ui/screens/player.dart';
import 'ui/screens/search.dart';
import 'ui/screens/settings.dart';
import 'ui/screens/fix_details.dart';
import 'ui/screens/people.dart';
import 'ui/screens/account.dart';
import 'ui/anonymous.dart';
import 'ui/tab_bar.dart';
import 'data/updates.dart';
import 'ui/state.dart';
import 'ui/screens/review.dart';
import 'ui/startup_animation.dart';
import 'ui/screens/concerts.dart';
import 'ui/screens/getting.dart';
import 'ui/screens/audiobooks.dart';
import 'ui/device_playlists_ui.dart';
import 'ui/screens/local_music.dart';
import 'ui/screens/import_playlist.dart';
import 'ui/screens/stats.dart';
import 'ui/new_password.dart';
import 'ui/update.dart';
import 'ui/widgets.dart';

final _rootKey = GlobalKey<NavigatorState>();

/// Lets code outside a screen (the player) show a snackbar.
final messengerKey = GlobalKey<ScaffoldMessengerState>();

int _opened = 0;

/// The Library's Podcasts, where the new episodes are. The number tells a Library that's open already, perhaps on
/// another tab by now, that it was asked again (see [LibraryScreen.asked]).
void openNewEpisodes(GoRouter router) => router.go('/library?tab=1', extra: ++_opened);

final routerProvider = Provider<GoRouter>((ref) {
  final signedIn = ValueNotifier<bool?>(null);
  ref.listen(
    accountProvider,
    (_, next) => signedIn.value = next.isLoading ? null : next.value != null,
    fireImmediately: true,
  );
  final back = isWeb ? BrowserBack() : null;
  final router = GoRouter(
    navigatorKey: _rootKey,
    observers: [?back],
    // debug builds can start on another page (visual checks: ENCORE_START=/settings)
    initialLocation: kDebugMode && isDesktop ? (Platform.environment['ENCORE_START'] ?? '/home') : '/home',
    refreshListenable: signedIn,
    redirect: (ctx, state) {
      final s = signedIn.value;
      if (s == null) return null;
      final atLogin = state.matchedLocation == '/login';
      if (!s && !atLogin) return '/login';
      if (s && atLogin) return '/home';
      return null;
    },
    // an address that isn't a page of the app (Android can pass on a file's, opened with Encore): Home when the
    // app starts there, else it stays on the page it's on
    onException: (_, _, router) {
      if (router.routerDelegate.currentConfiguration.isEmpty) router.go('/home');
    },
    routes: [
      GoRoute(path: '/login', builder: (_, _) => const LoginScreen()),
      GoRoute(
        path: '/player',
        parentNavigatorKey: _rootKey,
        pageBuilder: (ctx, _) => CustomTransitionPage(
          child: const PlayerScreen(),
          // (this page slides by itself, not by the theme's way of opening pages, which "Reduce animations" changes)
          transitionDuration: motion(ctx, const Duration(milliseconds: 300)),
          reverseTransitionDuration: motion(ctx, const Duration(milliseconds: 300)),
          transitionsBuilder: (_, anim, _, child) => SlideTransition(
            position: Tween(
              begin: const Offset(0, 1),
              end: Offset.zero,
            ).animate(CurvedAnimation(parent: anim, curve: Curves.easeOutCubic)),
            child: child,
          ),
        ),
      ),
      GoRoute(path: '/queue', parentNavigatorKey: _rootKey, builder: (_, _) => const QueueScreen()),
      // the year (or month) in review: a full-screen story
      GoRoute(
        path: '/review',
        parentNavigatorKey: _rootKey,
        builder: (_, s) => ReviewScreen(
          period: s.uri.queryParameters['period'] == 'month' ? 'month' : 'year',
          offset: int.tryParse(s.uri.queryParameters['offset'] ?? '') ?? 0,
        ),
      ),
      ShellRoute(
        builder: (ctx, state, child) => isDesktop
            ? FileDropArea(child: DesktopShell(location: state.uri.toString(), banner: const _Strips(), child: child))
            : _Shell(location: state.uri.path, child: child),
        routes: [
          GoRoute(
            path: '/home',
            pageBuilder: (_, _) => const NoTransitionPage(child: HomeScreen()),
          ),
          GoRoute(
            path: '/discover',
            pageBuilder: (_, _) => const NoTransitionPage(child: DiscoverScreen()),
          ),
          GoRoute(
            path: '/audiobooks',
            // a page like any other, opened from Settings (not a tab)
            pageBuilder: (_, s) => _page(s, const AudiobooksScreen()),
          ),
          GoRoute(
            path: '/audiobook/:id',
            pageBuilder: (_, s) => _page(s, AudiobookScreen(id: s.pathParameters['id']!)),
          ),
          GoRoute(
            path: '/library',
            pageBuilder: (_, s) {
              final named = int.tryParse(s.uri.queryParameters['tab'] ?? '');
              final tab = named ?? 0;
              // the desktop's sidebar opens a tab directly: a new tab, a fresh screen
              return NoTransitionPage(
                key: isDesktop ? ValueKey('library-$tab') : null,
                child: LibraryScreen(
                  key: isDesktop ? ValueKey('library-$tab') : null,
                  initialTab: tab,
                  asked: named == null ? null : (named, s.extra),
                ),
              );
            },
          ),
          GoRoute(
            path: '/search',
            pageBuilder: (_, s) {
              final q = s.uri.queryParameters['q'] ?? '';
              return NoTransitionPage(key: ValueKey('search-$q'), child: SearchScreen(key: ValueKey('search-$q'), initialQuery: q));
            },
          ),
          GoRoute(
            path: '/album/:id',
            pageBuilder: (_, s) => _page(s, AlbumScreen(id: s.pathParameters['id']!)),
          ),
          GoRoute(
            path: '/artist/:id',
            pageBuilder: (_, s) => _page(s, ArtistScreen(id: s.pathParameters['id']!)),
          ),
          GoRoute(
            path: '/playlist/:id',
            pageBuilder: (_, s) => _page(s, PlaylistScreen(id: s.pathParameters['id']!)),
          ),
          GoRoute(
            path: '/genre/:name',
            pageBuilder: (_, s) => _page(s, GenreScreen(name: s.pathParameters['name']!)),
          ),
          GoRoute(
            path: '/albums/:type',
            pageBuilder: (_, s) => _page(
              s,
              AlbumListScreen(type: s.pathParameters['type']!, title: s.uri.queryParameters['title'] ?? 'Albums'),
            ),
          ),
          GoRoute(path: '/folders', pageBuilder: (_, s) => _page(s, const FoldersScreen())),
          GoRoute(path: '/radio', pageBuilder: (_, s) => _page(s, const RadioScreen())),
          // a song's radio (the desktop: on the phone it's pushed over the player, see openSongRadio)
          GoRoute(
            path: '/song-radio/:id',
            pageBuilder: (_, s) => _page(s, SongRadioPage(id: s.pathParameters['id']!)),
          ),
          GoRoute(path: '/liked', pageBuilder: (_, s) => _page(s, const LikedSongsScreen())),
          GoRoute(
            path: '/following',
            pageBuilder: (_, s) =>
                _page(s, FollowingScreen(initialTab: int.tryParse(s.uri.queryParameters['tab'] ?? '') ?? 0)),
          ),
          GoRoute(path: '/stats', pageBuilder: (_, s) => _page(s, const StatsScreen())),
          GoRoute(path: '/import', pageBuilder: (_, s) => _page(s, const ImportPlaylistScreen())),
          GoRoute(path: '/local', pageBuilder: (_, s) => _page(s, const LocalMusicScreen())),
          GoRoute(
            path: '/local/playlist/:id',
            pageBuilder: (_, s) => _page(s, DevicePlaylistScreen(id: s.pathParameters['id']!)),
          ),
          GoRoute(path: '/concerts', pageBuilder: (_, s) => _page(s, const ConcertsScreen())),
          GoRoute(path: '/getting', pageBuilder: (_, s) => _page(s, const GettingScreen())),
          GoRoute(
            path: '/podcasts/add',
            pageBuilder: (_, s) => _page(s, AddPodcastScreen(initialQuery: s.uri.queryParameters['q'] ?? '')),
          ),
          GoRoute(
            path: '/podcast/:id',
            pageBuilder: (_, s) => _page(s, PodcastScreen(id: s.pathParameters['id']!)),
          ),
          GoRoute(
            path: '/podcaster',
            pageBuilder: (_, s) => _page(
              s,
              PodcasterScreen(name: s.uri.queryParameters['name'] ?? '', showId: s.uri.queryParameters['show'] ?? ''),
            ),
          ),
          GoRoute(path: '/settings', pageBuilder: (_, s) => _page(s, const SettingsScreen())),
          GoRoute(path: '/people', pageBuilder: (_, s) => _page(s, const PeopleScreen())),
          GoRoute(path: '/account', pageBuilder: (_, s) => _page(s, const AccountScreen())),
          GoRoute(path: '/fix', pageBuilder: (_, s) => _page(s, const SongsToFixScreen())),
          GoRoute(path: '/appearance', pageBuilder: (_, s) => _page(s, const AppearanceScreen())),
          GoRoute(path: '/equalizer', pageBuilder: (_, s) => _page(s, const EqualizerScreen())),
          GoRoute(path: '/downloads', pageBuilder: (_, s) => _page(s, const DownloadsScreen())),
        ],
      ),
    ],
  );
  back?.attach(router);
  if (back != null) ref.onDispose(back.dispose);
  return router;
});

/// Pages inside the window: on the desktop, without a second back arrow (see DesktopPage).
Page<void> _page(GoRouterState s, Widget child) =>
    isDesktop ? encoreHost.desktopPage(key: s.pageKey, child: child) : MaterialPage(key: s.pageKey, child: child);

/// What's said above the player on every page: that anonymous mode is on, and what's wrong with the server.
class _Strips extends StatelessWidget {
  const _Strips();
  @override
  Widget build(BuildContext context) =>
      const Column(mainAxisSize: MainAxisSize.min, children: [AnonymousStrip(), _ServerTrouble()]);
}

/// A plain-words strip above the player when the server answers but can't play music.
class _ServerTrouble extends ConsumerWidget {
  const _ServerTrouble();
  @override
  Widget build(BuildContext context, WidgetRef ref) => ValueListenableBuilder<String?>(
    valueListenable: serverTrouble,
    builder: (ctx, msg, _) {
      if (ref.watch(loginRefusedProvider)) return const LoginRefusedBar(); // (songs that don't play are then its doing)
      if (msg == null) return const SizedBox.shrink();
      final cs = Theme.of(ctx).colorScheme;
      return Material(
        color: cs.errorContainer,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
          child: Row(
            children: [
              Icon(Icons.report_problem_rounded, size: 20, color: cs.onErrorContainer),
              const SizedBox(width: 12),
              Expanded(child: Text(msg, style: TextStyle(color: cs.onErrorContainer))),
              IconButton(
                tooltip: 'Hide',
                icon: Icon(Icons.close_rounded, color: cs.onErrorContainer),
                onPressed: () => serverTrouble.value = null,
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _Shell extends ConsumerWidget {
  const _Shell({required this.location, required this.child});
  final String location;
  final Widget child;

  static String _lastTab = 'home';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(settingsProvider);
    final tabs = [for (final k in s.navTabs) _destinations[k]!];
    final here = _destinations.keys.where((k) => location.startsWith(_destinations[k]!.path)).firstOrNull;
    if (here != null) _lastTab = here; // detail pages keep the tab they were opened from
    final selected = s.navTabs.indexOf(_lastTab).clamp(0, tabs.length - 1);
    void go(int i) {
      // the open tab, tapped again on its own page: back to the top of it (from a page opened inside the tab,
      // the tap goes back to the tab's own page, as before)
      if (i == selected && location == tabs[i].path) {
        scrollPageToTop(context);
      } else {
        context.go(tabs[i].path);
      }
    }
    // tablets and landscape: the tabs move to a rail on the side, pages get the width
    final wide = MediaQuery.sizeOf(context).width >= 700;
    final tall = MediaQuery.sizeOf(context).height >= 560;
    if (wide) {
      return Scaffold(
        body: Row(
          children: [
            NavigationRail(
              selectedIndex: selected,
              // a phone turned sideways is short: no logo, and only the open tab's name
              labelType: switch (s.navLabels) {
                NavLabels.never => NavigationRailLabelType.none,
                NavLabels.always when tall => NavigationRailLabelType.all,
                _ => NavigationRailLabelType.selected,
              },
              groupAlignment: -0.8,
              leading: tall
                  ? const Padding(padding: EdgeInsets.symmetric(vertical: 12), child: EncoreLogo(size: 36))
                  : null,
              onDestinationSelected: go,
              destinations: [
                for (final d in tabs)
                  NavigationRailDestination(icon: d.icon, selectedIcon: d.selectedIcon, label: Text(d.label)),
              ],
            ),
            Expanded(child: child),
          ],
        ),
        bottomNavigationBar: const Column(
          mainAxisSize: MainAxisSize.min,
          children: [_Strips(), MiniPlayer(), SizedBox(height: 8)],
        ),
      );
    }
    // A flat mini player and the tabs are one strip across the bottom, in one colour. A floating one rides
    // above tabs drawn on the page itself, and the page fades out under the two instead of ending at a line.
    final docked = s.miniPlayer == MiniPlayerStyle.flat;
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: docked
          ? child
          : Stack(
              fit: StackFit.expand,
              children: [
                child,
                // (in the page's layer, so a message that pops up over the page isn't dimmed by it)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: _fade,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [cs.surface.withValues(alpha: 0), cs.surface.withValues(alpha: 0.5), cs.surface],
                          stops: const [0, 0.55, 1],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const _Strips(),
          const MiniPlayer(),
          EncoreTabBar(
            tabs: tabs,
            selected: selected,
            onSelected: go,
            labels: s.navLabels,
            color: docked ? cs.surfaceContainer : null,
          ),
        ],
      ),
    );
  }

  /// How far above the bottom bar the page fades into it.
  static const _fade = 20.0;

  /// Every tab there can be, by the name stored in Settings.navTabs.
  static const _destinations = navDestinations;
}

/// Scrolls what's on the screen under [context] back to its top: every list that scrolls up and down, is on the
/// screen (not a tab's page kept beside it) and has been scrolled. Straight there with animations off.
void scrollPageToTop(BuildContext context) {
  final width = MediaQuery.sizeOf(context).width;
  final still = MediaQuery.disableAnimationsOf(context);
  final found = <ScrollPosition>[];
  void visit(Element e) {
    if (e is StatefulElement && e.state is ScrollableState) {
      final s = e.state as ScrollableState;
      final box = e.renderObject;
      if (axisDirectionToAxis(s.axisDirection) == Axis.vertical &&
          s.position.hasPixels &&
          s.position.pixels > s.position.minScrollExtent &&
          box is RenderBox &&
          box.attached &&
          box.hasSize) {
        final x = box.localToGlobal(Offset.zero).dx;
        if (x > -1 && x < width) found.add(s.position);
      }
    }
    e.visitChildren(visit);
  }

  context.visitChildElements(visit);
  for (final p in found) {
    if (still) {
      p.jumpTo(p.minScrollExtent);
    } else {
      p.animateTo(p.minScrollExtent, duration: const Duration(milliseconds: 350), curve: Curves.easeOutCubic);
    }
  }
}

/// Encore's look for [scheme] (dark or light, from its brightness) with these settings.
ThemeData encoreTheme(ColorScheme scheme, Settings s) => _EncoreAppState.theme(scheme, s);

class EncoreApp extends ConsumerStatefulWidget {
  const EncoreApp({super.key});
  @override
  ConsumerState<EncoreApp> createState() => _EncoreAppState();
}

class _EncoreAppState extends ConsumerState<EncoreApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startEpisodeAlerts();
    // your other devices (remote control, moving playback) and small things kept in step with them
    ref.listenManual(devicesProvider, (_, _) {});
    ref.listenManual(syncServiceProvider, (_, _) {});
    // a paired Wear OS watch signs in to the same server (data/wear_link.dart)
    ref.listenManual(wearLinkProvider, (_, _) {});
    // when the network comes back: send plays made offline
    ref.listenManual(offlineProvider, (prev, next) {
      if (prev == true && next == false) {
        audioHandler.flushOfflineScrobbles();
        ref.read(downloadsProvider.notifier).resume(); // downloads that stopped while the server was away carry on
      }
    });
    // plays made offline before the app was closed: the server may be there from the start (no change to see)
    Future.delayed(const Duration(seconds: 15), () {
      if (mounted && !ref.read(offlineProvider)) audioHandler.flushOfflineScrobbles();
    });
    // keep downloaded collections up to date (new songs in playlists, newly hearted songs)
    Future.delayed(const Duration(seconds: 20), () async {
      await ref.read(downloadsProvider.notifier).refreshPins();
      await ref.read(downloadsProvider.notifier).cleanPlayedEpisodes();
    });
    // keep the phone's copy of the library fresh (for offline browsing): at most every 12 hours
    Future.delayed(const Duration(seconds: 45), _syncIfStale);
    // a newer Encore on GitHub? (at most twice a day; Settings can turn this off)
    Future.delayed(const Duration(seconds: 8), _offerUpdate);
  }

  Future<void> _offerUpdate() async {
    final u = await checkForUpdateQuietly(prefs);
    final ctx = _rootKey.currentContext;
    if (u != null && ctx != null && ctx.mounted) await showUpdateDialog(ctx, u);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      ref.read(serverReachableProvider.notifier).check();
      ref.read(liveEventsProvider)?.retryNow(); // live updates: back at once, not after the pause between tries
      ref.read(syncServiceProvider.notifier).syncNow();
      _checkEpisodes();
      _syncIfStale();
      ref.read(usbLinkProvider.notifier).check(); // plugged into the server's computer meanwhile?
      ref.read(localLinkProvider.notifier).check(); // or home, on the server's network?
      ref.read(downloadsProvider.notifier).resume(); // carry on from where they stopped
    }
  }

  Future<void> _syncIfStale() async {
    if (!mounted || !ref.read(repoProvider).online || ref.read(syncProvider).running) return;
    final last = await ref.read(dbProvider).lastSync();
    if (last == null || DateTime.now().difference(last) > const Duration(hours: 12)) {
      await ref.read(syncProvider.notifier).sync();
    }
  }

  // ── New podcast episode notifications ──
  Future<void> _startEpisodeAlerts() async {
    await initNotifications(onTap: _openFromNotification);
    final launch = isDesktop || isWeb ? null : await notifications.getNotificationAppLaunchDetails(); // Android only
    final payload = launch?.notificationResponse?.payload;
    if (launch?.didNotificationLaunchApp == true && payload != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _openFromNotification(payload));
    }
    await startEpisodeChecks();
    _checkEpisodes();
  }

  Future<void> _checkEpisodes() async {
    if (!ref.read(repoProvider).online) return;
    final n = await checkNewEpisodes(p: prefs);
    // the first time there's something to tell, ask Android for permission to notify
    if (worthNotifying(prefs)) await askNotificationPermission(prefs);
    announceYearReview(p: prefs);
    ref.read(releasesProvider.notifier).refresh(); // once a day at most; it skips artists checked lately
    final c = ref.read(clientProvider);
    if (c != null) await warmPodcastCache(c); // so podcasts still show when the server is away
    if (n > 0) {
      ref.invalidate(podcastsProvider);
      ref.invalidate(newestEpisodesProvider);
    }
  }

  void _openFromNotification(String payload) {
    final router = ref.read(routerProvider);
    if (payload.startsWith('podcast:')) {
      router.push('/podcast/${payload.substring(8)}');
    } else if (payload == 'podcasts') {
      openNewEpisodes(router);
    } else if (payload == 'releases') {
      router.push('/following?tab=1');
    } else if (payload == 'concerts') {
      router.push('/concerts');
    } else if (payload == 'review') {
      router.push('/review');
    }
  }

  /// Minimal look: near-black (or, in the light theme, near-white) surfaces tinted by the accent, Inter, soft
  /// rounded shapes, no borders. Nothing is a pill: buttons, chips, tabs, search fields and the bar's highlight
  /// are rounded rectangles whose corners follow the Corners setting (only round things like play buttons are
  /// circles). Settings → Appearance changes the theme, black, contrast, typeface, roundness
  /// and density. [scheme]'s brightness picks dark or light.
  static ThemeData theme(ColorScheme scheme, Settings s) {
    final look = AppLook.from(s);
    double r(double v) => look.r(v);
    final dark = scheme.brightness == Brightness.dark;
    final base = !dark
        ? Color.alphaBlend(scheme.primary.withValues(alpha: 0.03), const Color(0xFFF7F7FA))
        : s.pureBlack
            ? Colors.black
            : Color.alphaBlend(scheme.primary.withValues(alpha: 0.03), const Color(0xFF0E0F13));
    // high contrast: surfaces step apart more clearly and secondary text is nearly white
    final step = s.highContrast ? 1.8 : 1.0;
    final cs = scheme.copyWith(
      surface: base,
      surfaceContainerLowest: base,
      surfaceContainerLow: Color.alphaBlend(scheme.onSurface.withValues(alpha: 0.03 * step), base),
      surfaceContainer: Color.alphaBlend(scheme.onSurface.withValues(alpha: 0.05 * step), base),
      surfaceContainerHigh: Color.alphaBlend(scheme.onSurface.withValues(alpha: 0.08 * step), base),
      surfaceContainerHighest: Color.alphaBlend(scheme.onSurface.withValues(alpha: 0.11 * step), base),
      onSurfaceVariant: s.highContrast
          ? Color.lerp(scheme.onSurfaceVariant, scheme.onSurface, 0.6)
          : scheme.onSurfaceVariant,
      outline: s.highContrast ? Color.lerp(scheme.outline, scheme.onSurface, 0.5) : scheme.outline,
      outlineVariant: s.highContrast ? Color.lerp(scheme.outlineVariant, scheme.onSurface, 0.35) : scheme.outlineVariant,
    );
    final font = s.fontFamily == 'system' ? null : 'Inter';
    final typography = Typography.material2021(platform: TargetPlatform.android);
    var text = (dark ? typography.white : typography.black)
        .apply(fontFamily: font, bodyColor: cs.onSurface, displayColor: cs.onSurface);
    if (font != null) {
      // Inter is drawn to sit close at reading sizes. Material's letter spacing is made for Roboto, and on Inter
      // it left every row and paragraph looking loosely typed (the system's own typeface keeps Material's).
      TextStyle? set(TextStyle? st, double spacing) => st?.copyWith(letterSpacing: spacing);
      text = text.copyWith(
        titleMedium: set(text.titleMedium, 0),
        titleSmall: set(text.titleSmall, 0),
        bodyLarge: set(text.bodyLarge, 0),
        bodyMedium: set(text.bodyMedium, 0),
        bodySmall: set(text.bodySmall, 0.1),
        labelLarge: set(text.labelLarge, 0),
        labelMedium: set(text.labelMedium, 0.1),
        labelSmall: set(text.labelSmall, 0.2),
      );
    }
    final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(r(16)));
    final control = RoundedRectangleBorder(borderRadius: BorderRadius.circular(r(10))); // buttons, segments
    final controlStyle = ButtonStyle(shape: WidgetStatePropertyAll(control));
    return ThemeData(
      useMaterial3: true,
      brightness: scheme.brightness,
      colorScheme: cs,
      fontFamily: font,
      visualDensity: s.compact ? VisualDensity.compact : VisualDensity.standard,
      extensions: [look],
      textTheme: text.copyWith(
        headlineMedium: text.headlineMedium?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.6),
        headlineSmall: text.headlineSmall?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.4),
        titleLarge: text.titleLarge?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.3),
        titleMedium: text.titleMedium?.copyWith(fontWeight: FontWeight.w600),
        titleSmall: text.titleSmall?.copyWith(fontWeight: FontWeight.w600),
      ),
      scaffoldBackgroundColor: cs.surface,
      // desktop: a clear gray under the mouse on anything clickable (rows, sidebar, buttons)
      hoverColor: isDesktop ? cs.onSurface.withValues(alpha: 0.09) : null,
      splashFactory: InkSparkle.splashFactory,
      // desktop: a thin, quiet scrollbar with no track (Flutter's own is thick and has a gray track over the page's
      // right edge); a little thicker while the mouse is on it
      scrollbarTheme: isDesktop
          ? ScrollbarThemeData(
              thickness: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.hovered) ? 8 : 5),
              radius: const Radius.circular(4),
              crossAxisMargin: 2,
              mainAxisMargin: 4,
              trackVisibility: const WidgetStatePropertyAll(false),
              thumbColor: WidgetStateProperty.resolveWith(
                (s) => cs.onSurface.withValues(alpha: s.contains(WidgetState.dragged) || s.contains(WidgetState.hovered) ? 0.4 : 0.22),
              ),
            )
          : null,
      appBarTheme: AppBarTheme(
        backgroundColor: cs.surface,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: cs.surface,
        surfaceTintColor: Colors.transparent,
        indicatorColor: cs.primary.withValues(alpha: 0.16),
        indicatorShape: control,
        elevation: 0,
        iconTheme: WidgetStateProperty.resolveWith(
          (s) => IconThemeData(color: s.contains(WidgetState.selected) ? cs.primary : cs.onSurfaceVariant),
        ),
        labelTextStyle: WidgetStatePropertyAll(text.labelSmall?.copyWith(fontWeight: FontWeight.w600)),
      ),
      navigationRailTheme: NavigationRailThemeData(
        indicatorColor: cs.primary.withValues(alpha: 0.16),
        indicatorShape: control,
      ),
      filledButtonTheme: FilledButtonThemeData(style: controlStyle),
      outlinedButtonTheme: OutlinedButtonThemeData(style: controlStyle),
      textButtonTheme: TextButtonThemeData(style: controlStyle),
      elevatedButtonTheme: ElevatedButtonThemeData(style: controlStyle),
      segmentedButtonTheme: SegmentedButtonThemeData(style: controlStyle),
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(r(16))),
      ),
      cardTheme: CardThemeData(color: cs.surfaceContainerLow, elevation: 0, shape: shape, margin: EdgeInsets.zero),
      listTileTheme: ListTileThemeData(shape: shape, iconColor: cs.onSurfaceVariant, dense: s.compact),
      chipTheme: ChipThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(r(8))),
        side: BorderSide.none,
        backgroundColor: cs.surfaceContainerHigh,
        labelStyle: text.labelLarge?.copyWith(fontWeight: FontWeight.w500),
      ),
      tabBarTheme: TabBarThemeData(
        // the open tab: accent text with a line under it, on a hairline
        dividerHeight: 1,
        dividerColor: cs.outlineVariant.withValues(alpha: 0.5),
        indicatorSize: TabBarIndicatorSize.label,
        indicator: UnderlineTabIndicator(
          borderSide: BorderSide(color: cs.primary, width: 3),
          borderRadius: const BorderRadius.vertical(top: Radius.circular(3)),
        ),
        labelColor: cs.primary,
        unselectedLabelColor: cs.onSurfaceVariant,
        labelStyle: text.labelLarge?.copyWith(fontWeight: FontWeight.w600),
        labelPadding: const EdgeInsets.symmetric(horizontal: 18),
        splashBorderRadius: BorderRadius.circular(r(8)),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: cs.surfaceContainer,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(r(28)))),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: cs.surfaceContainer,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(r(28))),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: cs.surfaceContainerHigh,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(r(12)), borderSide: BorderSide.none),
      ),
      searchBarTheme: SearchBarThemeData(
        backgroundColor: WidgetStatePropertyAll(cs.surfaceContainerHigh),
        elevation: const WidgetStatePropertyAll(0),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(r(12)))),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        // desktop: a message is a small box in the middle, not a bar as wide as the window
        width: isDesktop ? 520 : null,
        backgroundColor: cs.inverseSurface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(r(12))),
      ),
      sliderTheme: const SliderThemeData(year2023: false),
      // progress lines end plainly: the newer Material bar puts a dot at the far end, which on the thin lines
      // used here (the mini player's, an episode's, a download's) read as a speck of dirt
      progressIndicatorTheme: const ProgressIndicatorThemeData(year2023: false, stopIndicatorRadius: 0),
      dividerTheme: DividerThemeData(color: cs.onSurface.withValues(alpha: 0.06)),
      // reduce animations: pages appear without sliding
      pageTransitionsTheme: s.reduceMotion
          ? const PageTransitionsTheme(builders: {
              TargetPlatform.android: _NoTransition(),
              TargetPlatform.linux: _NoTransition(),
              TargetPlatform.windows: _NoTransition(),
              TargetPlatform.macOS: _NoTransition(),
            })
          : const PageTransitionsTheme(builders: {TargetPlatform.android: PredictiveBackPageTransitionsBuilder()}),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(settingsProvider);
    final router = ref.watch(routerProvider);
    final song = ref.watch(currentSongProvider);
    ref.watch(songsRemovedProvider); // songs removed for good (here or elsewhere): their downloads go
    ref.listen(songRemovalOfferedProvider, (_, _) {}); // known before the first song menu opens
    ref.watch(songsChangedProvider); // songs' details fixed (here or elsewhere): this device's copy follows
    ref.listen(canFixDetailsProvider, (_, _) {}); // whether "Fix details" is offered, before the first song menu
    ref.watch(libraryChangesProvider); // your library changed (here or elsewhere): this device's copy follows
    ref.watch(profileChangesProvider); // someone's picture or name changed: shown again
    ref.listen(myLibraryProvider, (_, _) {}); // whether your library is your own, before the first song menu
    final art = s.themeSource == ThemeSource.albumArt ? ref.watch(artSchemeProvider(song?.coverArt ?? '')).value : null;
    return DynamicColorBuilder(
      builder: (light, dark) {
        final seeded = ColorScheme.fromSeed(seedColor: Color(s.accentColor), brightness: Brightness.dark);
        final seededLight = ColorScheme.fromSeed(seedColor: Color(s.accentColor));
        final scheme = switch (s.themeSource) {
          ThemeSource.fixed => seeded,
          ThemeSource.albumArt => art ?? dark?.harmonized() ?? seeded,
          ThemeSource.wallpaper => dark?.harmonized() ?? seeded,
        };
        // the light theme: the same colours, made for a light background (album art gives a dark scheme, so its
        // main colour seeds a light one)
        final lightScheme = switch (s.themeSource) {
          ThemeSource.fixed => seededLight,
          ThemeSource.albumArt => art != null
              ? ColorScheme.fromSeed(seedColor: art.primary)
              : light?.harmonized() ?? seededLight,
          ThemeSource.wallpaper => light?.harmonized() ?? seededLight,
        };
        return MaterialApp.router(
          title: 'Encore',
          debugShowCheckedModeBanner: false,
          themeMode: switch (s.appTheme) {
            AppTheme.dark => ThemeMode.dark,
            AppTheme.light => ThemeMode.light,
            AppTheme.system => ThemeMode.system,
          },
          theme: theme(lightScheme, s),
          darkTheme: theme(scheme, s),
          routerConfig: router,
          scaffoldMessengerKey: messengerKey,
          // the album-art colours change at once with Reduce animations (or the phone's own switch)
          themeAnimationDuration: s.reduceMotion ||
                  WidgetsBinding.instance.platformDispatcher.accessibilityFeatures.disableAnimations
              ? Duration.zero
              : kThemeAnimationDuration,
          // Appearance's text size goes on top of the phone's own
          // and Reduce animations turns on Flutter's own "no animations" (the phone's switch sets it too), which
          // the app's fades and scrolls follow (see motion() in widgets.dart)
          builder: (ctx, child) {
            final mq = MediaQuery.of(ctx);
            // the startup animation plays over the app as it opens (inside Reduce animations: it follows it)
            final app = StartupAnimation(child: child!);
            if (s.textScale == 1.0 && !s.reduceMotion) return app;
            return MediaQuery(
              data: mq.copyWith(
                textScaler: s.textScale == 1.0 ? mq.textScaler : _TimesScaler(mq.textScaler, s.textScale),
                disableAnimations: mq.disableAnimations || s.reduceMotion,
              ),
              child: app,
            );
          },
        );
      },
    );
  }
}

/// Reduce animations: a new page just appears.
class _NoTransition extends PageTransitionsBuilder {
  const _NoTransition();
  @override
  Widget buildTransitions<T>(PageRoute<T> route, BuildContext context, Animation<double> animation,
          Animation<double> secondaryAnimation, Widget child) =>
      child;
}

/// The phone's text scaling (which Android makes gentler for big text), then Appearance's text size on top.
class _TimesScaler extends TextScaler {
  const _TimesScaler(this.base, this.factor);
  final TextScaler base;
  final double factor;

  @override
  double scale(double fontSize) => base.scale(fontSize) * factor;

  @override
  // ignore: deprecated_member_use
  double get textScaleFactor => base.textScaleFactor * factor;

  @override
  bool operator ==(Object other) => other is _TimesScaler && other.base == base && other.factor == factor;

  @override
  int get hashCode => Object.hash(base, factor);
}
