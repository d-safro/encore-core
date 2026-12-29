import 'dart:io' show File;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:image_picker/image_picker.dart';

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
import '../sheets.dart';
import '../widgets.dart';
import 'playlist_edit.dart' show CropScreen;
import 'people.dart';

/// Your account (Home › your picture › Manage your account): your picture and name, which library you have,
/// your password, the other accounts saved here, and signing out. Works with any server; what it can't do is
/// greyed out with a line saying why.

/// Which Conductor keeps a picture and a name for each account (`encore.account`).
const _accountConductor = '1.14';

/// Settings › Server: you, opening this page.
class AccountTile extends ConsumerWidget {
  const AccountTile({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final me = ref.watch(currentAccountProvider);
    if (me == null) return const SizedBox.shrink();
    return ListTile(
      leading: EntryAvatar(me),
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
    // what "This account" has under it (see the heading)
    final hasLibrary = ref.watch(myLibraryProvider).value != null;
    final hasDownloads = ref.watch(
      downloadsProvider.select((d) => d.files.isNotEmpty || d.pins.isNotEmpty || d.progress.isNotEmpty),
    );
    // a picture and a name of your own, where the server keeps them (Conductor's encore.account); else greyed out
    // with why
    final editable = ref.watch(accountExtensionProvider).value == true;
    final why = ref.watch(offlineProvider)
        ? "You can change your picture and name when you're online again"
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
              Center(child: _Picture(me, editable: editable)),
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
                    child: Text(
                      'Admin',
                      style: t.labelMedium?.copyWith(color: cs.primary, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              if (editable) ...[
                ListTile(
                  leading: const Icon(Icons.photo_camera_outlined),
                  title: const Text('Change picture'),
                  subtitle: Text(
                    me.avatar.isEmpty
                        ? 'Your other devices, and everyone on your server, see it'
                        : 'Choose another, or go back to your letter',
                  ),
                  onTap: () => changePicture(context, ref),
                ),
                ListTile(
                  leading: const Icon(Icons.edit_outlined),
                  title: const Text('Change name'),
                  subtitle: Text(
                    me.card.displayName.trim().isEmpty
                        ? 'People see your username, ${me.user}'
                        : 'People see ${me.name}',
                  ),
                  onTap: () => changeName(context, ref),
                ),
              ] else
                ListTile(
                  enabled: false,
                  leading: const Icon(Icons.photo_camera_outlined),
                  title: const Text('Change picture and name'),
                  subtitle: Text(why),
                ),
              // (a server that keeps no library of your own and can't change a password, with nothing downloaded,
              // left the heading over nothing)
              if (hasLibrary || canChangePassword || (can.downloads && hasDownloads)) const SectionTitle('This account'),
              const LibraryTiles(),
              if (canChangePassword)
                ListTile(
                  leading: const Icon(Icons.lock_outline_rounded),
                  title: const Text('Change password'),
                  subtitle: const Text('Your other devices ask for it again'),
                  onTap: () => changeMyPassword(context, ref),
                ),
              if (can.downloads) const _DeleteDownloadsTile(),
              SectionTitle('Accounts on this $deviceWord'),
              for (final e in others)
                ListTile(
                  leading: EntryAvatar(e),
                  title: Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text('${e.line} · $tapWordLower to switch', maxLines: 2, overflow: TextOverflow.ellipsis),
                  onTap: () => switchAccount(context, ref, e),
                ),
              ListTile(
                leading: const Icon(Icons.add_rounded),
                title: const Text('Add an account'),
                subtitle: Text(
                  can.downloads ? 'Each keeps its own downloads, queue and pins' : 'Each keeps its own queue and pins',
                ),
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

/// Your picture, big; on a server that keeps pictures, a camera on it: tap to change it.
class _Picture extends ConsumerWidget {
  const _Picture(this.me, {required this.editable});
  final AccountEntry me;
  final bool editable;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final picture = EntryAvatar(me, size: 104);
    if (!editable) return picture;
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: 'Change picture',
      excludeSemantics: true,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: () => changePicture(context, ref),
        child: Stack(
          children: [
            picture,
            Positioned(
              right: 0,
              bottom: 0,
              child: Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: cs.primary,
                  shape: BoxShape.circle,
                  border: Border.all(color: Theme.of(context).scaffoldBackgroundColor, width: 3),
                ),
                child: Icon(Icons.photo_camera_rounded, size: 18, color: cs.onPrimary),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// After the server took a new picture or name: kept on the account's card, and shown again everywhere.
Future<void> _saved(WidgetRef ref, Person p) async {
  final me = ref.read(currentAccountProvider);
  if (me != null) await AccountCard.save(me.id, me.card.copyWith(displayName: p.displayName, avatar: p.avatar));
  ref.read(profileVersionProvider.notifier).bump();
  ref.invalidate(accountsProvider);
}

/// Tests: what "Choose from your photos" / "Choose a file" picks ('photos' or 'files'), in place of the
/// device's own picker.
Future<Uint8List?> Function(String from)? debugPickPicture;

/// Change your picture: from your photos or your files, moved and zoomed into a square on the device and sent
/// as a JPEG (so a HEIC photo or any other kind the server doesn't take still works where the device can show
/// it); or back to your letter.
Future<void> changePicture(BuildContext context, WidgetRef ref) async {
  final me = ref.read(currentAccountProvider);
  final c = ref.read(clientProvider);
  if (me == null || c == null) return;
  final choice = await showAppSheet<String>(
    context: context,
    showDragHandle: true,
    useRootNavigator: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const ListTile(title: Text('Your picture')),
          // the desktop has one file chooser for both
          if (!isDesktop)
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Choose from your photos'),
              onTap: () => Navigator.pop(ctx, 'photos'),
            ),
          ListTile(
            leading: const Icon(Icons.folder_open_outlined),
            title: Text(isDesktop ? 'Choose a picture' : 'Choose a file'),
            onTap: () => Navigator.pop(ctx, 'files'),
          ),
          if (me.avatar.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.hide_image_outlined),
              title: const Text('Remove picture'),
              subtitle: const Text('Your letter shows again'),
              onTap: () => Navigator.pop(ctx, 'remove'),
            ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return;
  try {
    if (choice == 'remove') {
      await _saved(ref, await c.deleteAvatar());
      if (context.mounted) toast(context, 'Picture removed');
      return;
    }
    final Uint8List? bytes = debugPickPicture != null
        ? await debugPickPicture!(choice)
        : choice == 'photos'
        ? await (await ImagePicker().pickImage(
            source: ImageSource.gallery,
            maxWidth: 2400,
            maxHeight: 2400,
          ))?.readAsBytes()
        : await (await FilePicker.pickFiles(type: FileType.image)).firstOrNull?.readAsBytes();
    if (bytes == null || !context.mounted) return;
    final jpeg = await Navigator.of(
      context,
      rootNavigator: true,
    ).push<Uint8List>(MaterialPageRoute(fullscreenDialog: true, builder: (_) => CropScreen(bytes)));
    if (jpeg == null || !context.mounted) return;
    toast(context, 'Saving your picture…');
    await _saved(ref, await c.setAvatar(jpeg));
    if (context.mounted) toast(context, 'Your picture is saved: your other devices show it too');
  } catch (e) {
    if (context.mounted) toast(context, "Couldn't change your picture: ${profileError(e)}");
  }
}

/// Change the name you show (yours, or for an admin [person]'s): '' shows the username.
Future<void> changeName(BuildContext context, WidgetRef ref, {Person? person}) async {
  final me = ref.read(currentAccountProvider);
  final c = ref.read(clientProvider);
  if (c == null || (person == null && me == null)) return;
  final user = person?.name ?? me!.user;
  final now = person?.displayName ?? me!.card.displayName;
  final ctl = TextEditingController(text: now);
  final name = await showDialog<String>(
    context: context,
    builder: (d) => AlertDialog(
      title: Text(person == null ? 'Your name' : 'Name for $user'),
      content: TextField(
        controller: ctl,
        autofocus: true,
        maxLength: maxDisplayName,
        textCapitalization: TextCapitalization.words,
        decoration: InputDecoration(
          labelText: 'Name',
          helperText: 'Leave it empty to show the username, $user',
          helperMaxLines: 2,
        ),
        onSubmitted: (v) => Navigator.pop(d, v),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(d), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(d, ctl.text), child: const Text('Save')),
      ],
    ),
  );
  if (name == null || name.trim() == now.trim() || !context.mounted) return;
  try {
    final p = await c.setProfile(name, username: person?.name);
    if (person == null || person.name.toLowerCase() == me?.user.toLowerCase()) {
      await _saved(ref, p);
    } else {
      ref.read(profileVersionProvider.notifier).bump();
    }
    if (context.mounted) toast(context, name.trim().isEmpty ? 'The username shows again' : 'Name saved');
  } catch (e) {
    if (context.mounted) toast(context, "Couldn't change the name: ${profileError(e)}");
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

/// The password of the account in use: asks for the one now and the new one, and keeps the new one here too.
Future<void> changeMyPassword(BuildContext context, WidgetRef ref) async {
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
      await widget.client.changePassword(_new.text, current: _now.text);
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
            TextField(
              controller: _again,
              obscureText: true,
              decoration: d('New password again'),
              onSubmitted: (_) => _save(),
            ),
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
    if (n == 0 && dl.pins.isEmpty && dl.progress.isEmpty) return const SizedBox.shrink();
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
            await ref.read(downloadsProvider.notifier).removeAll();
            if (context.mounted) toast(context, "This account's downloads are deleted");
          },
        );
      },
    );
  }
}
