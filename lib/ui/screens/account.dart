import 'dart:io' show File;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/platform.dart';
import '../../core/settings.dart';
import '../../data/account.dart';
import '../../data/accounts.dart';
import '../../data/library.dart';
import '../../data/my_library.dart';
import '../../data/subsonic.dart';
import '../../playback/handler.dart';
import '../account_switcher.dart';
import '../actions.dart';
import '../widgets.dart';
import 'people.dart';

/// Your account (Home › your picture › Manage your account): your picture and name, which library you have,
/// your password, the other accounts saved here, and signing out. Works with any server; what it can't do is
/// greyed out with a line saying why.

/// Which Conductor keeps a picture and a name for each account (`encore.account`).
const _accountConductor = '1.15';

/// Settings › Server: you, opening this page.
class AccountTile extends ConsumerWidget {
  const AccountTile({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final me = ref.watch(currentAccountProvider);
    if (me == null) return const SizedBox.shrink();
    return ListTile(
      leading: AccountAvatar(name: me.name, user: me.user),
      title: Text(me.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      // an address has no spaces to break at: cut with "…" rather than broken mid-word
      subtitle: Text(me.line, maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: () => context.push('/account'),
    );
  }
}

class AccountScreen extends ConsumerWidget {
  const AccountScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final me = ref.watch(currentAccountProvider);
    final admin = ref.watch(meProvider).value?.admin ?? false;
    final others = [...?ref.watch(accountsProvider).value?.where((e) => !e.current)];
    final kind = ref.watch(serverKindProvider).value ?? '';
    final canChangePassword = ref.watch(passwordChangeProvider);
    // greyed out with why: changing them comes with Conductor's encore.account calls (accountExtensionProvider)
    final why = ref.watch(accountExtensionProvider).value == true
        ? "Your server keeps them, but this Encore can't change them yet: it comes in an update"
        : kind == 'conductor'
        ? "Your server can't keep a picture or a name: it needs Conductor $_accountConductor or later"
        : "This server can't keep a picture or a name";
    if (me == null) return Scaffold(appBar: AppBar(title: const Text('Your account')));
    return Scaffold(
      appBar: AppBar(title: const Text('Your account')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.only(bottom: 32),
            children: [
              const SizedBox(height: 12),
              Center(child: AccountAvatar(name: me.name, user: me.user, size: 104)),
              const SizedBox(height: 14),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text(
                  me.name,
                  textAlign: TextAlign.center,
                  style: t.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text(
                  me.line,
                  textAlign: TextAlign.center,
                  style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (admin) ...[
                const SizedBox(height: 10),
                Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                    decoration: BoxDecoration(
                      border: Border.all(color: cs.outlineVariant),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text('Admin', style: t.labelMedium?.copyWith(color: cs.primary, fontWeight: FontWeight.w600)),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              ListTile(
                enabled: false,
                leading: const Icon(Icons.photo_camera_outlined),
                title: const Text('Change picture and name'),
                subtitle: Text(why),
              ),
              const SectionTitle('This account'),
              const LibraryTiles(),
              if (canChangePassword)
                ListTile(
                  leading: const Icon(Icons.lock_outline_rounded),
                  title: const Text('Change password'),
                  subtitle: const Text('Your other devices ask for it again'),
                  onTap: () => _changePassword(context, ref),
                ),
              if (can.downloads) const _DeleteDownloadsTile(),
              SectionTitle('Accounts on this $deviceWord'),
              for (final e in others)
                ListTile(
                  leading: AccountAvatar(name: e.name, user: e.user),
                  title: Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text('${e.line} · $tapWordLower to switch', maxLines: 2, overflow: TextOverflow.ellipsis),
                  onTap: () => switchAccount(context, ref, e),
                ),
              ListTile(
                leading: const Icon(Icons.add_rounded),
                title: const Text('Add an account'),
                subtitle: Text(can.downloads ? 'Each keeps its own downloads, queue and pins' : 'Each keeps its own queue and pins'),
                onTap: () => addAccount(context, me),
              ),
              const SizedBox(height: 8),
              ListTile(
                iconColor: cs.error,
                textColor: cs.error,
                leading: const Icon(Icons.logout_rounded),
                title: const Text('Sign out'),
                subtitle: Text(
                  can.downloads ? 'Downloads stay on the $deviceWord' : 'Your music stays on your server',
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
                onTap: () => signOutHere(context, ref),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Signs out of the account in use, after asking. Its downloads stay on the device, for signing in again;
/// another saved account, if any, takes its place.
Future<void> signOutHere(BuildContext context, WidgetRef ref) async {
  final name = ref.read(currentAccountProvider)?.name ?? '';
  if (!await confirm(
    context,
    'Sign out of $name?',
    can.downloads ? 'Downloads stay on the $deviceWord.' : 'Your music stays on your server.',
    ok: 'Sign out',
  )) {
    return;
  }
  await ref.read(accountProvider.notifier).signOut(beforeSwitch: audioHandler.leaveServer);
  await audioHandler.enterServer();
}

Future<void> _changePassword(BuildContext context, WidgetRef ref) async {
  final creds = ref.read(accountProvider).value;
  final c = ref.read(clientProvider);
  if (creds == null || c == null) return;
  final changed = await showDialog<bool>(
    context: context,
    builder: (_) => _PasswordDialog(creds: creds, client: c),
  );
  if (changed == true && context.mounted) toast(context, 'Password changed');
  if (changed == false) ref.invalidate(passwordChangeProvider); // the server doesn't do it: the row goes
}

/// Your password now, and the new one twice. Pops true once changed, false when the server doesn't let apps change
/// passwords (it's noted, and the row goes), null when cancelled.
class _PasswordDialog extends ConsumerStatefulWidget {
  const _PasswordDialog({required this.creds, required this.client});
  final Credentials creds;
  final SubsonicClient client;
  @override
  ConsumerState<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends ConsumerState<_PasswordDialog> {
  final _now = TextEditingController(), _new = TextEditingController(), _again = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _now.dispose();
    _new.dispose();
    _again.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    String? problem;
    if (_now.text != widget.creds.password) {
      problem = "That isn't your password now";
    } else if (_new.text.isEmpty) {
      problem = 'Type a new password';
    } else if (_new.text != _again.text) {
      problem = "The new passwords don't match";
    }
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.client.changePassword(_new.text);
    } catch (e) {
      if (refusesPasswordChange(e)) {
        final id = SavedAccount(widget.creds.base, widget.creds.username, '', '').id;
        await prefs.setBool('$noPasswordChangeKey$id', true);
        if (mounted) toast(context, "This server doesn't let apps change passwords");
        if (mounted) Navigator.pop(context, false);
        return;
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _error = friendlyError(e);
        });
      }
      return;
    }
    // kept here too (the keyring); queue and downloads carry on
    try {
      await ref.read(accountProvider.notifier).passwordChanged(_new.text);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Changed on the server, but not saved here: ${friendlyError(e)}. Sign in again with the new one.';
        });
      }
      return;
    }
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    InputDecoration d(String label) => InputDecoration(labelText: label);
    return AlertDialog(
      title: const Text('Change password'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(controller: _now, obscureText: true, autofocus: true, decoration: d('Your password now')),
            TextField(controller: _new, obscureText: true, decoration: d('New password')),
            TextField(controller: _again, obscureText: true, decoration: d('New password again'), onSubmitted: (_) => _save()),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: _busy ? null : _save, child: const Text('Change')),
      ],
    );
  }
}

/// "Delete this account's downloads": every song downloaded for the account in use, and the collections kept
/// downloaded. Other accounts' downloads stay.
class _DeleteDownloadsTile extends ConsumerWidget {
  const _DeleteDownloadsTile();

  static Future<int> _bytes(Iterable<String> paths) async {
    var n = 0;
    for (final p in paths.toSet()) {
      try {
        n += await File(p).length();
      } catch (_) {}
    }
    return n;
  }

  static String _size(int b) =>
      b >= 1 << 30 ? '${(b / (1 << 30)).toStringAsFixed(1)} GB' : '${(b / (1 << 20)).toStringAsFixed(0)} MB';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dl = ref.watch(downloadsProvider);
    final n = dl.files.length;
    if (n == 0 && dl.pins.isEmpty) return const SizedBox.shrink();
    return FutureBuilder<int>(
      future: _bytes(dl.files.values),
      builder: (context, size) {
        final what = size.hasData && size.data! > 0 ? '${nSongs(n)}, ${_size(size.data!)}' : nSongs(n);
        return ListTile(
          leading: const Icon(Icons.delete_outline_rounded),
          title: const Text("Delete this account's downloads"),
          subtitle: Text('$what on the $deviceWord'),
          onTap: () async {
            if (!await confirm(
              context,
              "Delete this account's downloads?",
              'Frees the space on the $deviceWord. Your server keeps everything, and the songs can be downloaded '
                  "again. Other accounts' downloads stay.",
            )) {
              return;
            }
            final d = ref.read(downloadsProvider.notifier);
            for (final k in [...dl.pins]) {
              d.unpin(k, const []);
            }
            await d.remove([...ref.read(downloadsProvider).files.keys]);
            if (context.mounted) toast(context, "This account's downloads are deleted");
          },
        );
      },
    );
  }
}
