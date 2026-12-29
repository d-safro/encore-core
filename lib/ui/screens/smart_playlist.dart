import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/account.dart';
import '../actions.dart';
import '../state.dart';
import '../sheets.dart';

/// Smart playlists are Navidrome's own: it keeps them filled from the rules, for every app.
enum _Kind { text, number, bool, date }

const _fields = <String, (String, _Kind)>{
  'title': ('Title', _Kind.text),
  'artist': ('Artist', _Kind.text),
  'albumartist': ('Album artist', _Kind.text),
  'album': ('Album', _Kind.text),
  'genre': ('Genre', _Kind.text),
  'year': ('Year', _Kind.number),
  'rating': ('Stars', _Kind.number),
  'loved': ('Hearted', _Kind.bool),
  'playcount': ('Times played', _Kind.number),
  'lastplayed': ('Last played', _Kind.date),
  'dateadded': ('Added', _Kind.date),
  'dateloved': ('Hearted on', _Kind.date),
  'duration': ('Length (seconds)', _Kind.number),
  'bitrate': ('Bitrate (kbps)', _Kind.number),
  'filetype': ('File type', _Kind.text),
  'compilation': ('Compilation', _Kind.bool),
};

const _ops = <_Kind, Map<String, String>>{
  _Kind.text: {'contains': 'contains', 'notContains': "doesn't contain", 'is': 'is', 'isNot': "isn't", 'startsWith': 'starts with'},
  _Kind.number: {'is': 'is', 'isNot': "isn't", 'gt': 'more than', 'lt': 'less than', 'inTheRange': 'between'},
  _Kind.bool: {'is': 'is'},
  _Kind.date: {'inTheLast': 'in the last (days)', 'notInTheLast': 'not in the last (days)', 'after': 'after', 'before': 'before'},
};

const _sorts = <String, String>{
  'random': 'Shuffled',
  'playcount': 'Most played',
  'lastplayed': 'Last played',
  'dateadded': 'Recently added',
  'rating': 'Stars',
  'title': 'Title',
  'artist': 'Artist',
  'album': 'Album',
  'year': 'Year',
};

/// Ready-made smart playlists: (name, what it is, rules).
final smartPresets = <(String, String, Map<String, dynamic>)>[
  (
    'Forgotten favourites',
    "Hearted, but not played in 6 months",
    {
      'all': [
        {'is': {'loved': true}},
        {'notInTheLast': {'lastplayed': 180}},
      ],
      'sort': 'random',
      'limit': 100,
    },
  ),
  (
    'Added this month',
    'Everything new in the last 30 days',
    {
      'all': [
        {'inTheLast': {'dateadded': 30}},
      ],
      'sort': 'dateadded',
      'order': 'desc',
    },
  ),
  (
    'Four stars and up',
    'Songs you rated 4 or 5',
    {
      'all': [
        {'gt': {'rating': 3}},
      ],
      'sort': 'rating',
      'order': 'desc',
    },
  ),
  (
    'On repeat',
    'Your most played of the last month',
    {
      'all': [
        {'inTheLast': {'lastplayed': 30}},
        {'gt': {'playcount': 2}},
      ],
      'sort': 'playcount',
      'order': 'desc',
      'limit': 50,
    },
  ),
  (
    'Most played ever',
    'Your top 100',
    {
      'all': [
        {'gt': {'playcount': 0}},
      ],
      'sort': 'playcount',
      'order': 'desc',
      'limit': 100,
    },
  ),
  (
    'Never played',
    "In your library, but you've never played it",
    {
      'all': [
        {'is': {'playcount': 0}},
      ],
      'sort': 'random',
      'limit': 200,
    },
  ),
];

/// A new, empty playlist: its name first (with Create), then its page opens at once, where a big Add songs waits.
/// [name]: already chosen (the desktop's sidebar), so nothing is asked.
Future<String?> createPlaylistAndOpen(BuildContext context, WidgetRef ref, {String? name}) async {
  final c = ref.read(clientProvider);
  if (c == null) return null;
  name ??= await askPlaylistName(context);
  if (name == null || name.isEmpty || !context.mounted) return null;
  try {
    var id = (await c.createPlaylist(name, const [])).id;
    if (id.isEmpty) {
      // an older server says only "ok": the newest playlist of that name is the one just made
      final lists = await c.playlists();
      final same = lists.where((p) => p.name == name).toList()
        ..sort((a, b) => (b.changed ?? DateTime(0)).compareTo(a.changed ?? DateTime(0)));
      id = same.firstOrNull?.id ?? '';
    }
    ref.invalidate(playlistsProvider);
    if (id.isNotEmpty && context.mounted) context.push('/playlist/$id');
    return id.isEmpty ? null : id;
  } catch (e) {
    if (context.mounted) toast(context, "Couldn't create the playlist: $e");
    return null;
  }
}

/// The name for a new playlist: a box and Create (Enter creates too).
Future<String?> askPlaylistName(BuildContext context) {
  final ctl = TextEditingController();
  return showDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) {
        void create() {
          if (ctl.text.trim().isNotEmpty) Navigator.pop(ctx, ctl.text.trim());
        }

        return AlertDialog(
          title: const Text('New playlist'),
          content: TextField(
            controller: ctl,
            autofocus: true,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(labelText: 'Name', hintText: 'My playlist'),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => create(),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(onPressed: ctl.text.trim().isEmpty ? null : create, child: const Text('Create')),
          ],
        );
      },
    ),
  );
}

/// "New playlist": an ordinary one, a smart one from a preset, or your own rules.
Future<void> showNewPlaylistSheet(BuildContext context, WidgetRef ref) async {
  final pick = await showAppSheet<Object>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    menu: true, // desktop: drops down from the New playlist button (a dialog floated over the tabs)
    builder: (ctx) => SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              leading: const Icon(Icons.playlist_add_rounded),
              title: const Text('Playlist'),
              subtitle: const Text('You choose the songs'),
              onTap: () => Navigator.pop(ctx, 'plain'),
            ),
            ListTile(
              leading: const Icon(Icons.auto_awesome_motion_rounded),
              title: const Text('Smart playlist'),
              subtitle: const Text('Fills itself by your rules, always up to date'),
              onTap: () => Navigator.pop(ctx, 'smart'),
            ),
            ListTile(
              leading: const Icon(Icons.upload_file_rounded),
              title: const Text('Import from another app'),
              subtitle: const Text('A playlist exported from Spotify, Apple Music, YouTube… (CSV, JSON, M3U, text)'),
              onTap: () => Navigator.pop(ctx, 'import'),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Text('Or start from one of these'),
            ),
            for (final p in smartPresets)
              ListTile(
                leading: const Icon(Icons.bolt_rounded),
                title: Text(p.$1),
                subtitle: Text(p.$2),
                onTap: () => Navigator.pop(ctx, p),
              ),
          ],
        ),
      ),
    ),
  );
  if (pick == null || !context.mounted) return;
  if (pick == 'plain') {
    await createPlaylistAndOpen(context, ref);
  } else if (pick == 'import') {
    context.push('/import');
  } else if (pick == 'smart') {
    await Navigator.of(context, rootNavigator: true)
        .push(MaterialPageRoute(builder: (_) => const SmartPlaylistScreen()));
  } else if (pick is (String, String, Map<String, dynamic>)) {
    try {
      final id = await ref.read(clientProvider)!.createSmartPlaylist(pick.$1, pick.$3, comment: pick.$2);
      ref.invalidate(playlistsProvider);
      if (context.mounted) context.push('/playlist/$id');
    } catch (e) {
      if (context.mounted) toast(context, "Couldn't create it: $e");
    }
  }
}

class _Rule {
  _Rule(this.field, this.op, this.value) : _was = null, _shown = '';

  /// A saved rule: sent back exactly as it came unless it's changed here.
  _Rule.saved(this.field, this.op, this.value, Map<String, dynamic> this._was) : _shown = '$field $op $value';
  String field, op, value;
  final Map<String, dynamic>? _was;
  final String _shown;
  Map<String, dynamic>? get untouched => '$field $op $value' == _shown ? _was : null;
}

/// Make or change a smart playlist's rules. Changing one: closes with the rules as saved.
class SmartPlaylistScreen extends ConsumerStatefulWidget {
  const SmartPlaylistScreen({super.key, this.id, this.name = '', this.rules});
  final String? id;
  final String name;
  final Map<String, dynamic>? rules;
  @override
  ConsumerState<SmartPlaylistScreen> createState() => _SmartPlaylistScreenState();
}

class _SmartPlaylistScreenState extends ConsumerState<SmartPlaylistScreen> {
  late final _name = TextEditingController(text: widget.name);
  late final _limit = TextEditingController();
  bool _any = false;
  String _sort = 'random';
  String _setElsewhere = 'random'; // the saved order, which may be one the menu lacks: it's offered as well
  bool _desc = false;
  final _rules = <_Rule>[];
  final _kept = <Object?>[]; // rules this screen can't show (groups): kept as they are
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final r = widget.rules;
    if (r == null) {
      _rules.add(_Rule('loved', 'is', 'true'));
      return;
    }
    final all = r['all'] as List? ?? const [], any = r['any'] as List? ?? const [];
    _any = all.isEmpty && r.containsKey('any');
    for (final x in _any ? any : all) {
      final rule = x is Map && x.length == 1 ? _read(x.cast<String, dynamic>()) : null;
      rule == null ? _kept.add(x) : _rules.add(rule);
    }
    // both an "all" and an "any" list: the same thing as "all", with "any" as one more rule
    if (all.isNotEmpty && any.isNotEmpty) _kept.add({'any': any});
    final sort = '${r['sort'] ?? ''}';
    _sort = _setElsewhere = _sorts.containsKey(sort.toLowerCase()) ? sort.toLowerCase() : sort;
    _desc = r['order'] == 'desc';
    if (r['limit'] case final num n when n > 0) _limit.text = '${n.toInt()}';
  }

  /// A saved rule as a row of this screen; null when its menus and box can't say it.
  static _Rule? _read(Map<String, dynamic> m) {
    final op = m.keys.first;
    final inner = m[op];
    if (inner is! Map || inner.length != 1) return null;
    final field = '${inner.keys.first}', v = inner.values.first;
    if (!(_ops[_fields[field]?.$2]?.containsKey(op) ?? false) || (v is List) != (op == 'inTheRange')) return null;
    return _Rule.saved(field, op, v is List ? v.join('-') : '$v', m);
  }

  @override
  void dispose() {
    _name.dispose();
    _limit.dispose();
    super.dispose();
  }

  Object _typed(_Rule r) {
    final kind = _fields[r.field]!.$2;
    final v = r.value.trim();
    if (kind == _Kind.bool) return v == 'true';
    if (r.op == 'inTheRange') {
      final parts = v.split(RegExp(r'\s*[-–,]\s*')).map(num.tryParse).whereType<num>().toList();
      return parts.length == 2 ? parts : [0, num.tryParse(v) ?? 0];
    }
    if (kind == _Kind.number || r.op == 'inTheLast' || r.op == 'notInTheLast') return num.tryParse(v) ?? 0;
    return v;
  }

  Map<String, dynamic> _json() => {
    // what this screen doesn't know is sent back as it was
    for (final e in (widget.rules ?? const <String, dynamic>{}).entries)
      if (!const {'all', 'any', 'sort', 'order', 'limit'}.contains(e.key)) e.key: e.value,
    _any ? 'any' : 'all': [
      for (final r in _rules)
        r.untouched ??
            {
              r.op: {r.field: _typed(r)},
            },
      ..._kept,
    ],
    if (_sort.isNotEmpty) 'sort': _sort,
    if (!_plainSort)
      'order': ?widget.rules?['order']
    else if (_sort != 'random')
      'order': _desc ? 'desc' : 'asc',
    if ((int.tryParse(_limit.text) ?? 0) > 0) 'limit': int.parse(_limit.text),
  };

  /// The order is one name, not several or none (set in another app).
  bool get _plainSort => _sorts.containsKey(_sort) || _fields.containsKey(_sort.toLowerCase());

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) return toast(context, 'Give it a name');
    if (_rules.isEmpty && _kept.isEmpty) return toast(context, 'Add at least one rule');
    final c = ref.read(clientProvider);
    if (c == null) return;
    setState(() => _saving = true);
    try {
      if (widget.id == null) {
        final id = await c.createSmartPlaylist(name, _json());
        ref.invalidate(playlistsProvider);
        if (!mounted) return;
        Navigator.pop(context);
        context.push('/playlist/$id');
      } else {
        final rules = _json();
        await c.updateSmartPlaylist(widget.id!, name, rules);
        ref.invalidate(playlistsProvider);
        ref.invalidate(playlistProvider(widget.id!));
        if (mounted) Navigator.pop(context, rules);
      }
    } catch (e) {
      if (mounted) toast(context, "Couldn't save: $e");
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _ruleRow(_Rule r) {
    final kind = _fields[r.field]!.$2;
    final ops = _ops[kind]!;
    return Card(
      key: ObjectKey(r), // its box keeps its own text when a rule above is taken out
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 4, 8),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: DropdownButton<String>(
                    value: r.field,
                    isExpanded: true,
                    underline: const SizedBox.shrink(),
                    items: [for (final e in _fields.entries) DropdownMenuItem(value: e.key, child: Text(e.value.$1))],
                    onChanged: (f) => setState(() {
                      final k = _fields[f]!.$2;
                      r.field = f!;
                      if (!_ops[k]!.containsKey(r.op)) r.op = _ops[k]!.keys.first;
                      if (k == _Kind.bool) r.value = 'true';
                    }),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: DropdownButton<String>(
                    value: r.op,
                    isExpanded: true,
                    underline: const SizedBox.shrink(),
                    items: [for (final e in ops.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                    onChanged: (o) => setState(() => r.op = o!),
                  ),
                ),
                IconButton(
                  tooltip: 'Remove',
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => setState(() => _rules.remove(r)),
                ),
              ],
            ),
            if (kind == _Kind.bool)
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'true', label: Text('Yes')),
                  ButtonSegment(value: 'false', label: Text('No')),
                ],
                selected: {r.value == 'false' ? 'false' : 'true'},
                onSelectionChanged: (v) => setState(() => r.value = v.first),
              )
            else
              TextFormField(
                initialValue: r.value,
                keyboardType: kind == _Kind.text || r.op == 'after' || r.op == 'before'
                    ? TextInputType.text
                    : TextInputType.number,
                decoration: InputDecoration(
                  isDense: true,
                  hintText: switch (r.op) {
                    'inTheRange' => 'e.g. 1970-1979',
                    'after' || 'before' => 'a date, e.g. 2024-01-31',
                    'inTheLast' || 'notInTheLast' => 'days, e.g. 30',
                    _ => kind == _Kind.number ? 'a number' : 'text',
                  },
                ),
                onChanged: (v) => r.value = v,
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.id == null ? 'New smart playlist' : 'Smart playlist'),
        actions: [
          TextButton(onPressed: _saving ? null : _save, child: Text(_saving ? 'Saving…' : 'Save')),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 48),
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: TextField(controller: _name, decoration: const InputDecoration(labelText: 'Name')),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('Match all rules')),
                ButtonSegment(value: true, label: Text('Match any')),
              ],
              selected: {_any},
              onSelectionChanged: (v) => setState(() => _any = v.first),
            ),
          ),
          for (final r in _rules) _ruleRow(r),
          if (_kept.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('${_kept.length} more advanced rule(s) set elsewhere are kept as they are.'),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                icon: const Icon(Icons.add),
                label: const Text('Add a rule'),
                onPressed: () => setState(() => _rules.add(_Rule('artist', 'contains', ''))),
              ),
            ),
          ),
          const Divider(height: 32),
          ListTile(
            title: const Text('Order'),
            trailing: DropdownButton<String>(
              value: _sort,
              underline: const SizedBox.shrink(),
              items: [
                for (final e in _sorts.entries) DropdownMenuItem(value: e.key, child: Text(e.value)),
                if (!_sorts.containsKey(_setElsewhere))
                  DropdownMenuItem(
                    value: _setElsewhere,
                    child: Text(_fields[_setElsewhere.toLowerCase()]?.$1 ?? 'As set in another app'),
                  ),
              ],
              onChanged: (v) => setState(() => _sort = v!),
            ),
          ),
          if (_sort != 'random' && _plainSort)
            SwitchListTile(
              title: const Text('Highest / newest first'),
              value: _desc,
              onChanged: (v) => setState(() => _desc = v),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: TextField(
              controller: _limit,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: 'At most this many songs (empty: no limit)'),
            ),
          ),
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text(
              'Your server keeps this playlist up to date by itself, and it shows in your other apps too. '
              'Songs can\'t be added to it by hand.',
            ),
          ),
        ],
      ),
    );
  }
}
