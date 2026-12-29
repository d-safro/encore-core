import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import '../core/platform.dart';
import 'concerts.dart';
import 'follows.dart';
import 'safe_store.dart';
import 'subsonic.dart';

/// "New episode" notifications for the podcasts you follow. Checked about every hour in the background
/// (Android WorkManager, only with a network; on the desktop while the app runs, usually in the tray) and
/// whenever the app comes to the front.
final notifications = FlutterLocalNotificationsPlugin();
const _channel = AndroidNotificationDetails(
  'podcast_episodes',
  'New podcast episodes',
  channelDescription: 'When a podcast you follow has a new episode',
  importance: Importance.defaultImportance,
  icon: 'drawable/ic_stat_encore',
);
const _linux = LinuxNotificationDetails();

Future<void> initNotifications({void Function(String payload)? onTap}) async {
  if (isWeb) return; // a page's notifications need a service worker of their own: not yet (see _show)
  await notifications.initialize(
    settings: InitializationSettings(
      android: const AndroidInitializationSettings('drawable/ic_stat_encore'),
      linux: LinuxInitializationSettings(defaultActionName: 'Open', defaultIcon: ThemeLinuxIcon('dev.safro.encore')),
      // Windows: the same id as the Start menu shortcut the installer makes (tools/windows/encore.iss)
      windows: const WindowsInitializationSettings(
        appName: 'Encore',
        appUserModelId: 'dev.safro.encore',
        guid: '6f1c9e0a-3b7d-4c52-9a8e-2d4f5b6c7e81',
      ),
    ),
    onDidReceiveNotificationResponse: (r) {
      if (r.payload != null) onTap?.call(r.payload!);
    },
  );
}

/// Ask Android 13+ for permission to show notifications (once).
Future<void> askNotificationPermission(SharedPreferences p) async {
  if (isDesktop || isWeb) return; // the desktop doesn't ask, and a browser shows none
  if (p.getBool('askedNotifications') == true) return;
  await p.setBool('askedNotifications', true);
  await notifications
      .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
      ?.requestNotificationsPermission();
}

/// Whether there's something to tell you about by now, so that Android may be asked: a podcast, an artist you follow, a
/// town for concerts, or the year in review in December.
bool worthNotifying(SharedPreferences p, {DateTime? now}) {
  if (p.getStringList('podcastSeen')?.isNotEmpty == true) return true;
  if (releaseAlertsOn(p) && readFollows(p).isNotEmpty) return true;
  if ((p.getBool('concertAlerts') ?? true) && _town(p).isNotEmpty) return true;
  return _reviewDue(p, now ?? DateTime.now());
}

String _town(SharedPreferences p) {
  try {
    return '${(jsonDecode(p.getString('showsPrefs') ?? '{}') as Map)['city'] ?? ''}';
  } catch (_) {
    return '';
  }
}

/// Android lets Encore notify. (True where nobody's asked: the desktop, and Android up to 12.)
Future<bool> _mayNotify() async {
  if (isDesktop || isWeb) return true;
  final android = notifications.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
  return await android?.areNotificationsEnabled() ?? true;
}

bool alertsOn(SharedPreferences p) => p.getBool('podcastAlerts') ?? true;

/// Looks for episodes published since the last check and shows a notification for each (a summary when
/// there are many). The first check only remembers what's there, so following a show doesn't flood you.
Future<int> checkNewEpisodes({SharedPreferences? p, bool notify = true}) async {
  p ??= await SharedPreferences.getInstance();
  await p.reload(); // the background check and the app keep separate copies: read what the other one saw
  const storage = SafeStore();
  final server = await storage.read(key: 'server');
  final user = await storage.read(key: 'user');
  final pass = await storage.read(key: 'pass');
  if (server == null || user == null || pass == null) return 0;
  final c = SubsonicClient(Credentials(server, user, pass));
  try {
    final eps = await c.newestEpisodes(count: 40);
    final seen = p.getStringList('podcastSeen');
    final ids = eps.map((e) => e.id).toList();
    if (seen == null) {
      await p.setStringList('podcastSeen', ids);
      return 0;
    }
    final week = DateTime.now().subtract(const Duration(days: 7));
    final fresh = eps
        .where((e) => !seen.contains(e.id) && !e.played && (e.published == null || e.published!.isAfter(week)))
        .toList();
    await p.setStringList('podcastSeen', {...ids, ...seen}.take(600).toList());
    if (fresh.isEmpty || !notify || !alertsOn(p)) return fresh.length;
    if (fresh.length <= 3) {
      for (final e in fresh) {
        await _show(e.id.hashCode & 0x7fffffff, e.show, e.title, 'podcast:${e.channelId}');
      }
    } else {
      final shows = fresh.map((e) => e.show).toSet().join(', ');
      await _show(1, '${fresh.length} new podcast episodes', shows, 'podcasts');
    }
    return fresh.length;
  } catch (_) {
    return 0; // offline / server away: try again next time
  } finally {
    c.close();
  }
}

Future<void> _show(int id, String title, String body, String payload, {AndroidNotificationDetails android = _channel}) =>
    isWeb
    ? Future<void>.value() // in a browser the bell and Home show what's new; nothing pops up
    : notifications.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: NotificationDetails(android: android, linux: _linux, windows: const WindowsNotificationDetails()),
      payload: payload,
    );

// ── New releases from artists you follow ──
const _releaseChannel = AndroidNotificationDetails(
  'new_releases',
  'New releases',
  channelDescription: 'When an artist you follow puts out an album, EP or single',
  importance: Importance.defaultImportance,
  icon: 'drawable/ic_stat_encore',
);

bool releaseAlertsOn(SharedPreferences p) => p.getBool('releaseAlerts') ?? true;

Future<void> showReleaseAlerts(SharedPreferences p, List<Release> fresh) async {
  if (fresh.isEmpty || !releaseAlertsOn(p)) return;
  try {
    if (fresh.length <= 3) {
      for (final r in fresh) {
        await _show(r.key.hashCode & 0x7fffffff, 'New from ${r.artist}', r.title, 'releases', android: _releaseChannel);
      }
    } else {
      final who = fresh.map((r) => r.artist).toSet().join(', ');
      await _show(2, '${fresh.length} new releases', who, 'releases', android: _releaseChannel);
    }
  } catch (_) {}
}

/// The background version: the daily check (it does nothing when the last one was under a day ago).
Future<void> checkNewReleases({SharedPreferences? p}) async {
  p ??= await SharedPreferences.getInstance();
  await p.reload();
  if (readFollows(p).isEmpty) return;
  const storage = SafeStore();
  final server = await storage.read(key: 'server');
  final user = await storage.read(key: 'user');
  final pass = await storage.read(key: 'pass');
  final c = server == null || user == null || pass == null ? null : SubsonicClient(Credentials(server, user, pass));
  try {
    await showReleaseAlerts(p, await refreshReleasesOnce(p, c));
  } catch (_) {
  } finally {
    c?.close();
  }
}

// ── Your year in review (1 December) ──
const _reviewChannel = AndroidNotificationDetails(
  'year_review',
  'Curtain Call · Your year in review',
  channelDescription: 'Once a year, on 1 December: your year in music is ready',
  importance: Importance.defaultImportance,
  icon: 'drawable/ic_stat_encore',
);

bool _reviewDue(SharedPreferences p, DateTime n) =>
    n.month == 12 && p.getInt('reviewAnnounced') != n.year && (p.getBool('reviewAlerts') ?? true);

/// Once a year, from 1 December: "Your 2026 in music is ready" (opens the story).
Future<void> announceYearReview({SharedPreferences? p, DateTime? now}) async {
  p ??= await SharedPreferences.getInstance();
  final n = now ?? DateTime.now();
  if (!_reviewDue(p, n) || !await _mayNotify()) return; // (not allowed yet: it isn't told, so it's still to come)
  await p.setInt('reviewAnnounced', n.year);
  await _show(3, 'Curtain Call: your ${n.year} in music is ready', 'Your top artists, songs, streaks and finds', 'review',
      android: _reviewChannel);
}

// ── Concerts near you: a new show announced ──
const _concertChannel = AndroidNotificationDetails(
  'concerts',
  'Marquee · Concerts near you',
  channelDescription: 'When an artist you play or follow announces a show near you',
  importance: Importance.defaultImportance,
  icon: 'drawable/ic_stat_encore',
);

/// Tell you about shows the server found since the last look (the first look only remembers where it is).
Future<void> checkNewConcerts({SharedPreferences? p}) async {
  p ??= await SharedPreferences.getInstance();
  if (!(p.getBool('concertAlerts') ?? true)) return;
  const storage = SafeStore();
  final server = await storage.read(key: 'server');
  final user = await storage.read(key: 'user');
  final pass = await storage.read(key: 'pass');
  if (server == null || user == null || pass == null) return;
  final c = SubsonicClient(Credentials(server, user, pass));
  try {
    final all = await c.concerts();
    final since = p.getInt('concertsNotified');
    final now = DateTime.now().millisecondsSinceEpoch;
    await p.setInt('concertsNotified', now);
    if (since == null) return;
    final fresh = newShows(all, since);
    if (fresh.length == 1) {
      final s = fresh.first;
      await _show(4, 'Marquee: ${s.artist} is playing near you', '${showDate(s.date)} · ${s.place}', 'concerts',
          android: _concertChannel);
    } else if (fresh.length > 1) {
      await _show(4, 'Marquee: ${fresh.length} new concerts near you', fresh.map((s) => s.artist).toSet().take(4).join(', '),
          'concerts', android: _concertChannel);
    }
  } catch (_) {
  } finally {
    c.close();
  }
}

// ── Background check ──
@pragma('vm:entry-point')
void episodeCheckDispatcher() {
  Workmanager().executeTask((task, input) async {
    WidgetsFlutterBinding.ensureInitialized();
    DartPluginRegistrant.ensureInitialized();
    try {
      await initNotifications();
      await checkNewEpisodes();
      await checkNewReleases();
      await announceYearReview();
      await checkNewConcerts();
    } catch (_) {}
    return true;
  });
}

Timer? _desktopChecks;

Future<void> startEpisodeChecks() async {
  if (isDesktop || isWeb) {
    // no background jobs on the desktop: check hourly while Encore runs (it stays in the tray when closed).
    // The same in a browser, for as long as the page is open.
    _desktopChecks ??= Timer.periodic(const Duration(hours: 1), (_) async {
      await checkNewEpisodes();
      await checkNewReleases();
      await announceYearReview();
      await checkNewConcerts();
    });
    return;
  }
  try {
    await Workmanager().initialize(episodeCheckDispatcher);
    await Workmanager().registerPeriodicTask(
      'encore-new-episodes',
      'new-episodes',
      frequency: const Duration(hours: 1),
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
    );
  } catch (_) {}
}
