import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/appearance.dart';
import '../../core/platform.dart';
import '../../data/account.dart';
import '../../data/song_details.dart';
import '../../data/subsonic.dart';
import '../actions.dart';
import '../sheets.dart';
import '../widgets.dart';

/// "Fix details": a song's title, artist, album and the rest changed by hand, with suggested fixes and undo
/// ([FixDetailsScreen]), and the songs whose details look wrong, each with the fix your server would make
/// ([SongsToFixScreen]). For the server's admins, with Conductor 1.13 or later (`encore.tags`).

String _why(Object e) => e is SubsonicException && e.code == 50
    ? 'Only an admin of your server can change songs\' details'
    : friendlyError(e);

/// What's wrong with a song's details, in words: "No artist, junk in a name".
String detailProblemsText(List<String> kinds) {
  final words = [for (final k in kinds) detailProblemNames[k] ?? ''].where((w) => w.isNotEmpty).toList();
  if (words.isEmpty) return '';
  return [words.first, for (final w in words.skip(1)) '${w[0].toLowerCase()}${w.substring(1)}'].join(', ');
}

/// Opens the editor for one song.
Future<void> fixSongDetails(BuildContext context, String songId) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => FixDetailsScreen(songId)));

/// Settings › Server: the way in to the songs whose details look wrong, for an admin.
class SongsToFixTile extends ConsumerWidget {
  const SongsToFixTile({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(canFixDetailsProvider)) return const SizedBox.shrink();
    return ListTile(
      leading: const Icon(Icons.auto_fix_high_outlined),
      title: const Text('Songs to fix'),
      subtitle: const Text('Songs whose title, artist or album looks wrong, with a suggested fix'),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: () => context.push('/fix'),
    );
  }
}

/// The songs whose details look wrong: fix one as suggested, edit it, or leave it as it is.
class SongsToFixScreen extends ConsumerStatefulWidget {
  const SongsToFixScreen({super.key});
  @override
  ConsumerState<SongsToFixScreen> createState() => _SongsToFixScreenState();
}

class _SongsToFixScreenState extends ConsumerState<SongsToFixScreen> {
  String? _kind;
  bool _ignored = false;
  int _count = 50;
  final _busy = <String>{};

  ProblemFilter get _filter => (kind: _kind, ignored: _ignored, count: _count);

  void _show({String? kind, bool ignored = false}) => setState(() {
    _kind = kind;
    _ignored = ignored;
    _count = 50;
  });

  Future<void> _fix(ProblemSong s) async {
    final c = ref.read(clientProvider);
    if (c == null || _busy.contains(s.id)) return;
    setState(() => _busy.add(s.id));
    try {
      final d = await c.setSongDetails(s.id, s.fix);
      ref.read(detailsChangedProvider.notifier).changed();
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 6),
            persist: MediaQuery.accessibleNavigationOf(context), // (a screen reader takes longer to get there)
            content: Text(d.note.isNotEmpty ? d.note : 'Fixed "${d.title}"'),
            action: SnackBarAction(label: 'Undo', onPressed: () => _undo(s.id)),
          ),
        );
    } catch (e) {
      if (mounted) toast(context, 'Couldn\'t fix it: ${_why(e)}');
    } finally {
      if (mounted) setState(() => _busy.remove(s.id));
    }
  }

  Future<void> _undo(String id) async {
    final c = ref.read(clientProvider);
    if (c == null) return;
    try {
      await c.undoSongDetails(id);
      ref.read(detailsChangedProvider.notifier).changed();
      if (mounted) toast(context, 'Changed back');
    } catch (e) {
      if (mounted) toast(context, 'Couldn\'t change it back: ${_why(e)}');
    }
  }

  Future<void> _leave(ProblemSong s, {required bool ignore}) async {
    final c = ref.read(clientProvider);
    if (c == null) return;
    try {
      await c.ignoreDetailProblems([s.id], ignore: ignore);
      ref.invalidate(detailProblemsProvider);
      if (mounted) toast(context, ignore ? '"${s.title}" is left as it is' : '"${s.title}" is back on the list');
    } catch (e) {
      if (mounted) toast(context, _why(e));
    }
  }

  Future<void> _edit(ProblemSong s) async {
    await fixSongDetails(context, s.id);
    ref.invalidate(detailProblemsProvider);
  }

  void _menu(ProblemSong s) => showAppSheet(
    context: context,
    menu: true,
    showDragHandle: true,
    useRootNavigator: true,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            title: Text(s.title.isEmpty ? s.path : s.title, style: Theme.of(ctx).textTheme.titleMedium),
            subtitle: Text([if (s.artist.isNotEmpty) s.artist, s.path].join(' · ')),
          ),
          if (s.fix.isNotEmpty && !_ignored)
            MenuTile(
              leading: const Icon(Icons.auto_fix_high_outlined),
              title: const Text('Fix it as suggested'),
              subtitle: Text(detailChangesText(s.tags, s.fix, was: false)),
              onTap: () {
                Navigator.pop(ctx);
                _fix(s);
              },
            ),
          MenuTile(
            leading: const Icon(Icons.edit_outlined),
            title: const Text('Edit details'),
            subtitle: const Text('Change them by hand, or see more suggestions'),
            onTap: () {
              Navigator.pop(ctx);
              _edit(s);
            },
          ),
          MenuTile(
            leading: Icon(_ignored ? Icons.undo_rounded : Icons.check_rounded),
            title: Text(_ignored ? 'Look at it again' : 'It\'s fine as it is'),
            subtitle: Text(_ignored ? 'Put it back on the list' : 'Take it off this list'),
            onTap: () {
              Navigator.pop(ctx);
              _leave(s, ignore: !_ignored);
            },
          ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    ref.listen(detailsChangedProvider, (_, _) => ref.invalidate(detailProblemsProvider));
    final list = ref.watch(detailProblemsProvider(_filter));
    return Scaffold(
      appBar: AppBar(
        title: const Text('Songs to fix'),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () => ref.invalidate(detailProblemsProvider),
          ),
        ],
      ),
      body: AsyncView(
        list,
        (ProblemList l) => LayoutBuilder(
          builder: (context, box) {
            // a wide window: a readable column, not rows across the whole of it
            final side = box.maxWidth > 900 ? (box.maxWidth - 900) / 2 : 0.0;
            final all = l.counts.values.any((n) => n > 0);
            return ListView(
              padding: EdgeInsets.fromLTRB(side, 0, side, 96),
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
                  child: Text(
                    'Songs whose title, artist or album looks wrong. A fix is written into the song\'s file on your '
                    'server, so every app sees it, and it can be undone.',
                  ),
                ),
                if (all || l.ignored > 0 || _ignored) _Kinds(l, kind: _kind, ignored: _ignored, onShow: _show),
                if (l.songs.isEmpty)
                  EmptyState(
                    _ignored ? Icons.inbox_outlined : Icons.verified_outlined,
                    _ignored ? 'Nothing was left as it is' : 'Nothing looks wrong',
                    hint: _ignored
                        ? null
                        : 'To change a song anyway, open its menu and choose "Fix details".',
                  ),
                for (final s in l.songs)
                  _ProblemTile(
                    s,
                    busy: _busy.contains(s.id),
                    canFix: !_ignored && s.fix.isNotEmpty,
                    onFix: () => _fix(s),
                    onEdit: () => _edit(s),
                    onMenu: () => _menu(s),
                  ),
                if (l.total > l.songs.length)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    child: OutlinedButton(
                      onPressed: () => setState(() => _count += 50),
                      child: Text('Show more (${l.total - l.songs.length} left)'),
                    ),
                  ),
              ],
            );
          },
        ),
        onRetry: () => ref.invalidate(detailProblemsProvider),
        error: (e) => EmptyState(Icons.error_outline_rounded, 'Couldn\'t ask your server', hint: _why(e), scrolls: true),
      ),
    );
  }
}

/// Which songs to list: everything, one kind of problem, or the ones left as they are. One row that says what's
/// shown; the choices are in its menu.
class _Kinds extends StatelessWidget {
  const _Kinds(this.l, {required this.kind, required this.ignored, required this.onShow});
  final ProblemList l;
  final String? kind;
  final bool ignored;
  final void Function({String? kind, bool ignored}) onShow;

  @override
  Widget build(BuildContext context) {
    final kinds = [
      for (final k in detailProblemNames.keys)
        if ((l.counts[k] ?? 0) > 0) k,
    ];
    final showing = ignored
        ? 'Left as they are'
        : kind == null
        ? 'Everything that looks wrong'
        : detailProblemNames[kind] ?? kind!;
    void choose() => showAppSheet(
      context: context,
      menu: true,
      showDragHandle: true,
      useRootNavigator: true,
      isScrollControlled: true,
      builder: (ctx) {
        Widget row(String text, bool chosen, VoidCallback show) => ListTile(
          title: Text(text),
          trailing: chosen ? const Icon(Icons.check_rounded) : null,
          onTap: () {
            Navigator.pop(ctx);
            show();
          },
        );
        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              row('Everything that looks wrong', kind == null && !ignored, () => onShow()),
              for (final k in kinds)
                row('${detailProblemNames[k]} (${l.counts[k]})', kind == k && !ignored, () => onShow(kind: k)),
              if (l.ignored > 0 || ignored)
                row('Left as they are (${l.ignored})', ignored, () => onShow(ignored: true)),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      leading: const Icon(Icons.filter_list_rounded),
      title: Text(showing),
      subtitle: Text(nSongs(l.total)),
      trailing: const Icon(Icons.expand_more_rounded),
      onTap: choose,
    );
  }
}

class _ProblemTile extends StatelessWidget {
  const _ProblemTile(
    this.s, {
    required this.busy,
    required this.canFix,
    required this.onFix,
    required this.onEdit,
    required this.onMenu,
  });
  final ProblemSong s;
  final bool busy, canFix;
  final VoidCallback onFix, onEdit, onMenu;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final title = s.title.isEmpty ? s.path.split('/').last : s.title;
    final wrong = detailProblemsText(s.problems);
    final fix = detailChangesText(s.tags, s.fix, was: false); // (what it is now is the row itself)
    return Semantics(
      label: [
        title,
        if (s.artist.isNotEmpty) s.artist,
        wrong,
        if (fix.isNotEmpty) 'suggested: $fix',
        'double tap to edit',
      ].join(', '),
      button: true,
      excludeSemantics: true,
      customSemanticsActions: {
        if (canFix) const CustomSemanticsAction(label: 'Fix it as suggested'): onFix,
        const CustomSemanticsAction(label: 'More'): onMenu,
      },
      child: ListTile(
        contentPadding: const EdgeInsets.only(left: 16, right: 4),
        leading: Cover(s.coverArt, size: 48, radius: 8, icon: Icons.music_note_outlined, artist: s.artist),
        title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              [if (s.artist.isNotEmpty) s.artist, wrong].where((x) => x.isNotEmpty).join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            if (fix.isNotEmpty)
              Text(
                'Suggested: $fix',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: t.bodySmall?.copyWith(color: cs.primary),
              ),
          ],
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 12),
                child: SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)),
              )
            else if (canFix)
              FilledButton.tonal(onPressed: onFix, child: const Text('Fix')),
            IconButton(tooltip: 'More', icon: const Icon(Icons.more_horiz_rounded), onPressed: onMenu),
          ],
        ),
        onTap: onEdit,
        onLongPress: onMenu,
      ),
    );
  }
}

/// One song's details: change them by hand or take a suggestion, save, and undo.
class FixDetailsScreen extends ConsumerStatefulWidget {
  const FixDetailsScreen(this.songId, {super.key});
  final String songId;
  @override
  ConsumerState<FixDetailsScreen> createState() => _FixDetailsScreenState();
}

class _FixDetailsScreenState extends ConsumerState<FixDetailsScreen> {
  final _fields = {for (final k in detailFields) k: TextEditingController()};
  final _query = TextEditingController();
  SongDetails? _d;
  DetailSuggestions? _suggested;
  Object? _error, _suggestError;
  bool _whole = false, _saving = false, _looking = false;
  final _filled = <String, (String, String)>{}; // what the last suggestion filled in, and what was there before
  int _asked = 0; // the newest request for suggestions: an older answer is dropped

  @override
  void initState() {
    super.initState();
    for (final c in _fields.values) {
      c.addListener(_typed);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    for (final c in _fields.values) {
      c.dispose();
    }
    _query.dispose();
    super.dispose();
  }

  void _typed() {
    if (mounted) setState(() {}); // Save is offered once something differs
  }

  void _take(SongDetails d) {
    _d = d;
    _filled.clear();
    for (final k in detailFields) {
      _fields[k]!.text = d.tags[k] ?? '';
    }
    if (d.albumSongs < 2) _whole = false;
  }

  /// What the fields would change (a detail emptied is taken out).
  Map<String, String> get _changes {
    final d = _d;
    if (d == null) return const {};
    return {
      for (final k in detailFields)
        if (_fields[k]!.text.trim() != (d.tags[k] ?? '')) k: _fields[k]!.text.trim(),
      // the whole album: its details as they stand here, changed or not
      if (_whole)
        for (final k in albumDetails)
          if (_fields[k]!.text.trim().isNotEmpty) k: _fields[k]!.text.trim(),
    };
  }

  Future<void> _load() async {
    final c = ref.read(clientProvider);
    if (c == null) return;
    setState(() => _error = null);
    try {
      final d = await c.songDetails(widget.songId);
      if (!mounted) return;
      setState(() => _take(d));
      await _suggest();
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  Future<void> _suggest({String? query}) async {
    final c = ref.read(clientProvider);
    if (c == null) return;
    final mine = ++_asked;
    setState(() {
      _looking = true;
      _suggestError = null;
    });
    try {
      final s = await c.detailSuggestions(widget.songId, query: query);
      if (mounted && mine == _asked) setState(() => _suggested = s);
    } catch (e) {
      if (mounted && mine == _asked) setState(() => _suggestError = e);
    } finally {
      if (mounted && mine == _asked) setState(() => _looking = false);
    }
  }

  void _use(DetailSuggestion s) {
    // what another suggestion filled in goes back first, unless you typed over it
    for (final MapEntry(key: k, value: (filled, before)) in _filled.entries) {
      if (_fields[k]!.text == filled) _fields[k]!.text = before;
    }
    _filled.clear();
    for (final e in s.fix.entries) {
      if (_fields[e.key] case final c?) _filled[e.key] = (e.value, c.text);
      _fields[e.key]?.text = e.value;
    }
    toast(context, 'Filled in. Save to keep it.');
  }

  Future<void> _save() async {
    final c = ref.read(clientProvider);
    final changes = _changes;
    if (c == null || _saving || changes.isEmpty) return;
    setState(() => _saving = true);
    try {
      final d = await c.setSongDetails(widget.songId, changes, wholeAlbum: _whole);
      ref.read(detailsChangedProvider.notifier).changed();
      if (!mounted) return;
      setState(() {
        _take(d);
        _whole = false;
      });
      toast(context, d.note.isNotEmpty ? d.note : d.changed > 1 ? 'Saved on ${nSongs(d.changed)}' : 'Saved');
      await _suggest();
    } catch (e) {
      if (mounted) toast(context, 'Couldn\'t save: ${_why(e)}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _undo() async {
    final c = ref.read(clientProvider);
    final d = _d;
    if (c == null || d == null || _saving) return;
    final back = detailChangesText(d.tags, d.before);
    if (!await confirm(
      context,
      'Undo what was changed?',
      back.isEmpty ? 'The song\'s details go back to what its file said before.' : 'Back to: $back.',
      ok: 'Undo',
    )) {
      return;
    }
    setState(() => _saving = true);
    try {
      final now = await c.undoSongDetails(widget.songId);
      ref.read(detailsChangedProvider.notifier).changed();
      if (!mounted) return;
      setState(() => _take(now));
      toast(context, 'Changed back');
      await _suggest();
    } catch (e) {
      if (mounted) toast(context, 'Couldn\'t change it back: ${_why(e)}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _field(String k) => TextField(
    controller: _fields[k],
    enabled: _d?.canEdit ?? false,
    decoration: InputDecoration(labelText: detailNames[k]),
    keyboardType: detailNumbers.contains(k) ? TextInputType.number : TextInputType.text,
    inputFormatters: detailNumbers.contains(k) ? [FilteringTextInputFormatter.digitsOnly] : null,
    textCapitalization: detailNumbers.contains(k) ? TextCapitalization.none : TextCapitalization.words,
    textInputAction: TextInputAction.next,
  );

  @override
  Widget build(BuildContext context) {
    final d = _d;
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final Widget body;
    if (_error != null) {
      body = EmptyState(
        Icons.error_outline_rounded,
        'Couldn\'t open this song\'s details',
        hint: _why(_error!),
        action: TextButton(onPressed: _load, child: const Text('Try again')),
        scrolls: true,
      );
    } else if (d == null) {
      body = const Center(child: CircularProgressIndicator());
    } else {
      final wrong = detailProblemsText(d.problems);
      final changes = _changes;
      body = LayoutBuilder(
        builder: (context, box) {
          final side = box.maxWidth > 720 ? (box.maxWidth - 720) / 2 : 0.0;
          return ListView(
            padding: EdgeInsets.fromLTRB(side + 16, 12, side + 16, 96),
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Cover(d.coverArt, size: 64, radius: 8, icon: Icons.music_note_outlined, artist: d.artist),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${d.library.isEmpty ? '' : '${d.library}: '}${d.path}',
                          style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                        ),
                        if (wrong.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(wrong, style: t.bodyMedium?.copyWith(color: cs.error)),
                          ),
                        if (d.edited)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              d.inFile
                                  ? 'Changed here before.'
                                  : 'Changed here before. The file couldn\'t be written, so your server keeps the change.',
                              style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              if (!d.canEdit)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    'This song\'s music folder isn\'t connected to your server now, so it can\'t be changed.',
                    style: t.bodyMedium?.copyWith(color: cs.error),
                  ),
                ),
              const SizedBox(height: 16),
              _field('title'),
              const SizedBox(height: 12),
              _field('artist'),
              const SizedBox(height: 12),
              _field('album'),
              const SizedBox(height: 12),
              _field('albumArtist'),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(child: _field('track')),
                  const SizedBox(width: 12),
                  Expanded(child: _field('disc')),
                  const SizedBox(width: 12),
                  Expanded(child: _field('year')),
                ],
              ),
              const SizedBox(height: 12),
              _field('genre'),
              if (d.albumSongs > 1)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _whole,
                  onChanged: d.canEdit ? (v) => setState(() => _whole = v) : null,
                  title: const Text('The whole album'),
                  subtitle: Text('Use this album, album artist, year and genre for all ${d.albumSongs} of its songs'),
                ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton(
                    onPressed: changes.isEmpty || _saving || !d.canEdit ? null : _save,
                    child: Text(_saving ? 'Saving…' : 'Save'),
                  ),
                  if (d.canUndo) TextButton(onPressed: _saving ? null : _undo, child: const Text('Undo what was changed')),
                ],
              ),
              if (changes.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'Changes: ${detailChangesText(d.tags, changes)}',
                    style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              const SizedBox(height: 20),
              Text('Suggested fixes', style: t.titleMedium),
              const SizedBox(height: 4),
              Text(
                '$tapWord one to fill it in, then save. Not the right song? Look it up by other words.',
                style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _query,
                      decoration: const InputDecoration(labelText: 'Look it up by artist and title'),
                      textInputAction: TextInputAction.search,
                      onSubmitted: (v) => _suggest(query: v.trim().isEmpty ? null : v.trim()),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Look up',
                    icon: const Icon(Icons.search_rounded),
                    onPressed: _looking ? null : () => _suggest(query: _query.text.trim().isEmpty ? null : _query.text.trim()),
                  ),
                ],
              ),
              if (_looking) const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator()),
              if (_suggestError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text('Couldn\'t get suggestions: ${_why(_suggestError!)}', style: TextStyle(color: cs.error)),
                ),
              if (!_looking && _suggestError == null && (_suggested?.suggestions.isEmpty ?? false))
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    'No suggestions: nothing found that differs from what the song says now.',
                    style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              for (final s in _suggested?.suggestions ?? const <DetailSuggestion>[])
                _SuggestionTile(s, now: d.tags, onTap: d.canEdit ? () => _use(s) : null),
              if (_suggested != null && !_suggested!.online)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'Your server doesn\'t look songs up online (tags_online is off), so these are only what it can '
                    'tell by itself.',
                    style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
            ],
          );
        },
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(d == null || d.title.isEmpty ? 'Fix details' : 'Fix details: ${d.title}')),
      body: body,
    );
  }
}

class _SuggestionTile extends StatelessWidget {
  const _SuggestionTile(this.s, {required this.now, this.onTap});
  final DetailSuggestion s;
  final Map<String, String> now;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final changes = detailChanges(now, s.fix);
    final sure = '${s.confidence}% sure';
    return Semantics(
      label: [s.name, sure, detailChangesText(now, s.fix), 'double tap to fill it in'].join(', '),
      button: true,
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Material(
          color: cs.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(AppLook.of(context).r(12)),
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            leading: Icon(
              s.confidence >= 85 ? Icons.verified_outlined : Icons.lightbulb_outline_rounded,
              color: s.confidence >= 85 ? cs.primary : cs.onSurfaceVariant,
            ),
            title: Text('${s.name} · $sure'),
            subtitle: Text(
              [for (final (name, was, becomes) in changes) '$name: ${becomes.isEmpty ? 'nothing' : becomes}${was.isEmpty ? '' : '  (was $was)'}'].join('\n'),
            ),
            isThreeLine: changes.length > 1,
            onTap: onTap,
          ),
        ),
      ),
    );
  }
}
