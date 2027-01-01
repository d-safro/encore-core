import 'dart:convert';
import 'dart:io' show Platform;

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/anonymous.dart';
import '../core/settings.dart';
import 'db.dart';
import 'jam.dart';
import 'library_pins.dart';
import 'library.dart';
import 'local_files.dart' show isLocalFileId;
import 'models.dart' show isPodcastId;
import 'safe_store.dart';
import 'saved_covers.dart';
import 'saved_lyrics.dart';
import 'server_address.dart';
import 'subsonic.dart';
import 'local_link.dart';
import 'usb_link.dart';

const _storage = SafeStore();

/// The password store can't be used: on Linux, no keyring service (libsecret has nothing to talk to) or a
/// locked one. Shown as it reads.
class KeyringUnavailable implements Exception {
  const KeyringUnavailable({this.locked = false});
  final bool locked;
  @override
  String toString() => locked
      ? 'Your keyring is locked: unlock it and try again'
      : 'No keyring service: install gnome-keyring or KWallet';
}

/// [PlatformException]s from the password store that mean it can't be used at all (see [KeyringUnavailable]).
bool isKeyringError(Object e) {
  if (e is! PlatformException) return false;
  final what = '${e.code} ${e.message}'.toLowerCase();
  return what.contains('secret') || what.contains('keyring') || (Platform.isLinux && e.code == 'StorageError');
}

/// Runs a password-store call, turning "no keyring" into [KeyringUnavailable].
Future<T> _secure<T>(Future<T> Function() call) async {
  try {
    return await call();
  } on PlatformException catch (e) {
    if (!isKeyringError(e)) rethrow;
    throw KeyringUnavailable(locked: e.code == 'KeyringLocked');
  }
}

/// A password-store read where nothing can be read counts as nothing saved (e.g. no keyring service).
Future<String?> _read(String key) async {
  try {
    return await _storage.read(key: key);
  } catch (_) {
    return null;
  }
}

/// A server you've signed in to. Each has its own copy of the library (and list of downloads) on the phone.
class SavedAccount {
  const SavedAccount(this.server, this.user, this.pass, this.db);
  final String server, user, pass, db; // db: the phone's library file for this server
  String get id => md5.convert(utf8.encode('$server|$user')).toString().substring(0, 10);
  Credentials get creds => Credentials(server, user, pass);
  Map<String, String> toJson() => {'server': server, 'user': user, 'pass': pass, 'db': db};
  static SavedAccount fromJson(Map j) =>
      SavedAccount('${j['server']}', '${j['user']}', '${j['pass']}', '${j['db'] ?? 'encore.db'}');
}

/// Every saved server (the first one ever used keeps the original library file).
Future<List<SavedAccount>> savedAccounts() async {
  try {
    final raw = await _storage.read(key: 'accounts');
    if (raw != null) return [for (final j in jsonDecode(raw) as List) SavedAccount.fromJson(j as Map)];
  } catch (_) {}
  final server = await _read('server');
  final user = await _read('user');
  final pass = await _read('pass');
  if (server == null || user == null || pass == null) return [];
  return [SavedAccount(server, user, pass, 'encore.db')];
}

Future<void> _saveAccounts(List<SavedAccount> all) =>
    _secure(() => _storage.write(key: 'accounts', value: jsonEncode([for (final a in all) a.toJson()])));

/// The library file of the server in use (main() opens it before anything else).
Future<String> currentDbFile() async {
  final server = await _read('server');
  final user = await _read('user');
  for (final a in await savedAccounts()) {
    if (a.server == server && a.user == user) return a.db;
  }
  return 'encore.db';
}

/// Settings that belong to one server (its queue, pins, searches, podcasts seen…): put aside when you switch
/// to another server, and brought back when you switch back.
const _perServerKeys = {
  'queue', 'downloadPins', 'downloadQueue', 'localAddress', 'libraryPins', 'manualDownloads', 'pendingScrobbles', 'podcastSeen', 'recentSearch',
  'searchHistory', 'smartShuffle', 'smartShuffleHidden', 'lyricsPicks', 'radioArt', 'jamUrl', 'jamToken', 'jamDevice', 'podcastDone', 'episodePlaces',
  'playlistCovers', 'followedArtists', 'releaseCache', 'releaseSeen', 'showsCache', 'showsPrefs',
  'remoteDone', // the last remote command done, as that server numbers them (data/devices.dart)
  'playlistTransitions', // that server's playlists (and synced through it: see data/sync.dart)
  'notForMe', // yours, not the device's (playback/not_for_me.dart; synced too)
  _accountSettings,
};
bool _perServer(String k) =>
    !k.contains('@') &&
    (_perServerKeys.contains(k) ||
        k.startsWith('shown:') ||
        k.startsWith('podcastCache') ||
        k.startsWith('syncLast:') || // what was last agreed with that server's sync (data/sync.dart)
        k.startsWith('syncAt:') ||
        k.startsWith('syncSeen'));

/// The settings (core/settings.dart) that are synced to your account (data/sync.dart), so they're the account's and
/// not the device's: Home's sections and the skip buttons. Put aside under this key when you switch.
const _accountSettings = 'accountSettings';
const _accountSettingKeys = ['homeSections', 'skipBack', 'skipForward', 'skipButtons'];

/// "Not for me" was one list for every account on the device until this is set: see [_swapPrefs].
const _ownNotForMe = 'ownNotForMe';

/// Puts the current server's settings aside under [fromId] (null: signed out of it, so they go) and brings
/// back [toId]'s.
Future<void> _swapPrefs(String? fromId, String toId) async {
  if (prefs.getBool(_ownNotForMe) != true) {
    // the accounts used here before start with the list they shared; not those whose server keeps theirs (sync)
    final shared = prefs.getString('notForMe');
    final used = {for (final k in prefs.getKeys()) if (k.contains('@')) k.substring(k.lastIndexOf('@') + 1)};
    for (final id in used.where((id) => shared != null && !prefs.containsKey('syncLast:homeSections@$id'))) {
      await prefs.setString('notForMe@$id', shared!);
    }
    await prefs.setBool(_ownNotForMe, true);
  }
  for (final k in prefs.getKeys().where(_perServer).toList()) {
    if (fromId != null) await _put('$k@$fromId', prefs.get(k));
    await prefs.remove(k);
  }
  final suffix = '@$toId';
  for (final k in prefs.getKeys().where((k) => k.endsWith(suffix)).toList()) {
    await _put(k.substring(0, k.length - suffix.length), prefs.get(k));
    await prefs.remove(k);
  }
  // nothing of its own here for these: what was once agreed with its server isn't what this device has now, so it's
  // asked as the first time (else the other account's values would look like a change made here, and be sent)
  for (final v in [
    if (!prefs.containsKey('notForMe')) 'notForMe',
    if (!prefs.containsKey(_accountSettings)) ...['homeSections', 'playerSkip'],
  ]) {
    for (final mark in const ['syncLast', 'syncAt', 'syncSeen', 'syncSeenAt']) {
      await prefs.remove('$mark:$v');
    }
  }
}

/// Signed out of the last server: what belonged to it goes (its queue, home-network address, scrobbles
/// waiting to be sent, Jam…), so the next server you sign in to doesn't start with them.
Future<void> forgetServerPrefs() async {
  for (final k in prefs.getKeys().where(_perServer).toList()) {
    await prefs.remove(k);
  }
}

Future<void> _put(String k, Object? v) async {
  switch (v) {
    case String s:
      await prefs.setString(k, s);
    case bool b:
      await prefs.setBool(k, b);
    case int i:
      await prefs.setInt(k, i);
    case double d:
      await prefs.setDouble(k, d);
    case List l:
      await prefs.setStringList(k, l.map((e) => '$e').toList());
  }
}

/// Another account change is still under way (see [AccountNotifier._alone]). Shown as it reads.
class AccountsBusy implements Exception {
  const AccountsBusy();
  @override
  String toString() => 'Encore is still changing accounts: try again in a moment';
}

/// The signed-in server. The password stays in Android's encrypted storage; requests use salted tokens.
class AccountNotifier extends AsyncNotifier<Credentials?> {
  @override
  Future<Credentials?> build() async {
    final server = await _read('server');
    final user = await _read('user');
    final pass = await _read('pass');
    if (server == null || user == null || pass == null) return null;
    return Credentials(server, user, pass);
  }

  bool _changing = false;

  /// An account change is under way: the settings may be one account's and [state] still the other's.
  bool get changing => _changing;

  /// One account change at a time: each puts the settings, the library file and the password of the account in use
  /// aside, so two at once (a double tap in the switcher) filed one account's under the other. A second one meanwhile
  /// throws [AccountsBusy], with nothing changed.
  Future<void> _alone(Future<void> Function() change) async {
    if (_changing) throw const AccountsBusy();
    if (anonymous) throw const AnonymousRefused(); // (the settings of both accounts are moved about)
    _changing = true;
    try {
      await change();
    } finally {
      _changing = false;
    }
  }

  /// Checks the login with the server first; throws a readable error if it fails. Signing in while
  /// already signed in adds the server and switches to it (the other one stays saved).
  Future<void> signIn(String server, String user, String pass, {Future<void> Function()? beforeSwitch}) async {
    final creds = Credentials(normalizeServerAddress(server), user.trim(), pass);
    final c = SubsonicClient(creds);
    try {
      await c.ping();
    } finally {
      c.close();
    }
    await _alone(() => _signedIn(creds, beforeSwitch));
  }

  Future<void> _signedIn(Credentials creds, Future<void> Function()? beforeSwitch) async {
    final pass = creds.password;
    final all = await savedAccounts();
    final current = state.value;
    final existing = all.where((a) => a.server == creds.base && a.user == creds.username).firstOrNull;
    var acct = SavedAccount(creds.base, creds.username, pass, existing?.db ?? '');
    if (acct.db.isEmpty) acct = SavedAccount(acct.server, acct.user, pass, await _newDbFile(acct.id, all));
    await _saveAccounts([...all.where((a) => a.id != acct.id), acct]);
    if (acct.db == _mainDb) await prefs.setString(_mainDbOwner, acct.id);
    if (current != null && current.base == acct.server && current.username == acct.user) {
      // the same server again (e.g. after a password change): the client uses the new login from now on;
      // its library, queue and downloads carry on as they are
      await _remember(acct);
      state = AsyncData(acct.creds);
      return;
    }
    if (current == null) {
      await _remember(acct);
      // the page was closed on another account's sign-in, not kept (see SafeStore): what's here is still that one's
      final left = prefs.getString(_pageAccount);
      if (left != null && left != acct.id) await _swapSettings(left, acct.id);
      if (!SafeStore.keeps) await prefs.setString(_pageAccount, acct.id);
      if (libraryDb.file != acct.db) {
        final old = libraryDb;
        libraryDb = await LibraryDb.open(file: acct.db);
        await old.close();
      }
      _rebuild();
      state = AsyncData(acct.creds);
      Future.microtask(() => ref.read(syncProvider.notifier).sync()); // build the offline copy in the background
    } else {
      await _switch(acct, _idOf(current), beforeSwitch);
    }
  }

  /// The library file for a server signed in to for the first time (or again after signing out of it). The
  /// original one (encore.db) is the first server's and stays its own, downloads and all, after it signs
  /// out; every other server has one named after it. So no server ever opens another's downloads.
  static Future<String> _newDbFile(String id, List<SavedAccount> all) async {
    final owner = prefs.getString(_mainDbOwner);
    if (owner == id) return _mainDb;
    // its own from before it moved to this address (see changeAddress), named after the address it had
    final kept = prefs.getString('$_libraryFileOf$id');
    if (kept != null && !all.any((a) => a.db == kept)) return kept;
    // nobody has it yet: a new install, or (signed out before Encore noted whose it is) one that may hold
    // another server's downloads, which this server then doesn't get
    if (owner == null && !all.any((a) => a.db == _mainDb) && !await LibraryDb.hasDownloads(_mainDb)) return _mainDb;
    // the file named after this address may be one an account took along to another address
    bool taken(String name) =>
        all.any((a) => a.db == name) ||
        prefs.getKeys().any((k) => k.startsWith(_libraryFileOf) && k != '$_libraryFileOf$id' && prefs.getString(k) == name);
    var name = 'encore-$id.db';
    for (var n = 2; taken(name); n++) {
      name = 'encore-$id-$n.db';
    }
    return name;
  }

  /// Moves the signed-in account to another address of the same server, e.g. a public one besides the one
  /// only reachable on a VPN. The new address is checked first (see [checkNewAddress]: the same server, the
  /// same login); then everything this device keeps for the account carries on there as it was: its library
  /// file and downloads, queue, pins, settings, scrobbles waiting to be sent, sync state, saved covers and
  /// lyrics. The password stays where it's kept. Throws [AddressRefused] (or [KeyringUnavailable]) with
  /// nothing changed when it can't.
  /// [reachedAt]: where the address in use is reached now (the client's base: its home-network address, a USB
  /// cable...), for asking it too. [connect]: how the check reaches the server (tests).
  Future<void> changeAddress(String address, {String? reachedAt, ConnectTo? connect}) =>
      _alone(() => _changeAddress(address, reachedAt, connect));

  Future<void> _changeAddress(String address, String? reachedAt, ConnectTo? connect) async {
    final cur = state.value;
    if (cur == null) throw const AddressRefused(AddressProblem.notAnAddress, 'Not signed in');
    final to = normalizeServerAddress(address);
    final all = await savedAccounts();
    final old = all.where((a) => a.server == cur.base && a.user == cur.username).firstOrNull ??
        SavedAccount(cur.base, cur.username, cur.password, await currentDbFile());
    final moved = SavedAccount(to, old.user, old.pass, old.db);
    if (to != cur.base && all.any((a) => a != old && a.id == moved.id)) {
      throw const AddressRefused(
        AddressProblem.alreadySaved,
        'Encore has that address as another server already: switch to it and sign out of it first',
      );
    }
    final db = ref.read(dbProvider);
    final known = <String>{};
    try {
      known.addAll([for (final (s, _, _) in await db.downloads()) s.id].take(3));
      known.addAll([for (final s in await db.allSongs(limit: 3)) s.id]);
    } catch (_) {}
    await checkNewAddress(
      cur,
      to,
      reachedAt: reachedAt,
      knownSongs: known.where((id) => !isLocalFileId(id) && !isPodcastId(id)).toList(),
      connect: connect ?? (c, at) => SubsonicClient(c, via: at),
    );

    // the password store first: when it can't be used, nothing has changed
    await _remember(moved);
    try {
      await _saveAccounts([for (final a in all) a == old ? moved : a, if (!all.contains(old)) moved]);
    } catch (_) {
      await _remember(old).catchError((_) {});
      rethrow;
    }
    await _moveLocal(old, moved);
    state = AsyncData(moved.creds);
  }

  /// What this device keeps under the account's id or its address, moved to [to]'s.
  static Future<void> _moveLocal(SavedAccount from, SavedAccount to) async {
    final (a, b) = (from.id, to.id);
    if (prefs.getString(_mainDbOwner) == a) await prefs.setString(_mainDbOwner, b);
    if (prefs.getString(_pageAccount) == a) await prefs.setString(_pageAccount, b);
    // the library file keeps its name (so do its downloads' folder): noted, for signing in here again later
    await prefs.remove('$_libraryFileOf$a');
    if (to.db != _mainDb) await prefs.setString('$_libraryFileOf$b', to.db);
    // settings put aside under its id (normally none: those of the account in use have no suffix)
    for (final k in prefs.getKeys().where((k) => k.endsWith('@$a')).toList()) {
      await _put('${k.substring(0, k.length - a.length)}$b', prefs.get(k));
      await prefs.remove(k);
    }
    await savedCovers?.moveServer(from.server, to.server);
    await savedLyrics?.moveServer(from.server, to.server);
  }

  /// The account in use has a new password (the server took it: see ui/screens/account.dart): saved here too, so
  /// this device signs in with it from now on. Its library, queue and downloads carry on as they are. Throws
  /// [KeyringUnavailable] with nothing changed when the password store can't be used.
  Future<void> passwordChanged(String pass) async {
    final cur = state.value;
    if (cur == null) return;
    final all = await savedAccounts();
    final old = all.where((a) => a.server == cur.base && a.user == cur.username).firstOrNull;
    final acct = SavedAccount(cur.base, cur.username, pass, old?.db ?? await currentDbFile());
    await _remember(acct);
    await _saveAccounts([for (final a in all) a.id == acct.id ? acct : a, if (old == null) acct]);
    state = AsyncData(acct.creds);
  }

  /// The password was changed on another device: checks the new one with the server (the way it's reached now) and
  /// keeps it. Throws a readable error when the server doesn't take it.
  Future<void> newPassword(String pass) async {
    final cur = state.value;
    if (cur == null) return;
    final c = SubsonicClient(Credentials(cur.server, cur.username, pass), via: ref.container.read(clientProvider)?.base);
    try {
      await c.ping();
    } finally {
      c.close();
    }
    if (identical(state.value, cur)) await passwordChanged(pass);
  }

  /// Saves [a] as the server in use (throws [KeyringUnavailable] when the password store can't be used).
  Future<void> _remember(SavedAccount a) => _secure(() async {
    await _storage.write(key: 'server', value: a.server);
    await _storage.write(key: 'user', value: a.user);
    await _storage.write(key: 'pass', value: a.pass);
  });

  /// Use another saved server: its own library copy, downloads, queue and pins come back.
  /// [beforeSwitch] stops playback first (the player lives in the UI layer).
  Future<void> switchTo(SavedAccount a, {Future<void> Function()? beforeSwitch}) => _alone(() async {
    final cur = state.value;
    if (cur != null && cur.base == a.server && cur.username == a.user) return;
    await _switch(a, cur == null ? null : _idOf(cur), beforeSwitch);
  });

  static String _idOf(Credentials c) => SavedAccount(c.base, c.username, '', '').id;

  /// [fromId]: the server being left, whose settings are put aside for when you come back; null when signing
  /// out of it (they go, so the next server doesn't start with its queue, Jam, pins...).
  Future<void> _switch(SavedAccount a, String? fromId, Future<void> Function()? beforeSwitch) async {
    await _remember(a); // first: a password store that can't be used stops it before anything changed
    await beforeSwitch?.call();
    await _swapSettings(fromId, a.id);
    if (!SafeStore.keeps) await prefs.setString(_pageAccount, a.id);
    final old = libraryDb;
    libraryDb = await LibraryDb.open(file: a.db);
    await old.close();
    _rebuild();
    state = AsyncData(a.creds);
    if (await libraryDb.lastSync() == null) {
      Future.microtask(() => ref.read(syncProvider.notifier).sync());
    }
  }

  Future<void> _swapSettings(String? fromId, String toId) async {
    final settings = ref.read(settingsProvider.notifier);
    final mine = ref.read(settingsProvider).toJson();
    await prefs.setString(_accountSettings, jsonEncode({for (final k in _accountSettingKeys) k: mine[k]}));
    await _swapPrefs(fromId, toId);
    final its = prefs.getString(_accountSettings);
    if (its != null) settings.update((jsonDecode(its) as Map).cast<String, dynamic>());
  }

  /// Signs out of this server. Another saved one, if any, takes its place. Its downloads stay on the device,
  /// in its own library file, for when you sign in to it again.
  Future<void> signOut({Future<void> Function()? beforeSwitch}) => _alone(() => _signOut(beforeSwitch));

  Future<void> _signOut(Future<void> Function()? beforeSwitch) async {
    final cur = state.value;
    final all = await savedAccounts();
    final rest = all.where((a) => cur == null || !(a.server == cur.base && a.user == cur.username)).toList();
    final leaving = all.where((a) => !rest.contains(a)).firstOrNull;
    if (leaving?.db == _mainDb) await prefs.setString(_mainDbOwner, leaving!.id);
    if (leaving != null) await prefs.remove('$accountCardKey${leaving.id}'); // what was shown about it (accounts.dart)
    await _saveAccounts(rest);
    if (rest.isNotEmpty) {
      await _switch(rest.first, null, beforeSwitch);
      return;
    }
    await beforeSwitch?.call();
    await _secure(_storage.deleteAll);
    await ref.read(dbProvider).clearLibrary();
    await forgetServerPrefs();
    await prefs.remove(_pageAccount);
    // nothing of that server's (its downloads list and queue, pins, Jam...) carries on in memory: the next
    // server signed in to starts clean
    _rebuild();
    state = const AsyncData(null);
  }

  /// After the server in use changed: what was built from its library file or settings starts again.
  void _rebuild() {
    // through the container, not ref.invalidate: several of these are built from the account (the downloads
    // list listens for its client...), and for those ref.invalidate throws CircularDependencyError in a debug
    // build, where signing in then failed. Nothing here is read by the account, so there's no real loop.
    final c = ref.container;
    c.invalidate(dbProvider);
    c.invalidate(downloadsProvider);
    c.invalidate(libraryPinsProvider);
    c.invalidate(heartsProvider);
    c.invalidate(ratingsProvider);
    c.invalidate(syncProvider);
    c.invalidate(serverReachableProvider);
    c.invalidate(jamProvider);
  }
}

const _mainDb = 'encore.db';

/// The id of the account signed in to on a page that can't keep sign-ins (see [SafeStore]).
const _pageAccount = 'pageAccount';

/// `accountCard:<account id>`: what the account switcher shows about a saved account (data/accounts.dart).
const accountCardKey = 'accountCard:';

/// Which server the original library file (encore.db) belongs to: the file and its downloads stay its own,
/// also after it signs out, and another server gets a library file of its own (see _newDbFile).
const _mainDbOwner = 'mainLibraryOwner';

/// `libraryFile:<account id>`: the library file of an account that moved to another address (its file is
/// named after the first one): for signing in there again after signing out (see _newDbFile).
const _libraryFileOf = 'libraryFile:';

final accountProvider = AsyncNotifierProvider<AccountNotifier, Credentials?>(AccountNotifier.new);

final clientProvider = Provider<SubsonicClient?>((ref) {
  final creds = ref.watch(accountProvider).value;
  if (creds == null) return null;
  // the quickest way there: a USB cable to the server's computer, else its address on the home network,
  // else the main address (neither of the first two needs Wi-Fi internet or a VPN)
  final wired = ref.watch(usbLinkProvider);
  final home = !wired && ref.watch(localLinkProvider);
  final c = SubsonicClient(
    creds,
    via: wired ? UsbLinkNotifier.cableBase(creds) : (home ? ref.watch(localAddressProvider) : null),
  );
  // (through the container: a request can end after this was built again)
  final container = ref.container;
  c.refused = () => container.read(loginRefusedProvider);
  c.onRefused = () {
    if (!container.read(loginRefusedProvider)) container.read(serverReachableProvider.notifier).check();
  };
  ref.onDispose(c.close);
  return c;
});
