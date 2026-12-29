import 'dart:async';
import '../../core/platform.dart';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'package:flutter/semantics.dart' show CustomSemanticsAction;

import '../../data/account.dart';
import '../../data/library.dart';
import '../../data/playlist_add.dart';
import '../../data/subsonic.dart' show friendlyError;
import '../../data/cover_cache.dart';
import '../../data/cover_crop.dart';
import '../../data/models.dart';
import '../../data/playlist_covers.dart';
import '../actions.dart';
import '../state.dart';
import '../widgets.dart';
import '../sheets.dart';
import 'smart_playlist.dart';

/// Your own picture for a playlist: from your photos, your files, or one of its album covers.
Future<void> showPlaylistPicture(BuildContext context, WidgetRef ref, Playlist p) async {
  final mine = ref.read(playlistCoversProvider)[p.id];
  final choice = await showAppSheet<String>(
    context: context,
    showDragHandle: true,
    useRootNavigator: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const ListTile(title: Text('Playlist picture')),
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
          if (p.songs.any((s) => s.coverArt.isNotEmpty))
            ListTile(
              leading: const Icon(Icons.album_outlined),
              title: const Text("One of this playlist's album covers"),
              onTap: () => Navigator.pop(ctx, 'albums'),
            ),
          ListTile(
            leading: const Icon(Icons.auto_awesome_mosaic_outlined),
            title: const Text('Use the automatic picture'),
            subtitle: const Text("The server's mix of the album covers"),
            onTap: () => Navigator.pop(ctx, 'reset'),
          ),
          if (mine?.phoneOnly == true)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: Text(
                "Your server doesn't keep playlist pictures, so this playlist's picture is saved on this "
                "${isDesktop ? 'computer' : 'phone'} only.",
                style: Theme.of(ctx).textTheme.bodySmall,
              ),
            ),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return;
  final container = ProviderScope.containerOf(context);
  try {
    if (choice == 'reset') {
      await ref.read(playlistCoversProvider.notifier).reset(p.id);
      _refreshSoon(container, p.id);
      if (context.mounted) toast(context, 'Back to the automatic picture');
      return;
    }
    final Uint8List? bytes = switch (choice) {
      'photos' => await (await ImagePicker().pickImage(
        source: ImageSource.gallery,
        maxWidth: 2400,
        maxHeight: 2400,
        imageQuality: 95,
      ))?.readAsBytes(),
      'files' => await (await FilePicker.pickFiles(type: FileType.image)).firstOrNull?.readAsBytes(),
      _ => context.mounted ? await _pickAlbumCover(context, ref, p) : null,
    };
    if (bytes == null || !context.mounted) return;
    final jpeg = await Navigator.of(
      context,
      rootNavigator: true,
    ).push<Uint8List>(MaterialPageRoute(fullscreenDialog: true, builder: (_) => CropScreen(bytes)));
    if (jpeg == null || !context.mounted) return;
    toast(context, 'Saving the picture…');
    final saved = await ref.read(playlistCoversProvider.notifier).set(p.id, p.coverArt, jpeg);
    _refreshSoon(container, p.id);
    if (context.mounted) {
      toast(
        context,
        saved == CoverSaved.onServer
            ? 'Saved on your server: your other devices and apps show it too'
            : "Your server doesn't keep playlist pictures, so it's saved on this $deviceWord only",
      );
    }
  } catch (e) {
    if (context.mounted) toast(context, "Couldn't change the picture: $e");
  }
}

/// The server makes the new picture ready in the background; ask again in a moment for its new cover id.
void _refreshSoon(ProviderContainer container, String id) {
  for (final wait in const [Duration(seconds: 1), Duration(seconds: 8)]) {
    Timer(wait, () {
      container.invalidate(playlistProvider(id));
      container.invalidate(playlistsProvider);
    });
  }
}

Future<Uint8List?> _pickAlbumCover(BuildContext context, WidgetRef ref, Playlist p) async {
  final covers = albumCovers(p.songs);
  final picked = await showAppSheet<String>(
    context: context,
    showDragHandle: true,
    useRootNavigator: true,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(ctx).height * 0.7,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('Pick an album cover', style: Theme.of(ctx).textTheme.titleLarge),
            ),
            Expanded(
              child: GridView.count(
                crossAxisCount: 3,
                padding: const EdgeInsets.all(12),
                mainAxisSpacing: 12,
                crossAxisSpacing: 8,
                childAspectRatio: 0.78,
                children: [
                  for (final (cover, album) in covers.take(120))
                    InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => Navigator.pop(ctx, cover),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          AspectRatio(aspectRatio: 1, child: Cover(cover, size: double.infinity)),
                          const SizedBox(height: 4),
                          Text(
                            album,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(ctx).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
  final c = ref.read(clientProvider);
  if (picked == null || c == null) return null;
  Future<List<int>?> fetch(int? size) async {
    final r = await http
        .get(size == null ? c.url('getCoverArt', {'id': picked}) : c.coverUrl(picked, size: size))
        .timeout(const Duration(seconds: 30));
    return r.statusCode == 200 ? r.bodyBytes : null;
  }

  Future<List<int>?> cached(int bucket) async =>
      (await coverCache.getFileFromCache('${c.creds.base}|$picked|$bucket'))?.file.readAsBytes();

  // Navidrome sometimes answers a big size with its "no cover" record while the picture is still being
  // made; the copy this phone already shows, or the full-size original, is the same picture.
  final bytes = await firstRealPicture([
    () => fetch(1000),
    () => cached(1000),
    () => fetch(null),
    () => cached(500),
    () => fetch(600),
  ]);
  if (bytes == null) throw Exception("the server has no picture for that album");
  return Uint8List.fromList(bytes);
}

/// Pinch and drag a picture inside a square; answers the square as a JPEG.
class CropScreen extends StatefulWidget {
  const CropScreen(this.bytes, {super.key});
  final Uint8List bytes;
  @override
  State<CropScreen> createState() => _CropScreenState();
}

class _CropScreenState extends State<CropScreen> {
  ui.Image? _image;
  Object? _error;
  SquareCrop? _crop;
  SquareCrop? _pinchFrom;
  Offset _pinchStart = Offset.zero;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final buffer = await ui.ImmutableBuffer.fromUint8List(widget.bytes);
      // a big photo is made smaller while it's read: 2400 pixels across is plenty for a 1000-pixel square
      final codec = await ui.instantiateImageCodecWithSize(
        buffer,
        getTargetSize: (w, h) => w > 2400 ? ui.TargetImageSize(width: 2400) : ui.TargetImageSize(),
      );
      final frame = await codec.getNextFrame();
      if (mounted) setState(() => _image = frame.image);
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  Future<void> _done() async {
    final image = _image, crop = _crop;
    if (image == null || crop == null) return;
    setState(() => _saving = true);
    try {
      final out = crop.outputSide;
      // from the file itself, in plain Dart (see cropToJpeg); drawing it is only for files Dart can't read
      final fromFile = await compute(cropToJpeg, (widget.bytes, crop.source, image.width, out));
      if (fromFile != null) {
        if (mounted) Navigator.pop(context, fromFile);
        return;
      }
      final rec = ui.PictureRecorder();
      Canvas(rec).drawImageRect(
        image,
        crop.source,
        Rect.fromLTWH(0, 0, out.toDouble(), out.toDouble()),
        Paint()..filterQuality = FilterQuality.high,
      );
      final square = await rec.endRecording().toImage(out, out);
      final data = await square.toByteData(format: ui.ImageByteFormat.rawRgba);
      square.dispose();
      final jpeg = await compute(rgbaToJpeg, (out, out, data!.buffer.asUint8List()));
      if (mounted) Navigator.pop(context, jpeg);
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        toast(context, "Couldn't make the picture: $e");
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Move and zoom'),
        actions: [
          if (_saving)
            const Padding(
              padding: EdgeInsets.all(16),
              child: SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)),
            )
          else
            TextButton(onPressed: image == null ? null : _done, child: const Text('Done')),
        ],
      ),
      body: _error != null
          ? const Center(
              child: Text("Couldn't open that picture", style: TextStyle(color: Colors.white)),
            )
          : image == null
          ? const Center(child: CircularProgressIndicator())
          : LayoutBuilder(
              builder: (ctx, box) {
                final view = (box.biggest.shortestSide - 32).clamp(120.0, 600.0);
                final size = Size(image.width.toDouble(), image.height.toDouble());
                final crop = (_crop != null && _crop!.view == view) ? _crop! : SquareCrop.centred(size, view);
                _crop = crop;
                return Center(
                  child: GestureDetector(
                    onScaleStart: (d) {
                      _pinchFrom = _crop;
                      _pinchStart = d.localFocalPoint;
                    },
                    onScaleUpdate: (d) => setState(() {
                      _crop = SquareCrop.pinch(_pinchFrom!, _pinchStart, d.localFocalPoint, _pinchFrom!.zoom * d.scale);
                    }),
                    onDoubleTap: () => setState(() => _crop = SquareCrop.centred(size, view)),
                    child: Container(
                      width: view,
                      height: view,
                      decoration: BoxDecoration(border: Border.all(color: Colors.white70, width: 1.5)),
                      child: ClipRect(
                        child: Stack(
                          children: [
                            Positioned(
                              left: crop.offset.dx,
                              top: crop.offset.dy,
                              width: crop.shown.width,
                              height: crop.shown.height,
                              child: RawImage(image: image, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
      bottomNavigationBar: const SafeArea(
        child: Padding(
          padding: EdgeInsets.all(16),
          child: Text(
            'Drag to move, pinch to zoom, double-tap to start over',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white70),
          ),
        ),
      ),
    );
  }
}

// ── One screen to change a playlist ──

bool _pending(Song s) => isPendingSong(s);

/// Opens the one screen for changing a playlist: its name, description, picture, who can see it, and its songs
/// (or, for a smart playlist, its rules). What it says when it's saved shows on the page it was opened from.
/// [addFirst]: the Add songs sheet opens over it at once.
Future<void> openPlaylistEditor(
  BuildContext context,
  WidgetRef ref,
  Playlist p, {
  Map<String, dynamic>? rules,
  bool addFirst = false,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final said = await Navigator.of(context, rootNavigator: true).push<String>(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => PlaylistEditScreen(playlist: p, rules: rules, addFirst: addFirst),
    ),
  );
  // the editor's own "Took out…" with its Undo goes with it
  messenger?.removeCurrentSnackBar();
  if (said != null) messenger?.showSnackBar(SnackBar(content: Text(said), behavior: SnackBarBehavior.floating));
}

/// What the toast says after saving: plain "Saved", or what happened to changes someone else made meanwhile.
String savedMessage(PlaylistSave? plan) {
  if (plan == null || !plan.othersChanged) return 'Saved';
  final kept = plan.keptAdded;
  if (kept > 0) {
    return 'Saved your changes. ${kept == 1 ? '1 song someone added' : '$kept songs someone added'} while you were '
        'editing ${kept == 1 ? 'is' : 'are'} kept at the end';
  }
  return 'Saved your changes. Someone else changed this playlist while you were editing: their changes are kept too';
}

class PlaylistEditScreen extends ConsumerStatefulWidget {
  const PlaylistEditScreen({super.key, required this.playlist, this.rules, this.addFirst = false});
  final Playlist playlist;

  /// A smart playlist's rules: then the screen has Edit rules in place of the songs. Empty when they couldn't be read:
  /// then there's no Edit rules either (saving would replace the real ones).
  final Map<String, dynamic>? rules;
  final bool addFirst;
  @override
  ConsumerState<PlaylistEditScreen> createState() => _PlaylistEditScreenState();
}

class _PlaylistEditScreenState extends ConsumerState<PlaylistEditScreen> {
  late Playlist _p = widget.playlist;
  late final _name = TextEditingController(text: _p.name);
  late final _notes = TextEditingController(text: _p.comment);
  late bool _public = _p.public;
  late final List<Song> _before = [for (final s in _p.songs) if (!_pending(s)) s];
  late final List<Song> _songs = [..._before];
  late final int _waiting = _p.songs.where(_pending).length;
  bool _saving = false, _leaving = false;

  late Map<String, dynamic>? _rulesNow = widget.rules; // as last saved: they can be opened again from here
  bool get _smart => widget.rules != null;

  bool get _songsChanged {
    if (_songs.length != _before.length) return true;
    for (var i = 0; i < _songs.length; i++) {
      if (_songs[i].id != _before[i].id) return true;
    }
    return false;
  }

  bool get _changed =>
      _name.text.trim() != _p.name || _notes.text.trim() != _p.comment || _public != _p.public || _songsChanged;

  @override
  void initState() {
    super.initState();
    _name.addListener(_redraw);
    _notes.addListener(_redraw);
    if (widget.addFirst) WidgetsBinding.instance.addPostFrameCallback((_) => _add());
  }

  void _redraw() => setState(() {});

  @override
  void dispose() {
    _name.dispose();
    _notes.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final c = ref.read(clientProvider);
    if (c == null || _saving) return;
    final name = _name.text.trim();
    if (name.isEmpty) {
      toast(context, 'A playlist needs a name');
      return;
    }
    setState(() => _saving = true);
    final notes = _notes.text.trim();
    final details = name != _p.name || notes != _p.comment || _public != _p.public;
    var detailsSaved = false;
    try {
      if (details) {
        await c.updatePlaylist(
          _p.id,
          name: name == _p.name ? null : name,
          comment: notes == _p.comment ? null : notes,
          public: _public == _p.public ? null : _public,
        );
        detailsSaved = true;
        // saved: a second try (the songs failed) doesn't send them again, and they no longer count as changes
        _p = Playlist(
          id: _p.id,
          name: name,
          comment: notes,
          owner: _p.owner,
          coverArt: _p.coverArt,
          songCount: _p.songCount,
          duration: _p.duration,
          public: _public,
          readonly: _p.readonly,
          songs: _p.songs,
          changed: _p.changed,
        );
      }
      PlaylistSave? plan;
      if (!_smart && _songsChanged) {
        plan = await savePlaylistSongs(c, _p.id, [for (final s in _before) s.id], [for (final s in _songs) s.id]);
      }
      ref.invalidate(playlistProvider(_p.id));
      ref.invalidate(playlistsProvider);
      if (!mounted) return;
      _leaving = true;
      Navigator.pop(context, savedMessage(plan));
    } catch (e) {
      if (detailsSaved) {
        ref.invalidate(playlistProvider(_p.id));
        ref.invalidate(playlistsProvider);
      }
      if (mounted) {
        setState(() => _saving = false);
        toast(
          context,
          detailsSaved
              ? "Name saved; the songs couldn't be saved. Try again."
              : "Couldn't save: ${friendlyError(e)}",
        );
      }
    }
  }

  /// Back, Cancel or Escape with changes: ask first.
  Future<void> _leave() async {
    if (!_changed ||
        await confirm(
          context,
          'Leave without saving?',
          "Your changes to this playlist aren't saved.",
          ok: 'Leave without saving',
          cancel: 'Keep editing',
        )) {
      _leaving = true;
      if (mounted) Navigator.pop(context);
    }
  }

  Future<void> _add() => showAddSongs(
    context,
    ref,
    playlistName: _name.text.trim().isEmpty ? _p.name : _name.text.trim(),
    has: () => {for (final s in _songs) s.id},
    onAdd: (s) async => setState(() => _songs.add(s)),
  );

  void _remove(int i) {
    final s = _songs[i];
    setState(() => _songs.removeAt(i));
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text('Took out "${s.title}". Save to keep it that way.'),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 6),
          persist: MediaQuery.accessibleNavigationOf(context),
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () {
              if (mounted) setState(() => _songs.insert(i.clamp(0, _songs.length), s));
            },
          ),
        ),
      );
  }

  void _move(int from, int to) => setState(() {
    if (to > from) to--;
    _songs.insert(to, _songs.removeAt(from));
  });

  Future<void> _rules() async {
    final saved = await Navigator.of(context).push<Map<String, dynamic>>(
      MaterialPageRoute(builder: (_) => SmartPlaylistScreen(id: _p.id, name: _name.text.trim(), rules: _rulesNow)),
    );
    if (saved != null) _rulesNow = saved;
    // the rules screen saves the name with the rules: start from what the server has now
    final c = ref.read(clientProvider);
    if (c == null || !mounted) return;
    ref.invalidate(playlistProvider(_p.id));
    ref.invalidate(playlistRulesProvider(_p.id));
    try {
      final fresh = await c.playlist(_p.id);
      if (!mounted) return;
      final typed = _name.text.trim() != _p.name;
      setState(() => _p = fresh);
      if (!typed) _name.text = fresh.name;
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final online = ref.watch(repoProvider).online;
    final mine = ref.watch(playlistCoversProvider)[_p.id];
    final tap = isDesktop ? 'Click' : 'Tap';
    final details = <Widget>[
      Center(
        child: Column(
          children: [
            Semantics(
              button: true,
              label: 'Change picture',
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: online ? () => showPlaylistPicture(context, ref, _p) : null,
                child: Cover(
                  shownPlaylistCover(mine, _p.coverArt, online: online),
                  // a short screen (a small phone, one held sideways): smaller, so the songs show sooner
                  size: MediaQuery.sizeOf(context).height < 640 ? 88 : 132,
                  radius: 12,
                  icon: Icons.queue_music_rounded,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: online ? () => showPlaylistPicture(context, ref, _p) : null,
              icon: const Icon(Icons.image_outlined, size: 18),
              label: const Text('Change picture'),
            ),
          ],
        ),
      ),
      const SizedBox(height: 8),
      TextField(
        controller: _name,
        textCapitalization: TextCapitalization.sentences,
        textInputAction: TextInputAction.next,
        decoration: const InputDecoration(labelText: 'Name', border: OutlineInputBorder()),
      ),
      const SizedBox(height: 12),
      TextField(
        controller: _notes,
        minLines: 1,
        maxLines: 4,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(labelText: 'Description', border: OutlineInputBorder()),
      ),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Public'),
        subtitle: Text(_public ? 'Everyone with an account on your server can see it' : 'Only you can see it'),
        value: _public,
        onChanged: (v) => setState(() => _public = v),
      ),
      if (_smart) ...[
        const SizedBox(height: 8),
        Text('This playlist fills itself from its rules.', style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
        const SizedBox(height: 8),
        if (widget.rules!.isEmpty)
          Text(
            "They couldn't be read from your server just now, so they can't be changed here.",
            style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
          )
        else
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
              onPressed: _rules,
              icon: const Icon(Icons.tune_rounded),
              label: const Text('Edit rules'),
            ),
          ),
      ] else ...[
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: Text(
                nSongs(_songs.length),
                style: t.titleMedium,
              ),
            ),
            FilledButton.tonalIcon(
              onPressed: _add,
              icon: const Icon(Icons.add_rounded),
              label: const Text('Add songs'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          _songs.isEmpty
              ? 'No songs yet. $tap Add songs to find some in your library.'
              : 'Drag a song by the handle on the right to move it; ${tap.toLowerCase()} the minus to take it out.',
          style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        ),
        if (_waiting > 0)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '${_waiting == 1 ? '1 song is' : '$_waiting songs are'} still downloading: '
              '${_waiting == 1 ? 'it joins' : 'they join'} the end of the playlist when '
              '${_waiting == 1 ? 'it arrives' : 'they arrive'}.',
              style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
        const SizedBox(height: 4),
      ],
    ];
    return PopScope(
      canPop: _leaving || !_changed,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leave();
      },
      child: Scaffold(
        appBar: AppBar(
          leadingWidth: 96,
          leading: TextButton(onPressed: _saving ? null : _leave, child: const Text('Cancel')),
          title: const Text('Edit playlist'),
          actions: [
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: _saving
                  ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : FilledButton(onPressed: online ? _save : null, child: const Text('Save')),
            ),
          ],
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ReorderableListView.builder(
              buildDefaultDragHandles: false,
              padding: const EdgeInsets.only(bottom: 32),
              header: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: details),
              ),
              itemCount: _smart ? 0 : _songs.length,
              onReorder: _move,
              itemBuilder: (_, i) {
                final s = _songs[i];
                return Semantics(
                  key: ValueKey('${s.id}#${identityHashCode(s)}#$i'),
                  customSemanticsActions: {
                    if (i > 0) const CustomSemanticsAction(label: 'Move up'): () => _move(i, i - 1),
                    if (i < _songs.length - 1) const CustomSemanticsAction(label: 'Move down'): () => _move(i, i + 2),
                  },
                  child: ListTile(
                    contentPadding: const EdgeInsets.only(left: 4, right: 8),
                    leading: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: 'Take out "${s.title}"',
                          icon: Icon(Icons.remove_circle_outline_rounded, color: cs.error),
                          onPressed: () => _remove(i),
                        ),
                        Cover(s.coverArt, size: 44, icon: Icons.music_note),
                      ],
                    ),
                    title: Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(s.artist, maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: ReorderableDragStartListener(
                      index: i,
                      child: Tooltip(
                        message: 'Drag to move',
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: Icon(Icons.drag_handle_rounded, color: cs.onSurfaceVariant),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

// ── Add songs: find songs and add them one by one, the sheet staying open ──

/// The Add songs sheet: a box to search the library, and Recently played and Liked songs before anything's typed.
/// Each song has a + ([onAdd]); songs already in the playlist ([has]) have a tick. It stays open until Done.
Future<void> showAddSongs(
  BuildContext context,
  WidgetRef ref, {
  required String playlistName,
  required Set<String> Function() has,
  required Future<void> Function(Song) onAdd,
}) => showAppSheet<void>(
  context: context,
  useRootNavigator: true,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (ctx) => isDesktop || sheetOpener != null
      ? SizedBox(
          width: 560,
          height: (MediaQuery.sizeOf(ctx).height * 0.8).clamp(320.0, 720.0),
          child: AddSongsPanel(playlistName: playlistName, has: has, onAdd: onAdd),
        )
      : DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.92,
          minChildSize: 0.5,
          maxChildSize: 0.92,
          builder: (ctx, scroll) =>
              AddSongsPanel(playlistName: playlistName, has: has, onAdd: onAdd, scroll: scroll),
        ),
);

/// Songs to suggest before anything's typed: from the albums played last, newest first, and your liked songs.
final addSongsSuggestionsProvider = FutureProvider.autoDispose<(List<Song>, List<Song>)>((ref) async {
  final repo = ref.watch(repoProvider);
  var recent = <Song>[];
  try {
    final albums = await repo.albums('recent', size: 6);
    final songs = <Song>[];
    for (final a in await Future.wait([for (final a in albums.where((a) => !a.isLookup)) repo.album(a.id)])) {
      songs.addAll(a.songs.where((s) => !_pending(s)));
    }
    // the songs played last first (where the server says when); the rest in album order
    final when = {for (final s in songs) s.id: s.played};
    songs.sort((a, b) {
      final x = when[a.id], y = when[b.id];
      if (x == null || y == null) return x == null ? (y == null ? 0 : 1) : -1;
      return y.compareTo(x);
    });
    final seen = <String>{};
    recent = [for (final s in songs) if (seen.add(s.id)) s].take(20).toList();
  } catch (_) {}
  var liked = <Song>[];
  try {
    liked = (await repo.starred()).songs.where((s) => !_pending(s)).take(30).toList();
  } catch (_) {}
  return (recent, liked);
});

class AddSongsPanel extends ConsumerStatefulWidget {
  const AddSongsPanel({super.key, required this.playlistName, required this.has, required this.onAdd, this.scroll});
  final String playlistName;
  final Set<String> Function() has;
  final Future<void> Function(Song) onAdd;
  final ScrollController? scroll;
  @override
  ConsumerState<AddSongsPanel> createState() => _AddSongsPanelState();
}

class _AddSongsPanelState extends ConsumerState<AddSongsPanel> {
  final _query = TextEditingController();
  Timer? _wait;
  String _asked = '';
  Future<List<Song>>? _found;
  final _adding = <String>{};
  int _added = 0;

  @override
  void dispose() {
    _wait?.cancel();
    _query.dispose();
    super.dispose();
  }

  void _typed(String v) {
    _wait?.cancel();
    _wait = Timer(const Duration(milliseconds: 300), () {
      final q = v.trim();
      if (!mounted || q == _asked) return;
      setState(() {
        _asked = q;
        _found = q.isEmpty
            ? null
            : ref.read(repoProvider).search(q, lyrics: false).then((r) => r.songs.where((s) => !_pending(s)).toList());
      });
    });
  }

  Future<void> _add(Song s) async {
    if (!_adding.add(s.id)) return;
    setState(() {});
    try {
      await widget.onAdd(s);
      if (mounted) setState(() => _added++);
    } catch (e) {
      if (mounted) toast(context, "Couldn't add it: ${friendlyError(e)}");
    } finally {
      _adding.remove(s.id);
      if (mounted) setState(() {});
    }
  }

  Widget _row(Song s) {
    final inIt = widget.has().contains(s.id);
    final busy = _adding.contains(s.id);
    final cs = Theme.of(context).colorScheme;
    return ListTile(
      leading: Cover(s.coverArt, size: 44, icon: Icons.music_note),
      title: Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [s.artist, s.album].where((x) => x.isNotEmpty).join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      onTap: inIt || busy ? null : () => _add(s),
      trailing: busy
          ? const SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2))
          : inIt
          ? Tooltip(
              message: 'In the playlist',
              child: Icon(Icons.check_circle_rounded, color: cs.primary, semanticLabel: 'In the playlist'),
            )
          : IconButton(
              tooltip: 'Add "${s.title}"',
              icon: const Icon(Icons.add_circle_outline_rounded),
              onPressed: () => _add(s),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final found = _found;
    List<Widget> section(String title, List<Song> songs) => [
      if (songs.isNotEmpty) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(title, style: t.titleSmall?.copyWith(color: cs.onSurfaceVariant)),
        ),
        for (final s in songs) _row(s),
      ],
    ];
    final Widget list = found == null
        ? ref
              .watch(addSongsSuggestionsProvider)
              .when(
                data: (r) {
                  final (recent, liked) = r;
                  if (recent.isEmpty && liked.isEmpty) {
                    return const EmptyState(Icons.search_rounded, 'Search your library for songs to add');
                  }
                  return ListView(
                    controller: widget.scroll,
                    children: [...section('Recently played', recent), ...section('Liked songs', liked)],
                  );
                },
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (_, _) => const EmptyState(Icons.search_rounded, 'Search your library for songs to add'),
              )
        : FutureBuilder<List<Song>>(
            future: found,
            builder: (ctx, snap) {
              if (snap.hasError) return EmptyState(Icons.error_outline_rounded, "Couldn't search: ${snap.error}");
              if (!snap.hasData) return const Center(child: CircularProgressIndicator());
              final songs = snap.data!;
              if (songs.isEmpty) return EmptyState(Icons.search_off_rounded, 'No songs found for "$_asked"');
              return ListView(controller: widget.scroll, children: [for (final s in songs) _row(s)]);
            },
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(16, isDesktop ? 16 : 0, 8, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Add songs to ${widget.playlistName}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: t.titleLarge,
                ),
              ),
              TextButton(onPressed: () => Navigator.pop(context), child: const Text('Done')),
            ],
          ),
        ),
        if (_added > 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Semantics(
              liveRegion: true,
              child: Text('Added ${nSongs(_added)}', style: t.bodySmall?.copyWith(color: cs.primary)),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          child: TextField(
            controller: _query,
            autofocus: isDesktop,
            onChanged: _typed,
            textInputAction: TextInputAction.search,
            decoration: const InputDecoration(
              hintText: 'Search your library',
              prefixIcon: Icon(Icons.search_rounded),
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
        ),
        Expanded(child: list),
        SizedBox(height: MediaQuery.viewInsetsOf(context).bottom),
      ],
    );
  }
}
