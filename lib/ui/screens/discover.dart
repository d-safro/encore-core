import '../../core/platform.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/ai.dart';
import '../../data/models.dart';
import '../../playback/handler.dart';
import '../actions.dart';
import '../sheets.dart';
import '../widgets.dart';
import 'radio.dart';

/// Songs in your library you've never played, that match your taste.
final _newToYouProvider = FutureProvider.autoDispose<List<Song>>((ref) async {
  final ai = ref.watch(aiProvider);
  if (ai == null) return const <Song>[];
  try {
    return (await ai.forYou(n: 200)).where((s) => (s.playCount ?? 0) == 0).take(40).toList();
  } catch (_) {
    return const <Song>[];
  }
});

final _examplesProvider = FutureProvider.autoDispose<List<String>>((ref) async {
  final ai = ref.watch(aiProvider);
  return ai == null ? const <String>[] : ai.examplePrompts();
});

/// AI recommendations from AudioMuse-AI on your server: it listens to every song and knows how they sound.
class DiscoverScreen extends ConsumerWidget {
  const DiscoverScreen({super.key});

  void _open(
    BuildContext context,
    String title,
    String subtitle,
    Future<List<Song>> Function(Ai ai) load, {
    String? empty,
  }) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AiResultsScreen(title: title, subtitle: subtitle, load: load, empty: empty),
      ),
    );
  }

  Future<void> _play(
    BuildContext context,
    WidgetRef ref,
    Future<List<Song>> Function(Ai ai) load, {
    bool shuffle = false,
    String empty = 'Nothing came back. AudioMuse may still be analysing your music.',
    String? source,
  }) async {
    final ai = ref.read(aiProvider);
    if (ai == null) return;
    toast(context, 'Making your mix…');
    try {
      final songs = await load(ai);
      if (songs.isEmpty) {
        if (context.mounted) toast(context, empty);
        return;
      }
      await audioHandler.playSongs(songs, shuffle: shuffle, source: source);
    } catch (e) {
      if (context.mounted) toast(context, '$e');
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ai = ref.watch(aiProvider);
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    if (ai == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Discover')),
        body: const Center(
          child: Padding(
            padding: EdgeInsets.all(32),
            child: Text(
              'AI recommendations need your server, so they aren\'t available offline.',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }
    final title = SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 16), // (in line with the cards under it)
        child: Text('Discover', style: t.headlineMedium?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.8)),
      ),
    );
    // new music from the server's extras (not AudioMuse): there without it too
    final discoveries = switch (ref.watch(discoveriesProvider)) {
      AsyncData(:final value) when value.isNotEmpty => [
        for (final (name, songs) in value)
          SliverToBoxAdapter(
            child: Shelf(
              title: name,
              subtitle: 'Not in your library · $tapWordLower ▶ to preview, $tapWordLower the song to get it',
              height: 140 + underCard(context, 60),
              children: [for (final x in songs) DiscoveryCard(x)],
            ),
          ),
      ],
      AsyncLoading() => [
        const SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: Text('Finding new music for you…')),
          ),
        ),
      ],
      _ => const <Widget>[],
    };
    if (ref.watch(aiOfferedProvider).value == false) {
      // no AudioMuse-AI on the server: every mix below would only say so when tapped
      return Scaffold(
        body: SafeArea(
          bottom: false,
          child: CustomScrollView(
            slivers: [
              title,
              if (ref.watch(forYouOfferedProvider).value == true)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Card(
                      color: cs.primaryContainer,
                      clipBehavior: Clip.antiAlias,
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.auto_awesome, color: cs.onPrimaryContainer),
                                const SizedBox(width: 8),
                                Text('Made for you', style: t.titleLarge?.copyWith(color: cs.onPrimaryContainer)),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              'Today\'s mix from what you play most: your favourite artists and the ones that go with them.',
                              style: t.bodyMedium?.copyWith(color: cs.onPrimaryContainer),
                            ),
                            const SizedBox(height: 16),
                            Row(
                              children: [
                                FilledButton.icon(
                                  onPressed: () => _play(
                                    context,
                                    ref,
                                    (ai) => ai.forYouFromServer(),
                                    // the server's own mix: no AudioMuse-AI involved
                                    empty: 'Not enough listening history yet',
                                    source: 'ai:Made for you',
                                  ),
                                  icon: const Icon(Icons.play_arrow),
                                  label: const Text('Play'),
                                ),
                                const SizedBox(width: 8),
                                TextButton(
                                  onPressed: () => _open(
                                    context,
                                    'Made for you',
                                    'From what you play most',
                                    (ai) => ai.forYouFromServer(),
                                    empty: 'Not enough listening history yet. Play some music and come back.',
                                  ),
                                  child: Text('See songs', style: TextStyle(color: cs.onPrimaryContainer)),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Card(
                    child: ListTile(
                      leading: const Icon(Icons.auto_awesome_outlined),
                      title: const Text('Sound-based mixes need AudioMuse-AI on your server'),
                      subtitle: Text(
                        ref.watch(forYouOfferedProvider).value == true
                            ? 'Moods, Describe a sound, Songs about… and Song alchemy come from AudioMuse-AI, which listens '
                                  'to your music. Your server doesn\'t have it.'
                            : 'Made for you, Moods, Describe a sound, Songs about… and Song alchemy come from AudioMuse-AI, '
                                  'which listens to your music. Your server doesn\'t have it.',
                      ),
                    ),
                  ),
                ),
              ),
              ...discoveries,
              const SliverToBoxAdapter(child: SizedBox(height: 32)),
            ],
          ),
        ),
      );
    }
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: CustomScrollView(
          slivers: [
            title,
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Card(
                  color: cs.primaryContainer,
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () =>
                        _open(context, 'Made for you', 'Songs that sound like what you play most', (ai) => ai.forYou()),
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(Icons.auto_awesome, color: cs.onPrimaryContainer),
                              const SizedBox(width: 8),
                              Text('Made for you', style: t.titleLarge?.copyWith(color: cs.onPrimaryContainer)),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Text(
                            'A mix from your sonic fingerprint: songs that sound like what you listen to most.',
                            style: t.bodyMedium?.copyWith(color: cs.onPrimaryContainer),
                          ),
                          const SizedBox(height: 16),
                          Row(
                            children: [
                              FilledButton.icon(
                                onPressed: () => _play(context, ref, (ai) => ai.forYou()),
                                icon: const Icon(Icons.play_arrow),
                                label: const Text('Play'),
                              ),
                              const SizedBox(width: 8),
                              TextButton(
                                onPressed: () => _open(
                                  context,
                                  'Made for you',
                                  'Songs that sound like what you play most',
                                  (ai) => ai.forYou(),
                                ),
                                child: Text('See songs', style: TextStyle(color: cs.onPrimaryContainer)),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            SliverToBoxAdapter(
              child: switch (ref.watch(_newToYouProvider)) {
                AsyncData(:final value) when value.isNotEmpty => Column(
                  children: [
                    SectionTitle(
                      'New to you',
                      subtitle: 'In your library, never played, and your kind of sound',
                      trailing: TextButton(
                        onPressed: () => audioHandler.playSongs(value),
                        child: const Text('Play all'),
                      ),
                    ),
                    for (var i = 0; i < value.length && i < 5; i++) SongTile(value[i], list: value, index: i),
                  ],
                ),
                _ => const SizedBox.shrink(),
              },
            ),
            ...discoveries,
            const SliverToBoxAdapter(child: SectionTitle('Moods')),
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 16), // in line with the titles and cards around them
              sliver: SliverGrid(
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 220,
                  childAspectRatio: 2.6,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                ),
                delegate: SliverChildListDelegate([
                  for (final e in aiMoods.entries)
                    _MoodTile(
                      mood: e.key,
                      label: e.value,
                      onTap: () => _play(context, ref, (ai) => ai.mood(e.key), shuffle: true),
                      onLongPress: () =>
                          _open(context, e.value, 'Songs that feel ${e.value.toLowerCase()}', (ai) => ai.mood(e.key)),
                    ),
                ]),
              ),
            ),
            SliverToBoxAdapter(
              child: _PromptCard(
                icon: Icons.graphic_eq,
                title: 'Describe a sound',
                hint: 'calm piano at night, upbeat 80s synth…',
                examples: ref.watch(_examplesProvider).value ?? const [],
                onSubmit: (q) => _open(context, q, 'Songs that sound like that', (ai) => ai.describe(q)),
              ),
            ),
            SliverToBoxAdapter(
              child: _PromptCard(
                icon: Icons.notes,
                title: 'Songs about…',
                hint: 'leaving home, summer love, the sea…',
                examples: const [
                  'heartbreak in the rain',
                  'road trip',
                  'missing someone',
                  'growing up',
                  'the night city',
                ],
                onSubmit: (q) =>
                    _open(context, 'About "$q"', 'Matched by what the lyrics mean', (ai) => ai.lyricsAbout(q)),
              ),
            ),
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.science_outlined),
                        title: const Text('Song alchemy'),
                        subtitle: const Text('Blend songs into a new mix, or steer away from a sound'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () =>
                            Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AlchemyScreen())),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(Icons.timeline),
                        title: const Text('From one song to another'),
                        subtitle: const Text('A gradual path of songs between two sounds'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () async {
                          final from = await pickSong(context, ref, 'Start with…');
                          if (from != null && context.mounted) await bridgeMix(context, ref, from);
                        },
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 32)),
          ],
        ),
      ),
    );
  }
}

class _MoodTile extends StatelessWidget {
  const _MoodTile({required this.mood, required this.label, required this.onTap, required this.onLongPress});
  final String mood, label;
  final VoidCallback onTap, onLongPress;

  static const _icons = {
    'happy': Icons.sentiment_very_satisfied,
    'relaxed': Icons.spa_outlined,
    'sad': Icons.water_drop_outlined,
    'danceable': Icons.nightlife,
    'party': Icons.celebration_outlined,
    'aggressive': Icons.bolt,
  };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = [cs.primaryContainer, cs.secondaryContainer, cs.tertiaryContainer];
    final on = [cs.onPrimaryContainer, cs.onSecondaryContainer, cs.onTertiaryContainer];
    final i = aiMoods.keys.toList().indexOf(mood) % 3;
    return Material(
      color: colors[i],
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            children: [
              Icon(_icons[mood], color: on[i]),
              const SizedBox(width: 10),
              Expanded(
                // (on a phone 360 wide "Melancholy" broke as "Melanchol" over "y")
                child: OneLine(
                  label,
                  alignment: AlignmentDirectional.centerStart,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(color: on[i]),
                ),
              ),
              Icon(Icons.play_arrow_rounded, color: on[i]),
            ],
          ),
        ),
      ),
    );
  }
}

class _PromptCard extends StatefulWidget {
  const _PromptCard({
    required this.icon,
    required this.title,
    required this.hint,
    required this.examples,
    required this.onSubmit,
  });
  final IconData icon;
  final String title, hint;
  final List<String> examples;
  final void Function(String) onSubmit;
  @override
  State<_PromptCard> createState() => _PromptCardState();
}

class _PromptCardState extends State<_PromptCard> {
  final _ctl = TextEditingController();

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  void _go(String q) {
    q = q.trim();
    if (q.length < 3) return;
    FocusScope.of(context).unfocus();
    widget.onSubmit(q);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(widget.icon),
                  const SizedBox(width: 8),
                  Text(widget.title, style: Theme.of(context).textTheme.titleMedium),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _ctl,
                textInputAction: TextInputAction.search,
                onSubmitted: _go,
                decoration: InputDecoration(
                  hintText: widget.hint,
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(tooltip: 'Search', icon: const Icon(Icons.arrow_forward), onPressed: () => _go(_ctl.text)),
                ),
              ),
              if (widget.examples.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 0,
                  children: [
                    for (final e in widget.examples.take(6))
                      ActionChip(label: Text(e), visualDensity: VisualDensity.compact, onPressed: () => _go(e)),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// A list of AI-picked songs with play / shuffle / save as playlist.
class AiResultsScreen extends ConsumerStatefulWidget {
  const AiResultsScreen({super.key, required this.title, required this.subtitle, required this.load, this.empty});
  final String title, subtitle;

  /// What an empty list says (default: AudioMuse-AI may still be analysing)
  final String? empty;
  final Future<List<Song>> Function(Ai ai) load;
  @override
  ConsumerState<AiResultsScreen> createState() => _AiResultsScreenState();
}

class _AiResultsScreenState extends ConsumerState<AiResultsScreen> {
  void _safeSetState(VoidCallback f) {
    if (mounted) setState(f);
  }

  late Future<List<Song>> _future = _run();

  Future<List<Song>> _run() {
    final ai = ref.read(aiProvider);
    if (ai == null) return Future.error('AI recommendations need your server');
    return widget.load(ai);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: 'Try again',
            icon: const Icon(Icons.refresh),
            onPressed: () => _safeSetState(() => _future = _run()),
          ),
        ],
      ),
      body: FutureBuilder<List<Song>>(
        future: _future,
        builder: (ctx, snap) {
          if (snap.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text('${snap.error}', textAlign: TextAlign.center),
              ),
            );
          }
          if (!snap.hasData) {
            return const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [CircularProgressIndicator(), SizedBox(height: 16), Text('Listening through your library…')],
              ),
            );
          }
          final songs = snap.data!;
          if (songs.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  widget.empty ??
                      'Nothing matched. Try other words, or wait until AudioMuse has analysed more of your music.',
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }
          return LazyListView(
            count: songs.length,
            itemBuilder: (_, i) => SongTile(songs[i], list: songs, index: i),
            footer: const [SizedBox(height: 24)],
            header: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                child: Text(
                  '${widget.subtitle} · ${nSongs(songs.length)}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              PlayButtons(
                source: 'ai:${widget.title}',
                onPlay: () => audioHandler.playSongs(songs, source: 'ai:${widget.title}'),
                onShuffle: () => audioHandler.playSongs(songs, shuffle: true, source: 'ai:${widget.title}'),
                extra: [
                  const SizedBox(width: 4),
                  IconButton.filledTonal(
                    tooltip: 'Save as playlist',
                    icon: const Icon(Icons.playlist_add),
                    onPressed: () => addToPlaylist(context, ref, songs),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Song alchemy: songs to blend (+) and songs to steer away from (−).
class AlchemyScreen extends ConsumerStatefulWidget {
  const AlchemyScreen({super.key});
  @override
  ConsumerState<AlchemyScreen> createState() => _AlchemyScreenState();
}

class _AlchemyScreenState extends ConsumerState<AlchemyScreen> {
  void _safeSetState(VoidCallback f) {
    if (mounted) setState(f);
  }

  final _add = <Song>[], _sub = <Song>[];

  Future<void> _pick(List<Song> into, String title) async {
    final s = await pickSong(context, ref, title);
    if (s != null && !_add.any((x) => x.id == s.id) && !_sub.any((x) => x.id == s.id)) _safeSetState(() => into.add(s));
  }

  Widget _list(String title, String help, List<Song> songs, IconData icon, String pickTitle) => Card(
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(leading: Icon(icon), title: Text(title), subtitle: Text(help)),
          for (final s in songs)
            MenuArea(
              onMenu: () => showSongMenu(context, ref, s),
              child: ListTile(
                dense: true,
                leading: Cover(s.coverArt, size: 40, radius: 6, icon: Icons.music_note),
                title: Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(s.artist, maxLines: 1),
                trailing: IconButton(
                  tooltip: 'Remove',
                  icon: const Icon(Icons.close),
                  onPressed: () => _safeSetState(() => songs.remove(s)),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: TextButton.icon(
              onPressed: () => _pick(songs, pickTitle),
              icon: const Icon(Icons.add),
              label: const Text('Add a song'),
            ),
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Song alchemy')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _list('Blend', 'The mix sounds like all of these together', _add, Icons.add_circle_outline, 'Blend in…'),
          const SizedBox(height: 8),
          _list(
            'Steer away from',
            'Optional: songs that sound like these are left out',
            _sub,
            Icons.remove_circle_outline,
            'Steer away from…',
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _add.isEmpty
                ? null
                : () {
                    final add = [..._add], sub = [..._sub];
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => AiResultsScreen(
                          title: 'Alchemy mix',
                          subtitle:
                              'Blend of ${add.map((s) => s.title).join(', ')}${sub.isEmpty ? '' : ' without the sound of ${sub.map((s) => s.title).join(', ')}'}',
                          load: (ai) => ai.alchemy(add, sub),
                        ),
                      ),
                    );
                  },
            icon: const Icon(Icons.auto_awesome),
            label: const Text('Make the mix'),
          ),
          if (_sub.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                'Tip: if a song you steer away from sounds very close to one you blend in, little or nothing is left.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
        ],
      ),
    );
  }
}
