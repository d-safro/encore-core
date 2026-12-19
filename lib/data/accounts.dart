import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/settings.dart';
import 'account.dart';
import 'my_library.dart';
import 'subsonic.dart';

/// The accounts saved on this device, for the account switcher and the account page (ui/account_switcher.dart,
/// ui/screens/account.dart). The logins themselves are in the keyring (account.dart); what's shown about each
/// (its name, what kind of server it's on) is kept here, so an account you aren't using still shows its name.

/// What's shown about a saved account. Not secret: kept in the settings as `accountCard:<account id>`.
class AccountCard {
  const AccountCard({this.displayName = '', this.kind = ''});

  /// The name the person chose on the server (Conductor's `encore.account`); '' when none: the username shows.
  final String displayName;

  /// What answers at the address: the ping's `type` ('conductor', 'navidrome', ...); '' when not known yet.
  final String kind;

  Map<String, String> toJson() => {'displayName': displayName, 'kind': kind};
  static AccountCard fromJson(Map j) => AccountCard(displayName: '${j['displayName'] ?? ''}', kind: '${j['kind'] ?? ''}');

  static AccountCard of(String id) {
    final raw = prefs.getString('$accountCardKey$id');
    if (raw == null) return const AccountCard();
    try {
      return AccountCard.fromJson(jsonDecode(raw) as Map);
    } catch (_) {
      return const AccountCard();
    }
  }

  static Future<void> save(String id, AccountCard c) => prefs.setString('$accountCardKey$id', jsonEncode(c.toJson()));
}

/// A saved account, as the switcher lists it.
class AccountEntry {
  const AccountEntry(this.account, this.card, {this.current = false});
  final SavedAccount account;
  final AccountCard card;

  /// The one in use.
  final bool current;

  String get id => account.id;
  String get user => account.user;

  /// The person's chosen name, else the username.
  String get name => card.displayName.trim().isNotEmpty ? card.displayName.trim() : account.user;

  /// "sam · music.example.net" ("music.example.net" when the name shown is the username already), and the kind of
  /// server when it isn't Conductor ("· Navidrome").
  String get line =>
      [if (name != account.user) account.user, serverHost(account.server), ?serverKindName(card.kind)].join(' · ');
}

/// The address without "https://" (and without a port it doesn't need): "music.example.net".
String serverHost(String server) {
  final u = Uri.tryParse(server.trim());
  if (u == null || u.host.isEmpty) return server.trim();
  final port = u.hasPort && !(u.port == 443 && u.scheme == 'https') && !(u.port == 80 && u.scheme == 'http');
  final path = u.path.replaceAll(RegExp(r'/+$'), '');
  return '${u.host}${port ? ':${u.port}' : ''}$path';
}

/// The kind of server, as a person reads it; null for Conductor (Encore's own) and for one not known.
String? serverKindName(String kind) => switch (kind.toLowerCase()) {
  '' || 'conductor' => null,
  'navidrome' => 'Navidrome',
  'gonic' => 'Gonic',
  'airsonic' || 'airsonic-advanced' => 'Airsonic',
  'subsonic' => 'Subsonic',
  'ampache' => 'Ampache',
  final k => '${k[0].toUpperCase()}${k.substring(1)}',
};

/// What answers at the address in use (the ping's `type`), noted on the account's card as it's learned.
final serverKindProvider = FutureProvider<String>((ref) async {
  final c = ref.watch(clientProvider);
  if (c == null) return '';
  final id = SavedAccount(c.creds.base, c.creds.username, '', '').id;
  final had = AccountCard.of(id);
  try {
    final kind = '${(await c.ping())['type'] ?? ''}'.toLowerCase();
    if (kind != had.kind) await AccountCard.save(id, AccountCard(displayName: had.displayName, kind: kind));
    return kind;
  } catch (_) {
    return had.kind; // offline: what it was last time
  }
});

/// Every account saved on this device: the one in use first, then the others in the order they were added.
final accountsProvider = FutureProvider<List<AccountEntry>>((ref) async {
  final cur = ref.watch(accountProvider).value;
  ref.watch(serverKindProvider); // a card that learned its server's kind
  final me = ref.watch(meProvider).value;
  final all = await savedAccounts();
  bool isCur(SavedAccount a) => cur != null && a.server == cur.base && a.user == cur.username;
  final current = all.where(isCur).firstOrNull ??
      (cur == null ? null : SavedAccount(cur.base, cur.username, cur.password, ''));
  if (current != null && me != null && me.displayName != AccountCard.of(current.id).displayName) {
    final had = AccountCard.of(current.id);
    await AccountCard.save(current.id, AccountCard(displayName: me.displayName, kind: had.kind));
  }
  return [
    if (current != null) AccountEntry(current, AccountCard.of(current.id), current: true),
    for (final a in all)
      if (!isCur(a)) AccountEntry(a, AccountCard.of(a.id)),
  ];
});

/// The account in use, as the switcher shows it (null when signed out).
final currentAccountProvider = Provider<AccountEntry?>((ref) {
  final cur = ref.watch(accountProvider).value;
  if (cur == null) return null;
  final listed = ref.watch(accountsProvider).value?.where((e) => e.current).firstOrNull;
  if (listed != null && listed.account.server == cur.base && listed.user == cur.username) return listed;
  final a = SavedAccount(cur.base, cur.username, cur.password, '');
  return AccountEntry(a, AccountCard.of(a.id), current: true);
});

/// Whether the server keeps a picture and a name for each account (Conductor's `encore.account`, from 1.15:
/// `displayName` and `avatar` on getUser, setAvatar, deleteAvatar, setProfile, the `profile` live event).
/// This Encore only shows what's there; changing them comes with the calls (account area, step 3).
final accountExtensionProvider = FutureProvider<bool>((ref) async {
  final c = ref.watch(clientProvider);
  if (c == null) return false;
  return c.offers('encore.account');
});

/// Servers known not to let an app change a password (Navidrome answers 501), and those that said so when asked
/// (noted per account, as `noPasswordChange:<account id>`).
final passwordChangeProvider = Provider<bool>((ref) {
  final c = ref.watch(clientProvider);
  if (c == null) return false;
  final kind = ref.watch(serverKindProvider).value ?? '';
  if (kind == 'navidrome') return false;
  return prefs.getBool('$noPasswordChangeKey${SavedAccount(c.creds.base, c.creds.username, '', '').id}') != true;
});

const noPasswordChangeKey = 'noPasswordChange:';

/// The server turned a password change away as something it doesn't do (HTTP 501, 404 or 410), not as a
/// wrong value.
bool refusesPasswordChange(Object e) =>
    e is SubsonicException && RegExp(r'answered (501|404|410)\b').hasMatch(e.message);

extension PasswordCalls on SubsonicClient {
  /// Your new password ([password]). Sent in a form POST, hex-encoded, so it's in no address a proxy logs.
  Future<void> changePassword(String password) => callPost('changePassword', {
    'username': creds.username,
    'password': 'enc:${utf8.encode(password).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}',
  });
}
