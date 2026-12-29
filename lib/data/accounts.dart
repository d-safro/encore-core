import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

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
  const AccountCard({this.displayName = '', this.kind = '', this.avatar = ''});

  /// The name the person chose on the server (Conductor's `encore.account`); '' when none: the username shows.
  final String displayName;

  /// What answers at the address: the ping's `type` ('conductor', 'navidrome', ...); '' when not known yet.
  final String kind;

  /// The token of their chosen picture (`encore.account`), '' for none: their letter shows.
  final String avatar;

  AccountCard copyWith({String? displayName, String? kind, String? avatar}) =>
      AccountCard(displayName: displayName ?? this.displayName, kind: kind ?? this.kind, avatar: avatar ?? this.avatar);

  Map<String, String> toJson() => {'displayName': displayName, 'kind': kind, 'avatar': avatar};
  static AccountCard fromJson(Map j) => AccountCard(
    displayName: '${j['displayName'] ?? ''}',
    kind: '${j['kind'] ?? ''}',
    avatar: '${j['avatar'] ?? ''}',
  );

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

  /// Their chosen picture's token, '' for none.
  String get avatar => card.avatar;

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
    if (kind != had.kind) await AccountCard.save(id, had.copyWith(kind: kind));
    return kind;
  } catch (_) {
    return had.kind; // offline: what it was last time
  }
});

/// Every account saved on this device: the one in use first, then the others in the order they were added.
final accountsProvider = FutureProvider<List<AccountEntry>>((ref) async {
  final cur = ref.watch(accountProvider).value;
  ref.watch(serverKindProvider); // a card that learned its server's kind
  final asked = ref.watch(meProvider);
  final me = asked.isLoading ? null : asked.value; // (while it's asked for another account, it's still the last one's)
  final all = await savedAccounts();
  bool isCur(SavedAccount a) => cur != null && a.server == cur.base && a.user == cur.username;
  final current = all.where(isCur).firstOrNull ??
      (cur == null ? null : SavedAccount(cur.base, cur.username, cur.password, ''));
  if (current != null && me != null) {
    final had = AccountCard.of(current.id);
    if (me.displayName != had.displayName || me.avatar != had.avatar) {
      await AccountCard.save(current.id, had.copyWith(displayName: me.displayName, avatar: me.avatar));
    }
  }
  return [
    if (current != null) AccountEntry(current, AccountCard.of(current.id), current: true),
    for (final a in all)
      if (!isCur(a)) AccountEntry(a, AccountCard.of(a.id)),
  ];
});

/// The account in use, as the switcher shows it (null when signed out).
/// Builds picture addresses for an account that isn't the one in use (no request goes through it).
final http.Client _noRequests = http.Client();
SubsonicClient addressesFor(Credentials c) => SubsonicClient(c, httpClient: _noRequests);

final currentAccountProvider = Provider<AccountEntry?>((ref) {
  final cur = ref.watch(accountProvider).value;
  if (cur == null) return null;
  final listed = ref.watch(accountsProvider).value?.where((e) => e.current).firstOrNull;
  if (listed != null && listed.account.server == cur.base && listed.user == cur.username) return listed;
  final a = SavedAccount(cur.base, cur.username, cur.password, '');
  return AccountEntry(a, AccountCard.of(a.id), current: true);
});

/// Whether the server keeps a picture and a name for each account (Conductor's `encore.account`, from 1.14:
/// `displayName` and `avatar` on getUser, setAvatar, deleteAvatar, setProfile, the `profile` live event).
/// This Encore only shows what's there; changing them comes with the calls (account area, step 3).
final accountExtensionProvider = FutureProvider<bool>((ref) async {
  final c = ref.watch(clientProvider);
  if (c == null) return false;
  final names = await c.askExtensions();
  if (names == null) {
    final again = Timer(const Duration(seconds: 30), ref.invalidateSelf); // no answer: ask again soon
    ref.onDispose(again.cancel);
  }
  return names?.contains('encore.account') ?? false;
});

/// What a server said when a picture or a name wasn't taken, as a person reads it.
String profileError(Object e) {
  if (e is SubsonicException) {
    if (e.message.contains('answered 413')) return 'The picture is too large (8 MB at most)';
    return switch (e.code) {
      10 => e.message, // why: not JPEG, PNG or WebP, too small, too many pixels, a name too long
      50 => "You can't change that: an admin can take away someone's picture or change their name, and only "
          'they can choose their own picture',
      70 => "There's no such account on the server",
      _ => friendlyError(e),
    };
  }
  return friendlyError(e);
}

/// Conductor's `encore.account` calls: your picture and the name you show, and an admin's for someone else.
extension ProfileCalls on SubsonicClient {
  Person _user(Map<String, dynamic> r) => Person.fromJson(((r['user'] as Map?) ?? const {}).cast<String, dynamic>());

  /// Your picture: a JPEG, PNG or WebP of at most 8 MB (Encore sends a JPEG square: see ui/screens/account.dart).
  /// Only for yourself. Answers you, with the new `avatar` token.
  Future<Person> setAvatar(List<int> picture) async => _user(await callUpload('setAvatar', const {}, picture));

  /// Back to the drawn picture: yours, or [username]'s (admins).
  Future<Person> deleteAvatar({String? username}) async =>
      _user(await call('deleteAvatar', {'username': ?username}));

  /// The name shown ('' takes it away: the username shows): yours, or [username]'s (admins).
  Future<Person> setProfile(String displayName, {String? username}) async =>
      _user(await callPost('setProfile', {'displayName': displayName.trim(), 'username': ?username}));

  /// The address of [username]'s picture at [size] pixels (32 to 512), with its [token] so a new picture isn't
  /// hidden by a cache.
  Uri avatarUri(String username, String token, int size) =>
      url('getAvatar', {'username': username, 'size': size.clamp(32, 512), 'v': token});
}

/// The longest name a server keeps (Conductor's setProfile).
const maxDisplayName = 64;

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
  /// Your new password ([password]), with the one you have now ([current]): being signed in isn't enough for Conductor
  /// (servers that don't ask for it leave it alone). Sent in a form POST, hex-encoded, so it's in no address a proxy logs.
  Future<void> changePassword(String password, {required String current}) {
    String hex(String p) => 'enc:${utf8.encode(p).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
    return callPost('changePassword', {
      'username': creds.username,
      'password': hex(password),
      'currentPassword': hex(current),
    });
  }
}
