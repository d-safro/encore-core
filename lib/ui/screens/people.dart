import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/platform.dart';
import '../../data/account.dart';
import '../../data/accounts.dart';
import '../../data/library.dart';
import '../../data/my_library.dart';
import '../../data/subsonic.dart' show friendlyError;
import '../account_switcher.dart';
import '../actions.dart';
import 'account.dart' show changeMyPassword, changeName;
import '../sheets.dart';
import '../widgets.dart';

/// Settings: which library this account has (the server's shared one, or its own), and, for an admin, the people
/// with an account on the server. Both only with a server that gives each account a library (Conductor's
/// `encore.library`); with any other server neither is shown.

String _libraryLine(LibraryInfo l) => l.own
    ? 'Your own: ${nSongs(l.songs)} of the ${l.serverSongs} on the server'
    : 'The shared library: everything on the server (${nSongs(l.songs)})';

/// Settings › Server: "My library", and "People" for an admin.
class LibraryTiles extends ConsumerWidget {
  const LibraryTiles({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lib = ref.watch(myLibraryProvider).value;
    if (lib == null) return const SizedBox.shrink();
    final admin = ref.watch(meProvider).value?.admin ?? false;
    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.library_music_outlined),
          title: const Text('My library'),
          subtitle: Text(_libraryLine(lib)),
          onTap: () => showMyLibrary(context, ref, lib),
        ),
        if (admin)
          ListTile(
            leading: const Icon(Icons.group_outlined),
            title: const Text('People'),
            subtitle: const Text('Accounts on this server, each with their own hearts, playlists and library'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => context.push('/people'),
          ),
      ],
    );
  }
}

/// What a kind of library means, in one place (the sheet for your own, and for someone else's).
const _ownMeans = 'Only the songs added to it: by a heart, 4 or 5 stars, a playlist, a download asked for, or '
    '"Add to my library". Everything else on the server can still be searched and played.';
const _sharedMeans = 'Everything on the server.';

/// Change which library an account has: yours ([person] null), or, for an admin, someone else's.
Future<void> showMyLibrary(BuildContext context, WidgetRef ref, LibraryInfo lib, {Person? person}) async {
  final mine = person == null;
  final whose = mine ? 'your' : '${person.name}\'s';
  final own = person?.ownLibrary ?? lib.own;
  Future<void> change(BuildContext sheet, {required bool toOwn, LibraryStart start = LibraryStart.everything}) async {
    Navigator.pop(sheet);
    final c = ref.read(clientProvider);
    if (c == null) return;
    try {
      await c.setLibrary(own: toOwn, start: start, username: person?.name);
      ref.invalidate(myLibraryProvider);
      ref.invalidate(peopleProvider);
      if (person == null) unawaited(ref.read(syncProvider.notifier).syncAgain()); // this device's copy follows
      if (context.mounted) {
        toast(
          context,
          toOwn
              ? (person == null ? 'Your library is your own now' : '${person.name} has their own library now')
              : (person == null ? 'You share the server\'s library now' : '${person.name} shares the server\'s library now'),
        );
      }
    } catch (e) {
      if (context.mounted) toast(context, 'Couldn\'t change it: ${friendlyError(e)}');
    }
  }

  await showAppSheet(
    context: context,
    showDragHandle: true,
    useRootNavigator: true,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(person == null ? 'My library' : '${person.name}\'s library'),
              subtitle: Text(
                own
                    ? 'A library of ${person == null ? 'your' : 'their'} own. $_ownMeans'
                    : 'The shared library. $_sharedMeans',
              ),
            ),
            const Divider(height: 1),
            if (own)
              ListTile(
                leading: const Icon(Icons.groups_outlined),
                title: const Text('Share the server\'s library'),
                subtitle: Text(
                  'Lists everything on the server. What\'s in $whose own library stays in it, to go back to.',
                ),
                onTap: () => change(sheet, toOwn: false),
              )
            else ...[
              ListTile(
                leading: const Icon(Icons.person_outline_rounded),
                title: Text('A library of ${mine ? 'my' : 'their'} own, with everything in it now'),
                subtitle: const Text('Nothing disappears. From here on it changes only by what\'s added or taken out.'),
                onTap: () => change(sheet, toOwn: true),
              ),
              ListTile(
                leading: const Icon(Icons.favorite_border_rounded),
                title: Text('A library of ${mine ? 'my' : 'their'} own, with only ${mine ? 'my' : 'their'} hearts and playlists'),
                subtitle: Text(
                  '${mine ? 'Your' : 'Their'} liked songs and albums, songs rated 4 or 5, and the songs of '
                  '${mine ? 'your' : 'their'} playlists. The rest stays on the server, to search and add.',
                ),
                onTap: () => change(sheet, toOwn: true, start: LibraryStart.mine),
              ),
            ],
            const SizedBox(height: 8),
          ],
        ),
      ),
    ),
  );
}

/// Everyone with an account on the server (admins).
final peopleProvider = FutureProvider.autoDispose<List<Person>>((ref) async {
  ref.watch(profileVersionProvider); // a picture or a name changed
  final c = ref.watch(clientProvider);
  if (c == null) return const [];
  return c.people();
});

/// Settings › People: the accounts on the server. Add someone, change their library or password, remove them.
class PeopleScreen extends ConsumerWidget {
  const PeopleScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final people = ref.watch(peopleProvider);
    final me = ref.watch(clientProvider)?.creds.username.toLowerCase();
    ref.watch(accountExtensionProvider); // known before a person's menu opens
    return Scaffold(
      appBar: AppBar(title: const Text('People')),
      floatingActionButton: isDesktop
          ? null
          : FloatingActionButton.extended(
              icon: const Icon(Icons.person_add_alt_1_outlined),
              label: const Text('Add someone'),
              onPressed: () => _add(context, ref),
            ),
      body: DesktopColumn(
        child: AsyncView(people, (List<Person> list) {
          return ListView(
            children: [
              if (isDesktop) AddButton('Add someone', onPressed: () => _add(context, ref)),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Text(
                  'Everyone signs in with this server\'s address and their own name and password, and has their own '
                  'hearts, playlists, plays and mixes. The music is one set of files on the server.',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              for (final p in list)
                ListTile(
                  leading: PersonAvatar(p),
                  title: Text(p.name.toLowerCase() == me ? '${p.shownName} (you)' : p.shownName),
                  subtitle: Text(
                    [
                      if (p.shownName != p.name) p.name,
                      if (p.admin) 'Admin',
                      p.ownLibrary ? 'Their own library' : 'The shared library',
                    ].join(' · '),
                  ),
                  trailing: const Icon(Icons.more_horiz_rounded),
                  onTap: () => _menu(context, ref, p, itsMe: p.name.toLowerCase() == me),
                ),
              const SizedBox(height: 88),
            ],
          );
        }, onRetry: () => ref.invalidate(peopleProvider)),
      ),
    );
  }

  Future<void> _menu(BuildContext context, WidgetRef ref, Person p, {required bool itsMe}) async {
    // pictures and names kept by the server (encore.account): an admin may change a name or take a picture away,
    // never choose someone's picture
    final profiles = ref.read(accountExtensionProvider).value == true;
    await showAppSheet(
      context: context,
      showDragHandle: true,
      useRootNavigator: true,
      isScrollControlled: true, // as tall as its rows, and it scrolls when they don't fit
      builder: (sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: PersonAvatar(p),
              title: Text(p.shownName),
              subtitle: p.shownName != p.name ? Text(p.name) : null,
            ),
            const Divider(height: 1),
            if (profiles)
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('Change name'),
                subtitle: Text('Shown as ${p.shownName}'),
                onTap: () {
                  Navigator.pop(sheet);
                  changeName(context, ref, person: p);
                },
              ),
            if (profiles && p.avatar.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.hide_image_outlined),
                title: const Text('Remove picture'),
                subtitle: Text(itsMe ? 'Your letter shows again' : 'Their letter shows again. Only they can choose a picture.'),
                onTap: () async {
                  Navigator.pop(sheet);
                  try {
                    await ref.read(clientProvider)?.deleteAvatar(username: itsMe ? null : p.name);
                    ref.read(profileVersionProvider.notifier).bump();
                    if (context.mounted) toast(context, itsMe ? 'Picture removed' : 'Removed ${p.shownName}\'s picture');
                  } catch (e) {
                    if (context.mounted) toast(context, "Couldn't remove it: ${profileError(e)}");
                  }
                },
              ),
            ListTile(
              leading: const Icon(Icons.library_music_outlined),
              title: const Text('Library'),
              subtitle: Text(p.ownLibrary ? 'Their own' : 'The shared library'),
              onTap: () {
                Navigator.pop(sheet);
                showMyLibrary(context, ref, const LibraryInfo(), person: p);
              },
            ),
            ListTile(
              leading: const Icon(Icons.password_rounded),
              title: const Text('Set a new password'),
              onTap: () {
                Navigator.pop(sheet);
                itsMe ? changeMyPassword(context, ref) : _password(context, ref, p);
              },
            ),
            if (!itsMe)
              ListTile(
                leading: Icon(Icons.person_remove_outlined, color: Theme.of(sheet).colorScheme.error),
                title: Text('Remove ${p.name}', style: TextStyle(color: Theme.of(sheet).colorScheme.error)),
                subtitle: const Text('Their hearts, playlists and library go; the music stays on the server'),
                onTap: () async {
                  Navigator.pop(sheet);
                  final sure = await confirm(
                    context,
                    'Remove ${p.name}?',
                    'Their account, hearts, playlists, plays and library are deleted. This can\'t be undone. '
                        'No music is deleted.',
                    ok: 'Remove',
                  );
                  if (!sure) return;
                  try {
                    await ref.read(clientProvider)?.removePerson(p.name);
                    ref.invalidate(peopleProvider);
                    if (context.mounted) toast(context, 'Removed ${p.name}');
                  } catch (e) {
                    if (context.mounted) toast(context, 'Couldn\'t remove them: ${friendlyError(e)}');
                  }
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _password(BuildContext context, WidgetRef ref, Person p) async {
    final pass = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text('New password for ${p.name}'),
        content: TextField(
          controller: pass,
          obscureText: true,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Password', helperText: 'At least 6 characters'),
          onSubmitted: (_) => Navigator.pop(d, true),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Save')),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    if (pass.text.length < 6) return toast(context, 'A password needs at least 6 characters');
    try {
      await ref.read(clientProvider)?.setPersonPassword(p.name, pass.text);
      if (context.mounted) toast(context, 'Password changed for ${p.name}');
    } catch (e) {
      if (context.mounted) toast(context, 'Couldn\'t change it: ${friendlyError(e)}');
    }
  }

  Future<void> _add(BuildContext context, WidgetRef ref) async {
    final added = await showDialog<String>(context: context, builder: (_) => const _AddPerson());
    if (added == null) return;
    ref.invalidate(peopleProvider);
    if (context.mounted) toast(context, 'Added $added. They sign in with this server\'s address, their name and password.');
  }
}

/// The form for a new account: a name, a password, and which library they get (their own unless you say).
class _AddPerson extends ConsumerStatefulWidget {
  const _AddPerson();
  @override
  ConsumerState<_AddPerson> createState() => _AddPersonState();
}

class _AddPersonState extends ConsumerState<_AddPerson> {
  final _name = TextEditingController(), _pass = TextEditingController();
  bool _own = true, _admin = false, _busy = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _pass.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) return setState(() => _error = 'They need a name to sign in with');
    if (_pass.text.length < 6) return setState(() => _error = 'A password needs at least 6 characters');
    final c = ref.read(clientProvider);
    if (c == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await c.addPerson(name, _pass.text, admin: _admin, ownLibrary: _own);
      if (mounted) Navigator.pop(context, name);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = friendlyError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('Add someone'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _name,
                autofocus: true,
                autocorrect: false,
                decoration: const InputDecoration(labelText: 'Name'),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _pass,
                obscureText: true,
                decoration: const InputDecoration(labelText: 'Password', helperText: 'At least 6 characters'),
                onSubmitted: (_) => _save(),
              ),
              const SizedBox(height: 16),
              Text('Their library', style: t.labelLarge),
              const SizedBox(height: 8),
              SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: true, label: Text('Their own')),
                  ButtonSegment(value: false, label: Text('The shared one')),
                ],
                selected: {_own},
                onSelectionChanged: (v) => setState(() => _own = v.first),
              ),
              const SizedBox(height: 8),
              Text(
                _own
                    ? 'Starts empty. They search the server and add what they like; it never changes your library.'
                    : 'Everything on the server, as you see it.',
                style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Admin'),
                subtitle: const Text('Can add people, change settings and delete songs'),
                value: _admin,
                onChanged: (v) => setState(() => _admin = v),
              ),
              if (_error != null) Text(_error!, style: t.bodySmall?.copyWith(color: cs.error)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: _busy ? null : _save, child: const Text('Add')),
      ],
    );
  }
}
