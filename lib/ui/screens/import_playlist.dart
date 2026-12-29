import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/account.dart';
import '../../data/library.dart';
import '../../data/models.dart';
import '../../data/playlist_import.dart';
import '../../data/subsonic.dart' show friendlyError;
import '../actions.dart' show toast;
import '../link_import_ui.dart';
import '../state.dart' show playlistsProvider;
import '../widgets.dart';

/// Import a playlist from another app: by its link (link_import_ui.dart), or from a file
/// (playlist_import.dart): pick the export file, choose the playlists in
/// it, see what matched, then make them on your server. Songs you don't have can be got (⬇).
class ImportPlaylistScreen extends ConsumerStatefulWidget {
  const ImportPlaylistScreen({super.key});
  @override
  ConsumerState<ImportPlaylistScreen> createState() => _ImportPlaylistScreenState();
}

class _Matched {
  _Matched(this.list);
  final ImportedPlaylist list;
  final answers = <int, Song?>{}; // for each entry the server was asked about (its place): the song, or null (not found)
  List<(ImportEntry, Song?)> get songs => [
    for (final (i, e) in list.entries.indexed)
      if (answers.containsKey(i)) (e, answers[i]),
  ];
  int get left => list.entries.length - answers.length; // not looked up yet
  bool chosen = true, made = false;
  String? id; // on the server already, while [toAdd] still has to join it
  List<String> toAdd = const [];
  late final name = TextEditingController(text: list.name);
  int get have => songs.where((x) => x.$2 != null && !x.$2!.isLookup).length;
  int get toGet => songs.where((x) => x.$2 != null && x.$2!.isLookup).length;
  List<ImportEntry> get missing => [for (final (e, s) in songs) if (s == null) e];
}

/// How many songs you don't have are asked for in one call.
const _getAtOnce = 40;

class _ImportPlaylistScreenState extends ConsumerState<ImportPlaylistScreen> {
  List<_Matched> _lists = const [];
  String? _problem, _lookupProblem;
  bool _matching = false, _making = false, _getMissing = true;
  int _done = 0, _total = 0;

  Future<void> _pick() async {
    final r = await FilePicker.pickFiles(
      dialogTitle: 'A playlist exported from another app',
      type: FileType.custom,
      allowedExtensions: ['csv', 'tsv', 'json', 'm3u', 'm3u8', 'txt'],
    );
    final f = r.firstOrNull;
    if (f == null) return;
    final List<ImportedPlaylist> lists;
    try {
      lists = parsePlaylistFile(f.name, utf8.decode(await f.readAsBytes(), allowMalformed: true));
    } catch (e) {
      if (mounted) setState(() => _problem = 'Couldn\'t read ${f.name}: $e');
      return;
    }
    if (!mounted) return;
    setState(() {
      _lookupProblem = null;
      _problem = lists.every((l) => l.entries.isEmpty) ? 'No songs found in ${f.name}' : null;
      _lists = [for (final l in lists) if (l.entries.isNotEmpty) _Matched(l)];
      if (_lists.length > 1) {
        for (final l in _lists) {
          l.chosen = false; // several (Spotify's data download): you pick
        }
      }
    });
  }

  Future<void> _match() async {
    final c = ref.read(clientProvider);
    if (c == null) return;
    final chosen = _lists.where((l) => l.chosen).toList();
    setState(() {
      _matching = true;
      _lookupProblem = null;
      _done = 0;
      _total = chosen.fold(0, (n, l) => n + l.left);
    });
    Object? failed;
    var inARow = 0; // songs that couldn't be asked about, one after another: the server is away
    for (final l in chosen) {
      for (final (i, e) in l.list.entries.indexed) {
        if (inARow == 2) break;
        if (l.answers.containsKey(i)) continue; // (asked before)
        for (var tries = 0; tries < 2; tries++) {
          if (tries > 0) await Future<void>.delayed(const Duration(seconds: 2));
          if (!mounted) return;
          try {
            l.answers[i] = await matchEntry(c, e);
            inARow = 0;
            break;
          } catch (x) {
            failed = x;
            if (tries == 1) inARow++;
          }
        }
        if (!mounted) return;
        setState(() => _done++);
      }
    }
    if (!mounted) return;
    setState(() {
      _matching = false;
      if (chosen.any((l) => l.left > 0)) _lookupProblem = 'Couldn\'t look up every song. ${friendlyError(failed ?? '')}';
    });
  }

  Future<void> _make() async {
    final c = ref.read(clientProvider);
    if (c == null) return;
    final container = ProviderScope.containerOf(context); // (you may have left the page by the end)
    setState(() => _making = true);
    try {
      for (final l in _lists.where((l) => l.chosen && l.songs.isNotEmpty).toList()) {
        if (l.id == null) {
          final ids = <String>[
            for (final (_, s) in l.songs)
              if (s != null && (!s.isLookup || _getMissing)) s.id,
          ];
          if (ids.isEmpty) continue;
          // the server looks each song to get up before it answers: many go a part at a time, so it's never too long
          final toGet = [for (final (_, s) in l.songs) if (s != null && s.isLookup && _getMissing) s.id];
          l.toAdd = toGet.length > _getAtOnce ? toGet : const [];
          final p = await c.createPlaylist(
            l.name.text.trim().isEmpty ? l.list.name : l.name.text.trim(),
            l.toAdd.isEmpty ? ids : ids.where((id) => !toGet.contains(id)).toList(),
          );
          l.id = p.id;
        }
        while (l.toAdd.isNotEmpty) {
          await c.updatePlaylist(l.id!, add: l.toAdd.take(_getAtOnce).toList());
          l.toAdd = l.toAdd.skip(_getAtOnce).toList();
        }
        l
          ..made = true
          ..chosen = false // should another one fail, trying again makes only that one
          ..id = null;
      }
      final made = _lists.where((l) => l.made).length;
      if (mounted) {
        toast(context, made == 1 ? 'Playlist made' : '$made playlists made');
        context.pop();
      }
    } catch (e) {
      if (mounted) toast(context, 'Couldn\'t make it: ${friendlyError(e)}');
    } finally {
      container.invalidate(playlistsProvider);
      if (mounted) setState(() => _making = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final matched = _lists.any((l) => l.chosen && l.songs.isNotEmpty) && !_matching;
    final left = _lists.any((l) => l.chosen && l.left > 0);
    return Scaffold(
      appBar: AppBar(title: const Text('Import a playlist')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          const LinkImportSection(), // a playlist's link, read by the server (nothing on a server that can't)
          Text('From a file', style: t.titleMedium),
          const SizedBox(height: 4),
          Text(
            'Another app\'s export: a CSV (Exportify, TuneMyMusic, Soundiiz…), Spotify\'s own "Download your data" '
            '(Playlist1.json, YourLibrary.json), an M3U playlist, or a text file with one "Artist - Title" a line.',
            style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          DesktopWidth(
            max: 280,
            child: OutlinedButton.icon(
              icon: const Icon(Icons.upload_file_rounded),
              label: Text(_lists.isEmpty ? 'Choose the file' : 'Choose another file'),
              onPressed: _matching || _making ? null : _pick,
            ),
          ),
          if (_problem != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(_problem!)),
          for (final l in _lists) ...[
            const SizedBox(height: 12),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: l.chosen,
              onChanged: _matching || _making ? null : (v) => setState(() => l.chosen = v ?? false),
              title: Text(l.list.name),
              subtitle: Text(l.made && !l.chosen
                  ? 'Made'
                  : l.songs.isEmpty
                  ? nSongs(l.list.entries.length)
                  : '${l.have} in your library · ${l.toGet} to get · ${l.missing.length} not found'
                      '${l.left == 0 ? '' : ' · ${l.left} not looked up yet'}'),
            ),
            if (l.chosen && l.songs.isNotEmpty) ...[
              TextField(controller: l.name, decoration: const InputDecoration(labelText: 'Name on your server')),
              if (l.missing.isNotEmpty)
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text('Not found (${l.missing.length})', style: t.bodyMedium),
                  children: [for (final e in l.missing) ListTile(dense: true, title: Text(e.title), subtitle: Text(e.artist))],
                ),
            ],
          ],
          if (_lists.isNotEmpty) ...[
            const SizedBox(height: 16),
            if (_matching)
              Column(
                children: [
                  LinearProgressIndicator(value: _total == 0 ? null : _done / _total),
                  const SizedBox(height: 6),
                  Text('Looking for each song on your server: $_done of $_total'),
                ],
              )
            else ...[
              if (_lookupProblem != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(_lookupProblem!, style: t.bodyMedium?.copyWith(color: cs.error)),
                ),
              if (!matched || left)
                FilledButton.icon(
                  icon: const Icon(Icons.search_rounded),
                  label: Text(matched ? 'Look up the rest' : 'Find them on my server'),
                  onPressed: left && !_making && ref.watch(repoProvider).online ? _match : null,
                ),
            ],
            if (matched) ...[
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _getMissing,
                onChanged: (v) => setState(() => _getMissing = v),
                title: const Text('Get the songs I don\'t have'),
                subtitle: const Text('Your server downloads them into your library, then they join the playlist'),
              ),
              FilledButton.icon(
                icon: _making
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.playlist_add_check_rounded),
                label: const Text('Make the playlists'),
                onPressed: _making ? null : _make,
              ),
            ],
          ],
        ],
      ),
    );
  }
}
