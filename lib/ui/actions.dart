import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';
import '../core/platform.dart';
import 'package:share_plus/share_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../data/account.dart';
import '../data/audiobooks.dart' show bookIdOf;
import '../data/library.dart';
import '../data/library_pins.dart';
import '../data/mixes.dart';
import '../data/models.dart';
import '../data/my_library.dart';
import '../data/playlist_add.dart';
import '../data/share_links.dart';
import '../data/song_details.dart';
import '../data/song_removal.dart';
import '../data/subsonic.dart' show SubsonicException, friendlyError;
import '../data/updates.dart' show openUrl;
import '../data/device_playlists.dart';
import '../data/local_files.dart' show isLocalFileId;
import 'device_playlists_ui.dart';
import '../playback/handler.dart';
import '../playback/not_for_me.dart';
import 'screens/fix_details.dart';
import 'screens/radio.dart';
import 'screens/smart_playlist.dart' show askPlaylistName;
import 'state.dart';
import 'widgets.dart' show Cover, nSongs;
import 'sheets.dart';

void toast(BuildContext context, String text) {
  if (!context.mounted) return; // the screen was closed while waiting
  _say(ScaffoldMessenger.of(context), text);
}

/// [toast] for a place that may be gone by the time it shows (you went back before the server answered).
void _say(ScaffoldMessengerState messenger, String text) {
  if (!messenger.mounted) return;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text), behavior: SnackBarBehavior.floating));
}

/// Opens a web page, and says so when it can't be.
Future<void> openLink(BuildContext context, String url) async {
  try {
    await openUrl(url);
  } catch (_) {
    if (!context.mounted) return;
    toast(context, isWeb ? 'Your browser didn\'t open the page: allow pop-ups for Encore' : 'Couldn\'t open the page');
  }
}

/// What still works when the row or page something was started from is gone before the server has answered (its `ref`
/// doesn't): taken before the wait.
(ProviderContainer, ScaffoldMessengerState) _stays(BuildContext context) =>
    (ProviderScope.containerOf(context, listen: false), ScaffoldMessenger.of(context));

/// Make a song.link-style page for something and open Android's share sheet with it.
Future<void> shareLink(BuildContext context, String label, Future<String?> Function() make) async {
  toast(context, 'Making a link…');
  try {
    final url = await make();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    if (url == null) {
      toast(context, "Couldn't find $label on streaming services");
      return;
    }
    if (isDesktop) {
      // no share sheet on the desktop: the link goes on the clipboard
      await Clipboard.setData(ClipboardData(text: url));
      if (context.mounted) toast(context, 'Link copied');
      return;
    }
    await SharePlus.instance.share(ShareParams(text: '$label\n$url', subject: label));
  } catch (e) {
    if (context.mounted) toast(context, "Couldn't make a link: $e");
  }
}

/// Heart / unheart a song. On a song you don't have yet (⬇), the heart asks the server to download it.
Future<Song> toggleStarSong(BuildContext context, WidgetRef ref, Song s) async {
  final (box, messenger) = _stays(context);
  final c = box.read(clientProvider);
  if (c == null) return s;
  if (isLocalFileId(s.id)) {
    _say(messenger, 'A file on this device can\'t be liked on your server');
    return s;
  }
  final next = !(box.read(heartsProvider)[s.id] ?? s.starred);
  try {
    next ? await c.star(id: s.id) : await c.unstar(id: s.id);
    box.read(heartsProvider.notifier).set(s.id, next);
    // a hearted song is in your library (an account with its own library)
    if (next && !s.isLookup && !(box.read(libraryMarksProvider)[s.id] ?? s.inLibrary)) {
      box.read(libraryMarksProvider.notifier).set([s.id], true);
      box.invalidate(myLibraryProvider);
    }
    final updated = s.copyWith(starred: next, userRating: box.read(ratingsProvider)[s.id]);
    audioHandler.updateSong(updated);
    box.read(dbProvider).updateSong(updated);
    box.invalidate(starredProvider);
    if (s.isLookup && next) {
      _say(messenger, 'Keeping "${s.title}": your server downloads it to your library');
    } else if (next && audioHandler.isOnTrial(s.id)) {
      audioHandler.kept(s.id);
      _say(messenger, 'Kept "${s.title}" in your library for good');
    }
    return updated;
  } catch (e) {
    _say(messenger, 'Couldn\'t update: $e');
    return s;
  }
}

Future<void> toggleStarAlbum(BuildContext context, WidgetRef ref, Album a) async {
  final (box, messenger) = _stays(context);
  final c = box.read(clientProvider);
  if (c == null) return;
  try {
    a.starred ? await c.unstar(albumId: a.id) : await c.star(albumId: a.id);
    box.invalidate(albumProvider(a.id));
    box.invalidate(starredProvider);
    if (a.isLookup && !a.starred) _say(messenger, 'Downloading "${a.name}" to your library');
  } catch (e) {
    _say(messenger, 'Couldn\'t update: $e');
  }
}

/// "Get" on an album: your server downloads the songs of it you don't have yet (⬇), to keep. Of an album you have part
/// of, each missing song is hearted, since a heart on your own album downloads nothing. Never takes a heart off.
Future<void> getMissingSongs(BuildContext context, WidgetRef ref, Album a) async {
  final (box, messenger) = _stays(context);
  final c = box.read(clientProvider);
  final ids = [for (final s in a.songs) if (s.isLookup) s.id];
  if (c == null) return;
  try {
    if (a.isLookup) {
      await c.star(albumId: a.id);
    } else {
      await c.starSongs(ids);
      for (final id in ids) {
        box.read(heartsProvider.notifier).set(id, true);
      }
      for (final s in audioHandler.songs) {
        if (ids.contains(s.id)) audioHandler.updateSong(s.copyWith(starred: true));
      }
    }
    box.invalidate(albumProvider(a.id));
    box.invalidate(starredProvider);
    _say(messenger, 'Downloading ${a.isLookup ? '"${a.name}"' : nSongs(ids.length)} to your library');
  } catch (e) {
    _say(messenger, 'Couldn\'t get ${a.isLookup || ids.length == 1 ? 'it' : 'them'}: ${friendlyError(e)}');
  }
}

Future<void> toggleStarArtist(BuildContext context, WidgetRef ref, Artist a) async {
  final (box, messenger) = _stays(context);
  final c = box.read(clientProvider);
  if (c == null) return;
  try {
    a.starred ? await c.unstar(artistId: a.id) : await c.star(artistId: a.id);
    box.invalidate(artistProvider(a.id));
  } catch (e) {
    _say(messenger, 'Couldn\'t update: $e');
  }
}

Future<void> rateSong(BuildContext context, WidgetRef ref, Song s) async {
  final (box, messenger) = _stays(context);
  final rating = await showDialog<int>(
    context: context,
    builder: (ctx) {
      var r = box.read(ratingsProvider)[s.id] ?? s.userRating ?? 0;
      return StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: const Text('Rating'),
          content: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (var i = 1; i <= 5; i++)
                IconButton(
                  tooltip: '$i star${i == 1 ? '' : 's'}',
                  iconSize: 36,
                  icon: Icon(i <= r ? Icons.star_rounded : Icons.star_outline_rounded),
                  onPressed: () => set(() => r = r == i ? 0 : i),
                ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, r), child: const Text('Save')),
          ],
        ),
      );
    },
  );
  if (rating == null) return;
  try {
    await box.read(clientProvider)!.setRating(s.id, rating);
    box.read(ratingsProvider.notifier).set(s.id, rating); // the list it's in was loaded before
    final rated = s.copyWith(userRating: rating, starred: box.read(heartsProvider)[s.id]);
    audioHandler.updateSong(rated);
    box.read(dbProvider).updateSong(rated);
  } catch (e) {
    _say(messenger, 'Couldn\'t save the rating: $e');
  }
}

/// The playlists you can add songs to: yours, or anyone's when you're an admin. Not the smart ones (their rules pick the
/// songs) or your mixes (made anew every so often, without what you added).
Future<List<Playlist>> _takeSongs(ProviderContainer box) async {
  Future<T?> soon<T>(Future<T> f) => f.then<T?>((v) => v).timeout(const Duration(seconds: 3)).catchError((_) => null);
  final mixes = soon(box.read(mixesProvider.future));
  final lists = await box.read(repoProvider).playlists();
  final made = {for (final m in (await mixes)?.mixes ?? const <Mix>[]) m.playlistId};
  final me = box.read(accountProvider).value?.username ?? '';
  final all = lists.every((p) => _isOwn(me, p)) || ((await soon(box.read(meProvider.future)))?.admin ?? false);
  return [for (final p in lists) if (!p.readonly && !made.contains(p.id) && (all || _isOwn(me, p))) p];
}

Future<void> addToPlaylist(BuildContext context, WidgetRef ref, List<Song> songs) async {
  final c = ref.read(clientProvider);
  if (c == null || songs.isEmpty) return;
  final container = ProviderScope.containerOf(context, listen: false); // (the row or page this came from may be gone by Undo)
  final lists = await _takeSongs(container);
  if (!context.mounted) return;
  final choice = isDesktop
      // the desktop: a second menu where the first was, as "Add to playlist ›" leads you to expect
      ? await showAppSheet<Object>(
          useRootNavigator: true,
          context: context,
          menu: true,
          builder: (ctx) => PlaylistPickMenu(lists),
        )
      : await showAppSheet<Object>(
    useRootNavigator: true,
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      builder: (ctx, scroll) => ListView(
        controller: scroll,
        children: [
          ListTile(
            leading: const Icon(Icons.add),
            title: const Text('New playlist'),
            onTap: () => Navigator.pop(ctx, 'new'),
          ),
          for (final p in lists)
            ListTile(
              leading: const Icon(Icons.queue_music),
              title: Text(p.name),
              subtitle: Text(nSongs(p.songCount ?? 0)),
              onTap: () => Navigator.pop(ctx, p),
            ),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return;
  // ⬇ songs (not in your library) are downloaded by the server first and only then join the playlist; the
  // server lists them at the end until they arrive. That can't be undone, so ask first when there are some.
  var wanted = songs.where((s) => s.isLookup).toList();
  final own = songs.where((s) => !s.isLookup).toList();
  if (wanted.isNotEmpty && songs.length > 1) {
    final get = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Some songs aren\'t in your library'),
        content: Text(
          '${wanted.length == 1 ? '1 song isn\'t' : '${wanted.length} songs aren\'t'} in your library yet. '
          'Your server can download ${wanted.length == 1 ? 'it' : 'them'} into your library and then add '
          '${wanted.length == 1 ? 'it' : 'them'} to the playlist. Undo can\'t take back downloads.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          if (own.isNotEmpty)
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text('Only the ${nSongs(own.length)} I have')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Get them too')),
        ],
      ),
    );
    if (get == null || !context.mounted) return;
    if (!get) wanted = [];
  }
  final ids = own.map((s) => s.id).toList();
  final what = songs.length == 1 ? '"${songs.first.title}"' : nSongs(ids.length + wanted.length);
  final later = wanted.isEmpty || songs.length == 1 ? '' : ' (${nSongs(wanted.length)} once they\'re downloaded)';
  try {
    if (choice == 'new') {
      final name = await askPlaylistName(context);
      if (name == null || name.isEmpty) return;
      final made = await c.createPlaylist(name, [...ids, ...wanted.map((s) => s.id)]);
      container.invalidate(playlistsProvider);
      if (context.mounted) {
        undoToast(context, 'Created "$name"$later', () async {
          await c.deletePlaylist(made.id);
          container.invalidate(playlistsProvider);
        });
      }
    } else if (choice is Playlist) {
      // only songs really in the playlist count (the server appends ⬇ ones still on their way)
      List<String> real(Playlist p) => [for (final s in p.songs) if (!s.id.startsWith('dz-')) s.id];
      final before = real(await c.playlist(choice.id));
      final dupes = alreadyIn(before, ids);
      var send = ids;
      if (dupes.isNotEmpty) {
        if (!context.mounted) return;
        final all = dupes.length == ids.length && wanted.isEmpty;
        final skip = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Already in the playlist'),
            content: Text(
              all
                  ? (ids.length == 1
                        ? 'This song is already in ${choice.name}.'
                        : 'All of these songs are already in ${choice.name}.')
                  : '${dupes.length == 1 ? '1 of these songs is' : '${dupes.length} of these songs are'} '
                        'already in ${choice.name}.',
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Add anyway')),
              if (!all) FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Skip them')),
            ],
          ),
        );
        if (skip == null) return;
        send = toSend(before, ids, skipDuplicates: skip);
      }
      if (send.isEmpty && wanted.isEmpty) return;
      await c.updatePlaylist(choice.id, add: [...send, ...wanted.map((s) => s.id)]);
      container.invalidate(playlistProvider(choice.id));
      container.invalidate(playlistsProvider);
      if (!context.mounted) return;
      final added = send.length == ids.length ? what : nSongs(send.length + wanted.length);
      if (send.isEmpty) {
        toast(context, 'Added $added to ${choice.name}$later');
        return;
      }
      undoToast(context, 'Added $added to ${choice.name}$later', () async {
        final idx = undoIndexes(real(await c.playlist(choice.id)), before.length, send);
        if (idx == null) throw 'the playlist changed since';
        await c.updatePlaylist(choice.id, removeIndexes: idx);
        container.invalidate(playlistProvider(choice.id));
        container.invalidate(playlistsProvider);
      });
    }
  } catch (e) {
    if (context.mounted) toast(context, 'Couldn\'t add: $e');
  }
}

/// A toast with an Undo button. [undo] runs if it's pressed; a failure shows as another toast.
void undoToast(BuildContext context, String text, Future<void> Function() undo) {
  if (!context.mounted) return;
  undoSnack(ScaffoldMessenger.of(context), text, undo);
}

/// [undoToast] for a place that may be gone by the time it shows (a song's row taken out of its list).
void undoSnack(ScaffoldMessengerState messenger, String text, Future<void> Function() undo) {
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(text),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 6),
        persist: MediaQuery.accessibleNavigationOf(messenger.context), // (a screen reader takes longer to get there)
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () async {
            try {
              await undo();
              messenger.showSnackBar(
                const SnackBar(content: Text('Undone'), behavior: SnackBarBehavior.floating),
              );
            } catch (e) {
              messenger.showSnackBar(
                SnackBar(content: Text('Couldn\'t undo: $e'), behavior: SnackBarBehavior.floating),
              );
            }
          },
        ),
      ),
    );
}

/// Where a song's row is: the playlist and its position in it, for "Remove from this playlist".
class PlaylistSpot {
  const PlaylistSpot(this.id, this.name, this.index);
  final String id, name;
  final int index;
}

/// Whether it's your own playlist (a server that doesn't say whose it is only lists yours).
bool ownPlaylist(WidgetRef ref, Playlist p) => _isOwn(ref.watch(accountProvider).value?.username ?? '', p);

bool _isOwn(String me, Playlist p) => me.isNotEmpty && (p.owner.isEmpty || p.owner.toLowerCase() == me.toLowerCase());

/// Whether you can change this playlist, as the server decides (Conductor's and Navidrome's rule): yours, or any
/// when you're an admin. Someone else's public playlist is only for listening. Friends invited through Chorus add
/// songs on its web page, not with an account, so they don't come into it. While your account (or whether it's an
/// admin) is still loading: no, so Edit doesn't flash up on someone else's playlist. Watches: call it from build.
bool canEditPlaylist(WidgetRef ref, Playlist p) {
  if ((ref.watch(accountProvider).value?.username ?? '').isEmpty) return false;
  if (ownPlaylist(ref, p)) return true;
  return ref.watch(meProvider).value?.admin ?? false;
}

/// Takes one song out of a playlist, with Undo. The playlist is read again first: if it changed since the page
/// showed it, the same song nearest to where it was goes, never another one.
Future<void> removeFromPlaylist(BuildContext context, WidgetRef ref, PlaylistSpot spot, Song song) async {
  final c = ref.read(clientProvider);
  if (c == null) return;
  final container = ProviderScope.containerOf(context);
  final messenger = ScaffoldMessenger.of(context);
  void refresh() {
    container.invalidate(playlistProvider(spot.id));
    container.invalidate(playlistsProvider);
  }

  try {
    // positions as updatePlaylist counts them: the playlist's own songs, not ⬇ ones still on their way
    final now = await playlistEntryIds(c, spot.id);
    final at = nearestIndex(now, song.id, spot.index);
    if (at < 0) {
      refresh();
      messenger.showSnackBar(
        SnackBar(content: Text('"${song.title}" isn\'t in ${spot.name} any more'), behavior: SnackBarBehavior.floating),
      );
      return;
    }
    await c.updatePlaylist(spot.id, removeIndexes: [at]);
    refresh();
    undoSnack(messenger, 'Removed "${song.title}" from ${spot.name}', () async {
      // back where it was, with adds and removes only (replacing the list would lose songs whose file is
      // missing and ask for the ⬇ ones again)
      await insertIntoPlaylist(c, spot.id, song.id, at);
      refresh();
    });
  } catch (e) {
    messenger.showSnackBar(
      SnackBar(content: Text("Couldn't remove it: ${friendlyError(e)}"), behavior: SnackBarBehavior.floating),
    );
  }
}

Future<String?> askText(BuildContext context, String title, String label, {String initial = ''}) {
  final ctl = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: ctl,
        autofocus: true,
        decoration: InputDecoration(labelText: label),
        onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(ctx, ctl.text.trim()), child: const Text('OK')),
      ],
    ),
  );
}

Future<bool> confirm(BuildContext context, String title, String text, {String ok = 'Delete', String cancel = 'Cancel'}) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(text),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(cancel)),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(ok)),
        ],
      ),
    ) ??
    false;

/// Desktop: the playlists to add to, as a menu: New playlist, then yours, with a box to find one when there are
/// many. Pops 'new' or the [Playlist] picked.
class PlaylistPickMenu extends StatefulWidget {
  const PlaylistPickMenu(this.lists, {super.key});
  final List<Playlist> lists;
  static const findFrom = 9; // this many playlists or more: a box to find one by name
  @override
  State<PlaylistPickMenu> createState() => _PlaylistPickMenuState();
}

class _PlaylistPickMenuState extends State<PlaylistPickMenu> {
  String _find = '';
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final q = _find.trim().toLowerCase();
    final shown = q.isEmpty ? widget.lists : widget.lists.where((p) => p.name.toLowerCase().contains(q)).toList();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
          child: Text('Add to playlist', style: t.labelLarge?.copyWith(color: cs.onSurfaceVariant)),
        ),
        if (widget.lists.length >= PlaylistPickMenu.findFrom)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
            child: TextField(
              autofocus: true,
              onChanged: (v) => setState(() => _find = v),
              // Enter adds to the one playlist left
              onSubmitted: (_) => shown.length == 1 ? Navigator.pop(context, shown.first) : null,
              style: t.bodyMedium,
              decoration: const InputDecoration(
                isDense: true,
                hintText: 'Find a playlist',
                prefixIcon: Icon(Icons.search_rounded, size: 18),
                prefixIconConstraints: BoxConstraints(minWidth: 36),
              ),
            ),
          ),
        ListTile(
          leading: const Icon(Icons.add_rounded),
          title: const Text('New playlist'),
          onTap: () => Navigator.pop(context, 'new'),
        ),
        const Divider(height: 9),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.only(bottom: 6),
            children: [
              if (shown.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
                  child: Text(
                    widget.lists.isEmpty ? 'No playlists yet' : 'No playlist with that name',
                    style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              for (final p in shown)
                ListTile(
                  leading: Cover(p.coverArt, size: 28, radius: 5, icon: Icons.queue_music_rounded),
                  title: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: Text(
                    '${p.songCount ?? 0}',
                    style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                  onTap: () => Navigator.pop(context, p),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Long-press / ⋮ menu for a song. [nowPlaying]: it's the song that is playing (the player's menu), so there's
/// no Play next / Add to queue. [playlist]: the row is in one of your playlists, which adds "Remove from this
/// playlist".
Future<void> showSongMenu(
  BuildContext context,
  WidgetRef ref,
  Song song, {
  List<Song>? context_,
  int? queueIndex,
  PlaylistSpot? playlist,
  bool nowPlaying = false,
}) async {
  if (isLocalFileId(song.id)) return showLocalSongMenu(context, ref, song, queueIndex: queueIndex);
  // an episode or an audiobook's file (the queue has them too): no heart, rating or playlists, and no songs like it
  final spoken = isPodcastId(song.id);
  final book = bookIdOf(song.id);
  final downloads = ref.read(downloadsProvider);
  final have = downloads.files.containsKey(song.id);
  final online = ref.read(repoProvider).online;
  final removable = ref.read(songRemovalOfferedProvider).value ?? false;
  final fixable = ref.read(canFixDetailsProvider); // an admin, on a server that changes songs' details
  // a library of your own (Conductor's encore.library): what isn't in it can be added, what is can be taken out
  final mine = ref.read(libraryMarksProvider)[song.id] ?? song.inLibrary;
  final ownLibrary = ref.read(myLibraryProvider).value?.own ?? false;
  await showAppSheet(
    context: context,
    menu: true, // the desktop: a menu where the mouse is
    showDragHandle: true,
    useRootNavigator: true, // above the mini player and the tab bar
    isScrollControlled: true,
    builder: (ctx) {
      void close() => Navigator.pop(ctx);
      final liked = ref.read(heartsProvider)[song.id] ?? song.starred;
      final stars = ref.read(ratingsProvider)[song.id] ?? song.userRating ?? 0;
      return SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                // the phone: the song's cover beside its name, so it's plain which song the menu is for
                leading: isDesktop
                    ? null
                    : Cover(
                        song.coverArt,
                        size: 48,
                        radius: 8,
                        icon: Icons.music_note_outlined,
                        artist: song.artist,
                        album: song.album,
                      ),
                title: Text(song.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(
                  [song.artist, song.album].where((x) => x.isNotEmpty).join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const Divider(height: 1),
              if (song.isLookup && audioHandler.autoGet) ...[
                MenuTile(
                  leading: const Icon(Icons.play_arrow_rounded),
                  title: const Text('Play'),
                  subtitle: const Text('Audition: your server gets it to try; heart it to keep it'),
                  onTap: () {
                    close();
                    audioHandler.playSongs([song]);
                  },
                ),
                if (!nowPlaying)
                MenuTile(
                  leading: const Icon(Icons.playlist_play),
                  title: const Text('Play next'),
                  onTap: () {
                    close();
                    audioHandler.playNext([song]);
                    toast(context, 'Playing next: ${song.title}');
                  },
                ),
                if (!nowPlaying)
                MenuTile(
                  leading: const Icon(Icons.queue_music),
                  title: const Text('Add to queue'),
                  onTap: () {
                    close();
                    audioHandler.addLast([song]);
                    toast(context, 'Added to queue: ${song.title}');
                  },
                ),
                if (online)
                  MenuTile(
                    leading: const Icon(Icons.playlist_add),
                    title: const Text('Add to playlist'),
                    subtitle: const Text('Downloads it for good, then adds it to the playlist'),
                    onTap: () {
                      close();
                      addToPlaylist(context, ref, [song]);
                    },
                  ),
              ] else if (song.isLookup) ...[
                MenuTile(
                  leading: const Icon(Icons.download_rounded),
                  title: const Text('Download to my library'),
                  subtitle: const Text('The server downloads it and adds it'),
                  onTap: () {
                    close();
                    if (!(ref.read(heartsProvider)[song.id] ?? song.starred)) toggleStarSong(context, ref, song);
                  },
                ),
                if (online)
                  MenuTile(
                    leading: const Icon(Icons.playlist_add),
                    title: const Text('Add to playlist'),
                    subtitle: const Text('Downloads it, then adds it to the playlist'),
                    onTap: () {
                      close();
                      addToPlaylist(context, ref, [song]);
                    },
                  ),
                MenuTile(
                  leading: const Icon(Icons.play_circle_outline),
                  title: const Text('Play preview'),
                  onTap: () {
                    close();
                    audioHandler.playSongs([song], allowLookup: true);
                  },
                ),
              ] else ...[
                if (online && !spoken)
                  MenuTile(
                    leading: const Icon(Icons.radio_rounded),
                    title: const Text('Song radio'),
                    subtitle: const Text('This song, then songs like it, without end'),
                    onTap: () {
                      close();
                      openSongRadio(context, song);
                    },
                  ),
                if (!nowPlaying)
                MenuTile(
                  leading: const Icon(Icons.playlist_play),
                  title: const Text('Play next'),
                  onTap: () {
                    close();
                    audioHandler.playNext([song]);
                    toast(context, 'Playing next: ${song.title}');
                  },
                ),
                if (!nowPlaying)
                MenuTile(
                  leading: const Icon(Icons.queue_music),
                  title: const Text('Add to queue'),
                  onTap: () {
                    close();
                    audioHandler.addLast([song]);
                    toast(context, 'Added to queue: ${song.title}');
                  },
                ),
                if (online && !spoken)
                  MenuTile(
                    leading: const Icon(Icons.timeline),
                    title: const Text('Mix to another song…'),
                    subtitle: const Text('A path of songs from this sound to another'),
                    onTap: () {
                      close();
                      bridgeMix(context, ref, song);
                    },
                  ),
              ],
              if (online || !song.isLookup || queueIndex != null) const MenuDivider(),
              if (online && !spoken)
                MenuTile(
                  leading: Icon(liked ? Icons.favorite : Icons.favorite_border),
                  title: Text(liked ? 'Unlike' : 'Like'),
                  onTap: () {
                    close();
                    toggleStarSong(context, ref, song);
                  },
                ),
              if (online && !song.isLookup && !spoken && !mine)
                MenuTile(
                  leading: const Icon(Icons.library_add_outlined),
                  title: const Text('Add to my library'),
                  subtitle: const Text('It\'s on the server; this lists it with your music'),
                  onTap: () {
                    close();
                    addToMyLibrary(context, ref, [song.id], '"${song.title}"');
                  },
                ),
              if (online && !song.isLookup && !spoken && mine && ownLibrary)
                MenuTile(
                  leading: const Icon(Icons.library_add_check_outlined),
                  title: const Text('Remove from my library'),
                  subtitle: const Text('It stays on the server and in your playlists'),
                  onTap: () {
                    close();
                    removeFromMyLibrary(context, ref, [song.id], '"${song.title}"');
                  },
                ),
              if (online && !song.isLookup && !spoken) ...[
                MenuTile(
                  leading: const Icon(Icons.star_outline_rounded),
                  title: Text(stars > 0 ? 'Rating: $stars/5' : 'Rate'),
                  onTap: () {
                    close();
                    rateSong(context, ref, song);
                  },
                ),
                MenuTile(
                  leading: const Icon(Icons.playlist_add),
                  title: const Text('Add to playlist'),
                  trailing: isDesktop ? const Icon(Icons.chevron_right_rounded, size: 18) : null,
                  onTap: () {
                    close();
                    addToPlaylist(context, ref, [song]);
                  },
                ),
                // playlists kept on this device: server songs and local files together
                if (ref.read(devicePlaylistsProvider).isNotEmpty)
                  MenuTile(
                    leading: const Icon(Icons.phonelink_rounded),
                    title: Text('Add to a playlist on this ${isDesktop ? 'computer' : 'device'}'),
                    onTap: () {
                      close();
                      addToDevicePlaylist(context, ref, [song]);
                    },
                  ),
              ],
              if (!song.isLookup && can.downloads && book == null)
                MenuTile(
                  leading: Icon(have ? Icons.delete_outline : Icons.offline_pin_outlined),
                  title: Text(have ? 'Remove download' : 'Download for offline'),
                  onTap: () {
                    close();
                    have
                        ? ref.read(downloadsProvider.notifier).remove([song.id])
                        : ref.read(downloadsProvider.notifier).download([song], manual: true);
                  },
                ),
              if (playlist != null && online)
                MenuTile(
                  leading: const Icon(Icons.playlist_remove_rounded),
                  title: const Text('Remove from this playlist'),
                  onTap: () {
                    close();
                    removeFromPlaylist(context, ref, playlist, song);
                  },
                ),
              if (queueIndex != null)
                MenuTile(
                  leading: const Icon(Icons.remove_circle_outline),
                  title: const Text('Remove from queue'),
                  onTap: () {
                    close();
                    audioHandler.removeQueueItemAt(queueIndex);
                  },
                ),
              if (song.albumId.isNotEmpty || song.artistId.isNotEmpty || online) const MenuDivider(),
              if (spoken && (book != null || song.albumId.isNotEmpty))
                MenuTile(
                  leading: Icon(book != null ? Icons.menu_book_rounded : Icons.podcasts_rounded),
                  title: Text(book != null ? 'Go to book' : 'Go to show'),
                  onTap: () {
                    close();
                    context.push(book != null ? '/audiobook/$book' : '/podcast/${song.albumId}');
                  },
                ),
              if (song.albumId.isNotEmpty && !spoken)
                MenuTile(
                  leading: const Icon(Icons.album_outlined),
                  title: const Text('Go to album'),
                  onTap: () {
                    close();
                    context.push('/album/${song.albumId}');
                  },
                ),
              if (song.artistId.isNotEmpty)
                MenuTile(
                  leading: const Icon(Icons.person_outline),
                  title: const Text('Go to artist'),
                  onTap: () {
                    close();
                    context.push('/artist/${song.artistId}');
                  },
                ),
              if (online && !spoken)
                MenuTile(
                  leading: const Icon(Icons.share_outlined),
                  title: const Text('Share'),
                  subtitle: const Text('A link that opens in any music app'),
                  onTap: () {
                    close();
                    shareLink(context, '${song.title} · ${song.artist}', () => songLink(song));
                  },
                ),
              if (!song.isLookup && !spoken) const MenuDivider(),
              if (!song.isLookup && !spoken) ...[
                MenuTile(
                  leading: const Icon(Icons.do_not_disturb_on_outlined),
                  title: const Text('Don\'t suggest this song'),
                  subtitle: const Text('Not in autoplay, radio or mixes; it still plays when you pick it'),
                  onTap: () async {
                    close();
                    await blockSong(song);
                    if (context.mounted) {
                      undoToast(context, 'Won\'t suggest "${song.title}"', () => unblockSong(song.id));
                    }
                  },
                ),
                if (song.artist.isNotEmpty)
                  MenuTile(
                    leading: const Icon(Icons.person_off_outlined),
                    title: Text('Don\'t suggest ${song.artist}'),
                    onTap: () async {
                      close();
                      await blockArtist(song.artist);
                      if (context.mounted) {
                        undoToast(context, 'Won\'t suggest ${song.artist}', () => unblockArtist(song.artist));
                      }
                    },
                  ),
              ],
              const MenuDivider(),
              MenuTile(
                leading: const Icon(Icons.info_outline),
                title: const Text('Details'),
                onTap: () {
                  close();
                  showSongInfo(context, song);
                },
              ),
              if (online && fixable && !song.isLookup && !spoken)
                MenuTile(
                  leading: const Icon(Icons.auto_fix_high_outlined),
                  title: const Text('Fix details…'),
                  subtitle: const Text('Change its title, artist or album, with suggested fixes'),
                  onTap: () {
                    close();
                    fixSongDetails(context, song.id);
                  },
                ),
              if (online && removable && !song.isLookup && !spoken)
                MenuTile(
                  leading: Icon(Icons.delete_forever_outlined, color: Theme.of(ctx).colorScheme.error),
                  title: Text('Remove from library…', style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
                  subtitle: const Text('Deletes it from your server, every library and device'),
                  onTap: () {
                    close();
                    removeSongForGood(context, ref, song);
                  },
                ),
            ],
          ),
        ),
      );
    },
  );
}

/// Put songs in your library (an account with its own library, or a song fetched for someone else's): [ids] are
/// songs, or an album's or artist's id for all their songs; [songIds] the songs on screen to mark as yours now.
Future<void> addToMyLibrary(BuildContext context, WidgetRef ref, List<String> ids, String what, {List<String>? songIds}) async {
  final (box, messenger) = _stays(context);
  final c = box.read(clientProvider);
  if (c == null || ids.isEmpty) return;
  try {
    await c.addToLibrary(ids);
    box.read(libraryMarksProvider.notifier).set(songIds ?? ids, true);
    box.invalidate(myLibraryProvider);
    _say(messenger, 'Added $what to your library');
  } catch (e) {
    _say(messenger, 'Couldn\'t add it: ${friendlyError(e)}');
  }
}

/// Take songs out of your library. They stay on the server (and in your playlists); nobody else's library changes.
Future<void> removeFromMyLibrary(BuildContext context, WidgetRef ref, List<String> ids, String what, {List<String>? songIds}) async {
  final (box, messenger) = _stays(context);
  final c = box.read(clientProvider);
  if (c == null || ids.isEmpty) return;
  try {
    final (removed, shared) = await c.removeFromLibrary(ids);
    if (removed == 0) {
      _say(messenger, shared > 0 ? 'It\'s part of the library everyone shares, so it stays in yours' : 'It wasn\'t in your library');
      return;
    }
    final marked = songIds ?? ids;
    box.read(libraryMarksProvider.notifier).set(marked, false);
    for (final id in marked) {
      if (box.read(heartsProvider)[id] ?? false) box.read(heartsProvider.notifier).set(id, false); // its heart goes with it
    }
    for (final s in audioHandler.songs) {
      if (s.starred && marked.contains(s.id)) audioHandler.updateSong(s); // in the player and the notification too
    }
    box.invalidate(myLibraryProvider);
    box.invalidate(starredProvider);
    undoSnack(messenger, 'Took $what out of your library', () async {
      await c.addToLibrary(ids);
      box.read(libraryMarksProvider.notifier).set(marked, true);
      box.invalidate(myLibraryProvider);
    });
  } catch (e) {
    _say(messenger, 'Couldn\'t take it out: ${friendlyError(e)}');
  }
}

String _mb(int bytes) => bytes >= 1048576 ? '${(bytes / 1048576).toStringAsFixed(1)} MB' : '${(bytes / 1024).ceil()} KB';

/// Remove a song from every library on the server for good, after showing what goes (it and its other copies,
/// file by file) and asking twice: tick "I understand", then "Remove permanently".
Future<void> removeSongForGood(BuildContext context, WidgetRef ref, Song song) async {
  final c = ref.read(clientProvider);
  if (c == null) return;
  SongRemoval what;
  try {
    what = await c.songRemoval([song.id]);
  } on SubsonicException catch (e) {
    if (context.mounted) toast(context, e.code == 50 ? 'Only an admin of your server can remove songs' : e.message);
    return;
  } catch (_) {
    if (context.mounted) toast(context, 'Couldn\'t reach your server');
    return;
  }
  if (!context.mounted || what.files.isEmpty) return;
  final copies = what.files.length;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) {
      var sure = false;
      final scheme = Theme.of(ctx).colorScheme;
      return StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          icon: Icon(Icons.delete_forever_outlined, color: scheme.error),
          title: Text('Remove "${song.title}" for good?'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  copies == 1
                      ? 'This deletes the song\'s file from your server (${_mb(what.size)}):'
                      : 'This deletes all $copies copies of the song from your server (${_mb(what.size)}):',
                ),
                const SizedBox(height: 8),
                for (final f in what.files)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Text(
                      '${f.library.isEmpty ? '' : '${f.library}: '}${f.path}',
                      style: Theme.of(ctx).textTheme.bodySmall,
                    ),
                  ),
                const SizedBox(height: 8),
                const Text(
                  'It goes from every playlist, every queue and every device\'s downloads, for everyone on the '
                  'server, and isn\'t downloaded again. This can\'t be undone.',
                ),
                const SizedBox(height: 8),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: sure,
                  onChanged: (v) => set(() => sure = v ?? false),
                  title: const Text('I understand it\'s deleted for good'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(autofocus: true, onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: scheme.error, foregroundColor: scheme.onError),
              onPressed: sure ? () => Navigator.pop(ctx, true) : null,
              child: const Text('Remove permanently'),
            ),
          ],
        ),
      );
    },
  );
  if (ok != true) return;
  final List<String> removed;
  try {
    removed = await c.removeSongs([for (final f in what.files) f.id]);
  } on SubsonicException catch (e) {
    if (context.mounted) toast(context, e.message);
    return;
  } catch (_) {
    if (context.mounted) toast(context, 'Couldn\'t reach your server');
    return;
  }
  try {
    // (the songsRemoved event does this too; here it's at once)
    await forgetRemovedSongs(ref.read(downloadsProvider.notifier), removed);
  } catch (_) {}
  if (context.mounted) {
    toast(
      context,
      removed.length == copies
          ? 'Removed "${song.title}"'
          : 'Removed ${removed.length} of $copies copies of "${song.title}"',
    );
  }
}

void showSongInfo(BuildContext context, Song s) {
  final rows = <(String, String)>[
    ('Title', s.title),
    ('Artist', s.artist),
    ('Album', s.album),
    if (s.track != null) ('Track', '${s.disc != null ? '${s.disc}-' : ''}${s.track}'),
    if (s.year != null) ('Year', '${s.year}'),
    if (s.genre.isNotEmpty) ('Genre', s.genre),
    ('Length', formatDuration(s.duration)),
    if (s.suffix.isNotEmpty) ('Format', '${s.suffix.toUpperCase()}${s.bitRate != null ? ' · ${s.bitRate} kbps' : ''}'),
    if (s.size != null) ('Size', '${(s.size! / 1048576).toStringAsFixed(1)} MB'),
    if (s.playCount != null) ('Plays', '${s.playCount}'),
    if (s.replayGain.trackGain != null) ('ReplayGain', '${s.replayGain.trackGain!.toStringAsFixed(1)} dB (track)'),
    if (s.replayGain.albumGain != null) ('ReplayGain album', '${s.replayGain.albumGain!.toStringAsFixed(1)} dB'),
    if (s.path.isNotEmpty) ('File', s.path),
  ];
  showDialog(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Song details'),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (k, v) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(k, style: Theme.of(ctx).textTheme.labelSmall),
                    SelectableText(v),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
    ),
  );
}

/// Menu for a whole collection (album, playlist, artist, genre).
/// An album's menu, the same wherever the album is shown (a card, a row of the Library's list, a tile on Home):
/// the list's and Home's had no "Pin to Library", which the card's did.
Future<void> showAlbumMenu(BuildContext context, WidgetRef ref, Album album) => showCollectionMenu(
  context,
  ref,
  album.name,
  () async => (await ref.read(repoProvider).album(album.id)).songs,
  pin: album.isLookup
      ? null
      : LibraryPin('album', album.id, album.name, cover: album.coverArt, subtitle: 'Album · ${album.artist}'),
);

Future<void> showCollectionMenu(
  BuildContext context,
  WidgetRef ref,
  String title,
  Future<List<Song>> Function() songs, {
  List<Widget> extra = const [],
  LibraryPin? pin, // offers "Pin to Library" for this playlist / album
}) async {
  final online = ref.read(repoProvider).online;
  final pinned = pin != null && ref.read(libraryPinsProvider.notifier).isPinned(pin.key);
  await showAppSheet(
    context: context,
    menu: true, // the desktop: a menu where the mouse is
    showDragHandle: true,
    useRootNavigator: true, // above the mini player and the tab bar
    isScrollControlled: true,
    builder: (ctx) {
      Future<void> run(Future<void> Function(List<Song>) f) async {
        Navigator.pop(ctx);
        await f(await songs());
      }

      return SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                // the phone: the album's or playlist's cover beside its name, where the menu knows it
                leading: isDesktop || pin == null || pin.cover.isEmpty ? null : Cover(pin.cover, size: 48, radius: 8),
                title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: isDesktop || pin == null || pin.subtitle.isEmpty
                    ? null
                    : Text(pin.subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              const Divider(height: 1),
              if (pin != null)
                MenuTile(
                  leading: Icon(pinned ? Icons.push_pin : Icons.push_pin_outlined),
                  title: Text(pinned ? 'Unpin from Library' : 'Pin to Library'),
                  onTap: () {
                    Navigator.pop(ctx);
                    ref.read(libraryPinsProvider.notifier).toggle(pin);
                    toast(context, pinned ? 'Unpinned' : 'Pinned to the top of your Library');
                  },
                ),
              if (pin != null) const MenuDivider(),
              MenuTile(
                leading: const Icon(Icons.play_arrow),
                title: const Text('Play'),
                onTap: () => run(audioHandler.playSongs),
              ),
              MenuTile(
                leading: const Icon(Icons.shuffle),
                title: const Text('Shuffle'),
                onTap: () => run((s) => audioHandler.playSongs(s, shuffle: true)),
              ),
              MenuTile(
                leading: const Icon(Icons.playlist_play),
                title: const Text('Play next'),
                onTap: () => run(audioHandler.playNext),
              ),
              MenuTile(
                leading: const Icon(Icons.queue_music),
                title: const Text('Add to queue'),
                onTap: () => run(audioHandler.addLast),
              ),
              const MenuDivider(),
              if (online)
                MenuTile(
                  leading: const Icon(Icons.playlist_add),
                  title: const Text('Add to playlist'),
                  trailing: isDesktop ? const Icon(Icons.chevron_right_rounded, size: 18) : null,
                  onTap: () => run((s) => addToPlaylist(context, ref, s)),
                ),
              if (can.downloads)
              MenuTile(
                leading: const Icon(Icons.offline_pin_outlined),
                title: const Text('Download for offline'),
                onTap: () => run((s) async {
                  await ref.read(downloadsProvider.notifier).download(s);
                  if (context.mounted) toast(context, 'Downloading ${nSongs(s.length)}');
                }),
              ),
              ...extra,
            ],
          ),
        ),
      );
    },
  );
}

/// Pick a second song, then play a gradual path of sound-alikes from [from] to it (AudioMuse on the server).
Future<void> bridgeMix(BuildContext context, WidgetRef ref, Song from) async {
  final to = await pickSong(context, ref, 'Mix towards…');
  if (to == null) return;
  final c = ref.read(clientProvider);
  if (c == null) return;
  if (context.mounted) toast(context, 'Building a path to "${to.title}"…');
  final path = await c.sonicPath(from.id, to.id, count: 20);
  if (path.isEmpty) {
    if (context.mounted) {
      toast(context, 'Your server can\'t build that path yet (are both songs analysed by AudioMuse?)');
    }
    return;
  }
  final ids = {from.id, to.id};
  await audioHandler.playSongs([from, ...path.where((s) => ids.add(s.id) && !s.isLookup), to]);
}

/// A small search dialog that returns one song from the library.
Future<Song?> pickSong(BuildContext context, WidgetRef ref, String title) {
  return showAppSheet<Song>(
    useRootNavigator: true,
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) {
      var results = <Song>[];
      var seq = 0;
      return StatefulBuilder(
        builder: (ctx, set) {
          return Padding(
            padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
            child: SizedBox(
              height: MediaQuery.sizeOf(ctx).height * 0.75,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: TextField(
                      autofocus: true,
                      decoration: InputDecoration(labelText: title, prefixIcon: const Icon(Icons.search)),
                      onChanged: (q) async {
                        final my = ++seq;
                        if (q.trim().isEmpty) return set(() => results = []);
                        final r = await ref.read(repoProvider).search(q.trim());
                        if (my == seq) set(() => results = r.songs.where((s) => !s.isLookup).toList());
                      },
                    ),
                  ),
                  Expanded(
                    child: ListView(
                      children: [
                        for (final s in results)
                          ListTile(
                            title: Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Text(s.artist, maxLines: 1),
                            onTap: () => Navigator.pop(ctx, s),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
  );
}
