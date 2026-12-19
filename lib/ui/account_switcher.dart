import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../core/platform.dart';
import '../data/account.dart';
import '../data/accounts.dart';
import '../data/jam.dart';
import '../playback/handler.dart';
import 'actions.dart';
import 'screens/login.dart';

/// Your picture, the switcher it opens, and switching itself. Used by Home (the phone) and meant for the desktop's
/// top bar too: [AccountButton] is the button, [showAccountSwitcher] what it opens, [AccountSwitcherPanel] the
/// list itself (for a menu of another shape), [switchAccount] the switch.

/// Someone's picture. Until a server keeps pictures (Conductor's `encore.account`) it's their first letter, on a
/// colour taken from their username: the same on every device.
class AccountAvatar extends StatelessWidget {
  const AccountAvatar({super.key, required this.name, required this.user, this.size = 40});
  final String name, user;
  final double size;

  static int _hash(String s) {
    var h = 0;
    for (final c in s.toLowerCase().codeUnits) {
      h = (h * 31 + c) & 0x7fffffff;
    }
    return h;
  }

  @override
  Widget build(BuildContext context) {
    final hue = (_hash(user) % 360).toDouble();
    final light = Theme.of(context).brightness == Brightness.light;
    final bg = HSLColor.fromAHSL(1, hue, 0.42, light ? 0.78 : 0.32).toColor();
    final fg = HSLColor.fromAHSL(1, hue, 0.55, light ? 0.25 : 0.82).toColor();
    final n = name.trim().isEmpty ? user.trim() : name.trim();
    final letter = n.isEmpty ? '?' : String.fromCharCode(n.runes.first).toUpperCase();
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: bg, shape: BoxShape.circle),
        child: Text(
          letter,
          textScaler: TextScaler.noScaling, // it's a picture: it keeps its size
          style: TextStyle(color: fg, fontSize: size * 0.44, fontWeight: FontWeight.w600, height: 1),
        ),
      ),
    );
  }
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
        icon: AccountAvatar(name: me.name, user: me.user, size: size),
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
            leading: AccountAvatar(name: me.name, user: me.user, size: 52),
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
          const Divider(height: 16),
        ],
        for (final e in others)
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 20),
            leading: AccountAvatar(name: e.name, user: e.user),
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
/// didn't switch (you said no, or it couldn't: a message says why).
Future<bool> switchAccount(BuildContext context, WidgetRef ref, AccountEntry to) async {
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
    await audioHandler.enterServer();
    return true;
  } catch (e) {
    if (context.mounted) toast(context, "Couldn't switch: $e");
    return false;
  }
}
