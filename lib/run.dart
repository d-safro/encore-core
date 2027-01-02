import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:audio_service/audio_service.dart';
import 'package:background_downloader/background_downloader.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app.dart';
import 'core/platform.dart';
import 'core/settings.dart';
import 'data/account.dart';
import 'data/anonymous_mode.dart';
import 'data/cover_cache.dart';
import 'data/safe_store.dart';
import 'data/saved_covers.dart';
import 'data/saved_lyrics.dart';
import 'data/db.dart';
import 'data/jam.dart';
import 'data/library.dart';
import 'data/local_android.dart';
import 'data/local_files.dart';
import 'data/subsonic.dart';
import 'core/host.dart';
import 'playback/handler.dart';
import 'playback/local_open.dart';
import 'playback/quiet_handler.dart';

/// Starts Encore: each app's main() calls this with its own [host] (see core/host.dart).
Future<void> runEncore(EncoreHost host, List<String> args) async {
  encoreHost = host;
  WidgetsFlutterBinding.ensureInitialized();
  await host.beforeStart(args); // the desktop: mpv, SQLite, MPRIS, before the first database or player
  // Errors are logged, never fatal: a failed request or a broken image must not take the app down.
  FlutterError.onError = (d) => FlutterError.presentError(d);
  PlatformDispatcher.instance.onError = (e, st) {
    // where it came from too (the first lines are enough to find it)
    debugPrint('Encore: unhandled $e\n${st.toString().split('\n').take(12).join('\n')}');
    return true;
  };
  prefs = await SharedPreferences.getInstance();
  await host.afterPrefs(); // the desktop: its window
  // Linux with no keyring service running: every read of the saved sign-in throws. Open signed out instead
  // of never showing a window.
  if (isWeb) await SafeStore.check();
  final keyring = await keyringWorks();
  libraryDb = await LibraryDb.open(file: keyring ? await _dbFile() : 'encore.db'); // each server has its own copy
  await deleteAnonymousLeftovers(); // closed in the middle of anonymous mode: before the downloads are looked at
  // the covers kept with the downloads: before the player, which shows them on the lock screen
  // (not in a browser: there are no downloads and no folder to keep them in, and both stay null, which every
  // reader of them already takes as "nothing saved")
  if (!isWeb) {
    final support = (await getApplicationSupportDirectory()).path;
    savedCovers = await SavedCovers.open(Directory(p.join(support, 'covers')));
    // and their lyrics, so they show with no server too
    savedLyrics = await SavedLyrics.open(Directory(p.join(support, 'lyrics')));
  }

  final container = ProviderContainer(
    overrides: [...host.overrides, if (!keyring) accountProvider.overrideWith(_NoKeyring.new)],
  );
  try {
    await container.read(accountProvider.future); // the player needs the server before restoring the queue
  } catch (e) {
    debugPrint('Encore: could not read the sign-in: $e'); // shown as signed out
  }
  container.read(downloadsProvider); // start listening for finished downloads
  // the player rebuilds the saved queue from these: downloaded songs must play from the phone, not the server
  await container.read(downloadsProvider.notifier).loaded.timeout(const Duration(seconds: 10), onTimeout: () {});
  if (!isWeb) {
    // songs made smaller a few at a time (unlimited, hundreds would hit the server at once)
    await FileDownloader()
        .configure(globalConfig: [(Config.holdingQueue, (3, null, null))])
        .catchError((_) => <(String, String)>[]);
    // after the listener: picks up songs made smaller while closed (song downloads are Encore's own: see
    // DownloadsNotifier; ones an older version left with Android move over)
    FileDownloader()
        .start(autoCleanDatabase: true, doRescheduleKilledTasks: false)
        .then((_) => container.read(downloadsProvider.notifier).adoptOldDownloads());
  }

  // (the system gets it through a QuietHandler, which shows it nothing in anonymous mode; Encore itself has the player)
  await AudioService.init(
    builder: () => QuietHandler(audioHandler = EncoreAudioHandler(container), hidePlaying: isDesktop),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'dev.safro.encore.playback',
      androidNotificationChannelName: 'Playback',
      androidNotificationIcon: 'drawable/ic_stat_encore',
      androidStopForegroundOnPause: false,
      androidBrowsableRootExtras: {'android.media.browse.CONTENT_STYLE_SUPPORTED': true},
      preloadArtwork: true,
    ),
  );

  await host.afterPlayer(QuietHandler(audioHandler), container); // the tray (desktop), the home-screen widget (phone)
  container.read(jamProvider); // picks up a Jam that was running when the app closed
  // music that's only on this device (local_files.dart): Android's MediaStore; the desktop set its own source
  // (a browser has no music of its own: localSource stays the one that finds nothing)
  if (!isDesktop && !isWeb) localSource = MediaStoreSource();
  container.read(localLibraryProvider);
  if (!isWeb) unawaited(listenForOpenedFiles(startedWith: isDesktop ? fileArgs(args) : const []));

  playerNotices.stream.listen((m) {
    messengerKey.currentState
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  });
  runApp(UncontrolledProviderScope(container: container, child: const EncoreApp()));
  if (!keyring) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      messengerKey.currentState?.showSnackBar(
        SnackBar(
          content: Text(noKeyringMessage),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 20),
        ),
      );
    });
  }
  // later, and only while the server answers: covers are fetched again as you browse
  Future.delayed(const Duration(seconds: 30), () {
    if (!container.read(offlineProvider)) dropOldCoverCache(prefs);
  });
}

/// Shown when the keyring can't be read.
String get noKeyringMessage => !isWeb && Platform.isLinux
    ? "Encore can't reach your system's keyring, so it can't remember your sign-in. "
          'Install or start a keyring service (like GNOME Keyring or KWallet), then open Encore again.'
    : "Encore couldn't read your saved sign-in, so you're signed out.";

/// Whether the saved sign-in can be read at all (on Linux it lives in the keyring, through libsecret).
Future<bool> keyringWorks({FlutterSecureStorage storage = const FlutterSecureStorage()}) async {
  try {
    await storage.read(key: 'server');
    return true;
  } catch (e) {
    debugPrint('Encore: the keyring could not be read: $e');
    return false;
  }
}

Future<String> _dbFile() async {
  try {
    return await currentDbFile();
  } catch (e) {
    debugPrint('Encore: could not read the saved servers: $e');
    return 'encore.db';
  }
}

/// No keyring: signed out (signing in then says why it can't be saved).
class _NoKeyring extends AccountNotifier {
  @override
  Future<Credentials?> build() async => null;
}
