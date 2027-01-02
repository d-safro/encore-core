import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart' show BaseCacheManager;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../core/platform.dart';
import '../data/account.dart';
import '../data/accounts.dart';
import '../data/jam.dart';
import '../data/my_library.dart';
import '../data/subsonic.dart';
import '../playback/handler.dart';
import 'actions.dart';
import 'anonymous.dart';
import 'screens/login.dart';

/// Your picture, the switcher it opens, and switching itself. Used by Home (the phone) and meant for the desktop's
/// top bar too: [AccountButton] is the button, [showAccountSwitcher] what it opens, [AccountSwitcherPanel] the
/// list itself (for a menu of another shape), [switchAccount] the switch.

/// Where people's pictures are kept on the device (null: the usual picture cache). Tests put their own here.
BaseCacheManager? avatarCache;

/// Someone's picture: the one they chose ([token], Conductor's `encore.account`, from [client]'s server), else
/// their first letter on a colour taken from their username, the same on every device. The letter also shows
/// while the picture loads and when it can't be fetched (offline, say).
class AccountAvatar extends StatelessWidget {
  const AccountAvatar({super.key, required this.name, required this.user, this.size = 40, this.token = '', this.client});
  final String name, user, token;
  final double size;

  /// Where the picture comes from (null: the letter only).
  final SubsonicClient? client;

  static int _hash(String s) {
    var h = 0;
    for (final c in s.toLowerCase().codeUnits) {
      h = (h * 31 + c) & 0x7fffffff;
    }
    return h;
  }

  /// The picture's size asked for: a few sizes only, so one picture isn't fetched at every size.
  static int bucket(int px) => px <= 64 ? 64 : (px <= 128 ? 128 : (px <= 256 ? 256 : 512));

  @override
  Widget build(BuildContext context) {
    final hue = (_hash(user) % 360).toDouble();
    final light = Theme.of(context).brightness == Brightness.light;
    final bg = HSLColor.fromAHSL(1, hue, 0.42, light ? 0.78 : 0.32).toColor();
    final fg = HSLColor.fromAHSL(1, hue, 0.55, light ? 0.25 : 0.82).toColor();
    final n = name.trim().isEmpty ? user.trim() : name.trim();
    final letter = Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: bg, shape: BoxShape.circle),
      child: Text(
        n.isEmpty ? '?' : String.fromCharCode(n.runes.first).toUpperCase(),
        textScaler: TextScaler.noScaling, // it's a picture: it keeps its size
        style: TextStyle(color: fg, fontSize: size * 0.44, fontWeight: FontWeight.w600, height: 1),
      ),
    );
    final c = client;
    if (token.isEmpty || c == null) return ExcludeSemantics(child: letter);
    final px = bucket((size * MediaQuery.devicePixelRatioOf(context)).round());
    return ExcludeSemantics(
      child: ClipOval(
        child: CachedNetworkImage(
          key: ValueKey('avatar|$user|$token'),
          imageUrl: '${c.avatarUri(user, token, px)}',
          // the address changes with every login token: the picture is known by its own token instead
          cacheKey: '${c.creds.base}|avatar|${user.toLowerCase()}|$token|$px',
          width: size,
          height: size,
          fit: BoxFit.cover,
          cacheManager: avatarCache,
          fadeInDuration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 200),
          placeholder: (_, _) => letter,
          errorWidget: (_, _, _) => letter,
        ),
      ),
    );
  }
}

/// A saved account's picture: from the address in use for the account in use (its home network or USB cable, as
/// everything else), from its saved address for the others.
class EntryAvatar extends ConsumerWidget {
  const EntryAvatar(this.entry, {super.key, this.size = 40});
  final AccountEntry entry;
  final double size;
  @override
  Widget build(BuildContext context, WidgetRef ref) => AccountAvatar(
    name: entry.name,
    user: entry.user,
    size: size,
    token: entry.avatar,
    client: entry.current ? ref.watch(clientProvider) : addressesFor(entry.account.creds),
  );
}

/// Someone with an account on the server in use (People), with their picture.
class PersonAvatar extends ConsumerWidget {
  const PersonAvatar(this.person, {super.key, this.size = 40});
  final Person person;
  final double size;
  @override
  Widget build(BuildContext context, WidgetRef ref) => AccountAvatar(
    name: person.shownName,
    user: person.name,
    size: size,
    token: person.avatar,
    client: ref.watch(clientProvider),
  );
}

/// Your picture as a button: opens the switcher.
class AccountButton extends ConsumerWidget {
  const AccountButton({super.key, this.size = 30});
  final double size;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final me = ref.watch(currentAccountProvider);
    if (me == null) return const SizedBox.shrink();
    return Semantics(
      button: true,
      label: 'Your account: ${me.name}. Switch accounts',
      excludeSemantics: true,
      child: IconButton(
        tooltip: 'Your account',
        onPressed: () => showAccountSwitcher(context),
        icon: EntryAvatar(me, size: size),
      ),
    );
  }
}

/// The switcher: a sheet from the bottom on the phone, a panel under the top bar's right side on the desktop.
Future<void> showAccountSwitcher(BuildContext context) {
  if (isDesktop) {
    return showDialog<void>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (ctx) => Align(
        alignment: Alignment.topRight,
        child: Padding(
          padding: const EdgeInsets.only(top: 56, right: 12),
          child: Material(
            elevation: 8,
            borderRadius: BorderRadius.circular(16),
            clipBehavior: Clip.antiAlias,
            color: Theme.of(ctx).colorScheme.surfaceContainer,
            child: const SizedBox(width: 360, child: SingleChildScrollView(child: AccountSwitcherPanel())),
          ),
        ),
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => const SafeArea(child: SingleChildScrollView(child: AccountSwitcherPanel())),
  );
}

/// You (with a tick) and "Manage your account", then every other account saved here (tap to switch), and adding
/// one.
class AccountSwitcherPanel extends ConsumerWidget {
  const AccountSwitcherPanel({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final me = ref.watch(currentAccountProvider);
    final others = [...?ref.watch(accountsProvider).value?.where((e) => !e.current)];
    final router = GoRouter.of(context);
    void close() => Navigator.of(context).pop();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (me != null) ...[
          ListTile(
            contentPadding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
            leading: EntryAvatar(me, size: 52),
            title: Text(me.name, style: t.titleMedium?.copyWith(fontWeight: FontWeight.w600), maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(me.line, maxLines: 2, overflow: TextOverflow.ellipsis),
            trailing: Icon(Icons.check_rounded, color: cs.primary, semanticLabel: 'In use'),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: OutlinedButton(
              onPressed: () {
                close();
                router.push('/account');
              },
              child: const Text('Manage your account'),
            ),
          ),
          const AnonymousSwitch(inPanel: true),
          const Divider(height: 16),
        ],
        for (final e in others)
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 20),
            leading: EntryAvatar(e),
            title: Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(e.line, maxLines: 2, overflow: TextOverflow.ellipsis),
            onTap: () async {
              final nav = Navigator.of(context);
              if (await switchAccount(context, ref, e) && nav.mounted && nav.canPop()) nav.pop();
            },
          ),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 20),
          leading: const SizedBox(width: 40, child: Icon(Icons.add_rounded)),
          title: const Text('Add an account'),
          onTap: () {
            close();
            addAccount(context, me);
          },
        ),
        if (others.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: Text(
              "Switching stops what's playing. Each account's queue is kept for when you come back.",
              style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          )
        else
          const SizedBox(height: 12),
      ],
    );
  }
}

/// The sign-in page for one more account: the server in use is filled in, so another account on it is just a name
/// and a password.
void addAccount(BuildContext context, AccountEntry? me) => Navigator.of(context, rootNavigator: true).push(
  MaterialPageRoute(builder: (_) => LoginScreen(adding: true, server: me?.account.server)),
);

/// Switches to [to]. The song playing stops; the queue of the account left is kept for when you come back, and
/// [to]'s comes back. Asks first only when you're hosting a Jam (it ends for the people in it). False when it
/// didn't switch (you said no, or it couldn't: a message says why). A second tap while it switches does nothing.
Future<bool> switchAccount(BuildContext context, WidgetRef ref, AccountEntry to) async {
  if (_switching) return false;
  _switching = true;
  try {
    return await _switchAccount(context, ref, to);
  } finally {
    _switching = false;
  }
}

/// (Not until the queue of the account switched to has loaded: that can take long when its server is away, and you
/// can switch back meanwhile.)
bool _switching = false;

Future<bool> _switchAccount(BuildContext context, WidgetRef ref, AccountEntry to) async {
  if (ref.read(jamProvider).active) {
    final go = await confirm(
      context,
      'Switch to ${to.name}?',
      'You\'re hosting a Jam: it ends for the people in it.',
      ok: 'End Jam and switch',
    );
    if (!go) return false;
    await ref.read(jamProvider.notifier).end();
  }
  if (!context.mounted) return false;
  toast(context, 'Switching to ${to.name}…');
  try {
    await ref.read(accountProvider.notifier).switchTo(to.account, beforeSwitch: audioHandler.leaveServer);
    _switching = false;
    await audioHandler.enterServer();
    return true;
  } catch (e) {
    if (context.mounted) toast(context, "Couldn't switch: $e");
    return false;
  }
}
