import 'package:flutter/services.dart' show Clipboard;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../data/account.dart';
import '../data/link_import.dart';
import '../data/subsonic.dart';
import '../data/updates.dart' show openUrl;
import 'actions.dart' show confirm, toast;
import 'screens/getting.dart' show requestWhen;
import 'sheets.dart';
import 'state.dart' show playlistProvider, playlistsProvider;
import 'widgets.dart';

/// "From a link", at the top of Import a playlist: paste a playlist's or an album's link from Spotify, Apple
/// Music, Deezer or TIDAL, see what your server found, bring it in. Below it, the playlists that came from a
/// link, to update or unlink. Nothing shows on a server that doesn't read links.
class LinkImportSection extends ConsumerStatefulWidget {
  const LinkImportSection({super.key});
  @override
  ConsumerState<LinkImportSection> createState() => _LinkImportSectionState();
}

String _every(int hours) => hours == 24 ? 'every day' : 'every ${plural(hours, 'hour')}';

class _LinkImportSectionState extends ConsumerState<LinkImportSection> {
  final _url = TextEditingController();
  LinkImport? _found; // read and shown, not brought in yet
  SubsonicClient? _client; // the server that holds [_found], to forget it there when this closes
  String? _problem;
  bool _reading = false, _bringing = false, _getMissing = true, _keep = false;

  @override
  void initState() {
    super.initState();
    _url.addListener(() => setState(() {})); // Look is on once there's something to look at
  }

  @override
  void dispose() {
    _forgetOnServer();
    _url.dispose();
    super.dispose();
  }

  /// What was only looked at doesn't stay on the server.
  void _forgetOnServer() {
    final f = _found, c = _client;
    _found = null;
    if (f != null && c != null) c.discardImport(f.id).catchError((_) {});
  }

  Future<void> _paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim() ?? '';
    if (text.isNotEmpty && mounted) _url.text = text;
  }

  Future<void> _look() async {
    final c = ref.read(clientProvider);
    final text = _url.text.trim();
    if (c == null || text.isEmpty || _reading || _bringing) return;
    _forgetOnServer();
    setState(() {
      _reading = true;
      _problem = null;
    });
    String? problem;
    LinkImport? found;
    try {
      final r = await c.waitForImport(await c.importLink(text));
      if (r.failed) {
        problem = r.error ?? 'Couldn\'t read that link';
      } else if (r.working) {
        problem = 'Reading it is taking too long. Try again in a while.';
      } else if (r.empty) {
        problem = 'No songs found at that link';
      } else {
        found = r;
      }
      if (found == null) c.discardImport(r.id).catchError((_) {});
    } catch (e) {
      problem = '$e';
    }
    if (!mounted) {
      if (found != null) c.discardImport(found.id).catchError((_) {});
      return;
    }
    final list = found?.lists.firstOrNull;
    setState(() {
      _reading = false;
      _problem = problem;
      _found = found;
      _client = c;
      // a playlist that's kept up to date already stays so, unless you turn it off here
      _keep = (list == null || list.isNew ? null : ref.read(linkedPlaylistProvider(list.id))?.keepSynced) ?? false;
    });
  }

  Future<void> _bring() async {
    final c = _client, f = _found;
    if (c == null || f == null || _bringing) return;
    final linked = ref.read(linkedPlaylistsProvider).value ?? const LinkedPlaylists();
    final get = _getMissing && linked.canAsk && f.missingTotal > 0;
    final box = ProviderScope.containerOf(context, listen: false); // still there if this screen closes meanwhile
    setState(() {
      _bringing = true;
      _problem = null;
    });
    try {
      final r = await c.waitForImport(
        await c.startLinkImport(f.id, getMissing: get, keepSynced: f.lists.isEmpty || linked.syncHours == 0 ? null : _keep),
      );
      _found = null; // it's the server's now: nothing to forget
      box.invalidate(playlistsProvider);
      box.invalidate(linkedPlaylistsProvider);
      for (final l in r.lists) {
        if (l.id.isNotEmpty) box.invalidate(playlistProvider(l.id));
      }
      if (!mounted) return;
      if (r.failed) {
        setState(() => _problem = 'Couldn\'t bring it in: ${r.error ?? 'the server didn\'t say why'}');
        return;
      }
      final first = r.lists.firstOrNull ?? f.lists.firstOrNull;
      final what = first == null ? 'Album brought in' : (first.isNew ? 'Playlist made' : 'Playlist updated');
      toast(context, get ? '$what · ${plural(f.missingTotal, 'song')} on the way' : what);
      _url.clear();
      final made = r.lists.where((l) => l.id.isNotEmpty).toList();
      if (made.length == 1) context.pushReplacement('/playlist/${made.single.id}');
    } catch (e) {
      if (mounted) setState(() => _problem = 'Couldn\'t bring it in: $e');
    } finally {
      if (mounted) setState(() => _bringing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final linked = ref.watch(linkedPlaylistsProvider).value;
    if (linked == null || !linked.supported) return const SizedBox.shrink();
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final f = _found;
    final busy = _reading || _bringing;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('From a link', style: t.titleMedium),
        const SizedBox(height: 4),
        Text(
          'Copy a playlist\'s or an album\'s link in ${linked.names} (Share, then Copy link) and paste it here. '
          'Your server makes the playlist from the songs you have. The same link updates it later.',
          style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 12),
        DesktopWidth(
          child: TextField(
            controller: _url,
            enabled: !busy,
            keyboardType: TextInputType.url,
            autocorrect: false,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _look(),
            decoration: InputDecoration(
              labelText: 'Playlist or album link',
              hintText: 'https://open.spotify.com/playlist/…',
              suffixIcon: IconButton(
                tooltip: 'Paste',
                icon: const Icon(Icons.content_paste_rounded),
                onPressed: busy ? null : _paste,
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (_reading)
          const Row(
            children: [
              SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
              SizedBox(width: 12),
              Text('Reading the link…'),
            ],
          )
        else if (f == null)
          DesktopWidth(
            max: 280,
            child: FilledButton.icon(
              icon: const Icon(Icons.search_rounded),
              label: const Text('Look'),
              onPressed: _url.text.trim().isEmpty ? null : _look,
            ),
          ),
        if (_problem != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(_problem!, style: t.bodyMedium?.copyWith(color: cs.error)),
          ),
        if (f != null) ...[
          for (final l in f.lists)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(l.isNew ? Icons.playlist_add_rounded : Icons.sync_rounded),
              title: Text(l.name),
              subtitle: Text([
                l.isNew ? 'A new playlist' : 'Updates your playlist',
                '${nSongs(l.songs)} in your library',
                if (l.missing > 0) '${l.missing} you don\'t have',
              ].join(' · ')),
            ),
          if (f.isAlbum)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.album_rounded),
              title: const Text('An album'),
              subtitle: Text('${f.albumSongsHere} of its ${nSongs(f.albumSongs)} in your library'),
            ),
          for (final n in f.notes)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(n, style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
            ),
          if (f.missing.isNotEmpty)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text('Songs you don\'t have (${f.missingTotal})', style: t.bodyMedium),
              children: [
                for (final (artist, title) in f.missing) ListTile(dense: true, title: Text(title), subtitle: Text(artist)),
                if (f.missingTotal > f.missing.length)
                  ListTile(dense: true, title: Text('and ${f.missingTotal - f.missing.length} more')),
              ],
            ),
          if (linked.canAsk && f.missingTotal > 0)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _getMissing,
              onChanged: _bringing ? null : (v) => setState(() => _getMissing = v),
              title: const Text('Get the songs I don\'t have'),
              subtitle: const Text('Your server downloads them into your library, then each takes its place'),
            ),
          if (f.lists.isNotEmpty && linked.syncHours > 0)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _keep,
              onChanged: _bringing ? null : (v) => setState(() => _keep = v),
              title: const Text('Keep it up to date'),
              subtitle: Text(
                'Your server reads the link again ${_every(linked.syncHours)} and follows its changes. '
                'Songs you add to it yourself don\'t stay.',
              ),
            ),
          const SizedBox(height: 8),
          Row(
            children: [
              FilledButton.icon(
                icon: _bringing
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.playlist_add_check_rounded),
                label: Text(f.lists.any((l) => !l.isNew) ? 'Update the playlist' : 'Bring it in'),
                onPressed: _bringing ? null : _bring,
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: _bringing
                    ? null
                    : () => setState(() {
                        _forgetOnServer();
                        _problem = null;
                      }),
                child: const Text('Not this one'),
              ),
            ],
          ),
        ],
        if (linked.playlists.isNotEmpty) ...[
          const SizedBox(height: 20),
          Text('Linked playlists', style: t.titleSmall),
          for (final p in linked.playlists)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.link_rounded),
              title: Text(p.name),
              subtitle: Text(linkedLine(p)),
              trailing: p.syncing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : IconButton(
                      tooltip: 'Update now',
                      icon: const Icon(Icons.sync_rounded),
                      onPressed: () => updateLinkedNow(context, p.playlistId),
                    ),
              onTap: () => showLinkedPlaylist(context, p.playlistId),
            ),
        ],
        const SizedBox(height: 12),
        const Divider(),
        const SizedBox(height: 12),
      ],
    );
  }
}

/// "Spotify · updated 3 h ago · kept up to date", or why the last update didn't work.
String linkedLine(LinkedPlaylist p, [DateTime? now]) {
  if (p.error != null) return 'Couldn\'t update: ${p.error}';
  return [
    p.serviceName,
    if (p.synced != null) 'updated ${requestWhen(p.synced, now)}',
    if (p.keepSynced) 'kept up to date',
  ].join(' · ');
}

/// Read a linked playlist's link again now, and say how it went. It carries on when the screen that asked closes.
Future<void> updateLinkedNow(BuildContext context, String playlistId) async {
  final box = ProviderScope.containerOf(context, listen: false);
  final c = box.read(clientProvider);
  if (c == null) return;
  String said;
  try {
    final first = await c.updateLinkedPlaylist(playlistId, sync: true);
    box.invalidate(linkedPlaylistsProvider); // it shows as updating
    final r = first == null ? null : await c.waitForImport(first);
    said = r != null && r.failed ? 'Couldn\'t update: ${r.error ?? 'the server didn\'t say why'}' : 'Playlist updated';
  } catch (e) {
    said = 'Couldn\'t update: $e';
  }
  box.invalidate(linkedPlaylistsProvider);
  box.invalidate(playlistProvider(playlistId));
  box.invalidate(playlistsProvider);
  if (context.mounted) toast(context, said);
}

/// A linked playlist's panel: where it came from, update it, keep it up to date, unlink it.
Future<void> showLinkedPlaylist(BuildContext context, String playlistId) => showAppSheet(
  context: context,
  useRootNavigator: true,
  isScrollControlled: true,
  showDragHandle: true,
  constraints: const BoxConstraints(maxWidth: 560),
  builder: (_) => _LinkedSheet(playlistId, from: context),
);

class _LinkedSheet extends ConsumerWidget {
  const _LinkedSheet(this.playlistId, {required this.from});
  final String playlistId;
  final BuildContext from; // the screen under the panel: it stays when the panel closes, for what's said after

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final all = ref.watch(linkedPlaylistsProvider).value;
    final p = all?.of(playlistId);
    if (p == null) {
      return const SafeArea(child: Padding(padding: EdgeInsets.all(32), child: Text('This playlist isn\'t linked any more')));
    }
    final c = ref.read(clientProvider);
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(p.name, style: t.titleLarge),
            const SizedBox(height: 4),
            Text(
              'From ${p.serviceName}${p.title.isNotEmpty && p.title != p.name ? ': "${p.title}"' : ''}',
              style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            Text([
              '${nSongs(p.have)} here',
              if (p.waiting > 0) '${p.waiting} on the way',
              if (p.notFound > 0) '${p.notFound} not found',
            ].join(' · ')),
            const SizedBox(height: 4),
            Text(
              p.error != null
                  ? 'The last update didn\'t work: ${p.error}. The playlist is as it was.'
                  : p.synced == null
                      ? 'Not updated yet'
                      : 'Updated ${requestWhen(p.synced)}',
              style: t.bodySmall?.copyWith(color: p.error != null ? cs.error : cs.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            if (all!.syncHours > 0)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: p.keepSynced,
                title: const Text('Keep it up to date'),
                subtitle: Text('Your server reads the link again ${_every(all.syncHours)}'),
                onChanged: c == null
                    ? null
                    : (v) async {
                        try {
                          await c.updateLinkedPlaylist(playlistId, keepSynced: v);
                        } catch (e) {
                          if (context.mounted) toast(context, 'Couldn\'t change that: $e');
                        }
                        ref.invalidate(linkedPlaylistsProvider);
                      },
              ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.sync_rounded),
              title: const Text('Update now'),
              subtitle: const Text('Reads the link again. Songs you added to it yourself don\'t stay.'),
              enabled: !p.syncing,
              onTap: () {
                Navigator.pop(context);
                updateLinkedNow(from, playlistId);
              },
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.open_in_new_rounded),
              title: Text('Open it in ${p.serviceName}'),
              onTap: () => openUrl(p.url).catchError((_) {}),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.link_off_rounded),
              title: const Text('Unlink'),
              subtitle: const Text('The playlist stays as it is and no longer follows the link'),
              onTap: c == null
                  ? null
                  : () async {
                      if (!await confirm(
                        context,
                        'Unlink "${p.name}"?',
                        'It keeps its songs. It won\'t be updated from ${p.serviceName} any more.',
                        ok: 'Unlink',
                      )) {
                        return;
                      }
                      try {
                        await c.unlinkPlaylist(playlistId);
                      } catch (e) {
                        if (context.mounted) toast(context, 'Couldn\'t unlink it: $e');
                        return;
                      }
                      ref.invalidate(linkedPlaylistsProvider);
                      if (context.mounted) Navigator.pop(context);
                    },
            ),
          ],
        ),
      ),
    );
  }
}
