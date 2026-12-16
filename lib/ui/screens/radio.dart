import '../../core/platform.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/account.dart';
import '../../data/library.dart';
import '../../data/models.dart';
import '../../playback/handler.dart';
import '../actions.dart';
import '../state.dart';
import '../sheets.dart';
import '../widgets.dart';
import 'browse.dart' show CollectionHeader;

/// Start a song radio (the song, then songs like it, endlessly) and show it.
///
/// The desktop shows it as a page of the window (`/song-radio/<id>`), which Back and Forward come back to; the
/// radio starts here, not by the page being shown, so going back to the page later doesn't restart it over
/// what's playing by then.
Future<void> openSongRadio(BuildContext context, Song seed) async {
  if (!isDesktop) {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => SongRadioScreen(seed: seed)));
    return;
  }
  _seeds[seed.id] = seed;
  final router = GoRouter.of(context);
  final page = songRadioPath(seed.id);
  final here = router.state.uri.path == page; // already looking at it (the player bar's button, twice)
  if (audioHandler.radioSeed?.id != seed.id) {
    final starting = startSongRadio(seed);
    if (!here) _starting[seed.id] = starting; // for the page about to be shown: it waits for this
  }
  if (!here) await router.push(page);
}

/// The desktop's page for the radio of the song [id].
String songRadioPath(String id) => '/song-radio/${Uri.encodeComponent(id)}';

/// Starts the radio of [seed]; false when the server has no songs like it (or can't be reached).
Future<bool> startSongRadio(Song seed) async {
  try {
    return await audioHandler.songRadio(seed);
  } catch (_) {
    return false;
  }
}

/// The songs whose radio was opened (the desktop's page has only the song's id in its address), and the radios
/// being started for a page about to be shown.
final _seeds = <String, Song>{};
final _starting = <String, Future<bool>>{};

final _seedProvider = FutureProvider.autoDispose.family<Song, String>((ref, id) async {
  final known = _seeds[id] ?? (audioHandler.radioSeed?.id == id ? audioHandler.radioSeed : null);
  if (known != null) return known;
  return _seeds[id] = await ref.watch(clientProvider)!.song(id);
});

final _moreLikeProvider = FutureProvider.autoDispose.family<List<Song>, String>((ref, id) async {
  final c = ref.watch(clientProvider);
  if (c == null || !ref.watch(repoProvider).online) return const <Song>[];
  return c.songDiscoveries(id, count: 25);
});

/// The desktop's song radio page, by the song's id.
class SongRadioPage extends ConsumerWidget {
  const SongRadioPage({super.key, required this.id});
  final String id;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final seed = ref.watch(_seedProvider(id));
    return switch (seed) {
      AsyncData(:final value) => SongRadioScreen(key: ValueKey(id), seed: value, start: false),
      _ => Scaffold(
        appBar: AppBar(title: const Text('Song radio')),
        body: AsyncView(seed, (Song _) => const SizedBox.shrink(), onRetry: () => ref.invalidate(_seedProvider(id))),
      ),
    };
  }
}

class SongRadioScreen extends ConsumerStatefulWidget {
  const SongRadioScreen({super.key, required this.seed, this.start = true});
  final Song seed;

  /// Showing the screen starts the radio (the phone). The desktop's page doesn't: [openSongRadio] did.
  final bool start;
  @override
  ConsumerState<SongRadioScreen> createState() => _SongRadioScreenState();
}

class _SongRadioScreenState extends ConsumerState<SongRadioScreen> {
  final _title = ScrollTitle();

  /// The radio being started for this screen; null when nothing was (a page come back to).
  late Future<bool>? _started = _begin();

  Future<bool>? _begin() {
    if (_on) return Future.value(true); // already playing this radio
    return widget.start ? startSongRadio(widget.seed) : _starting.remove(widget.seed.id);
  }

  bool get _on => audioHandler.radioSeed?.id == widget.seed.id;

  void _play() => setState(() {
    _started = startSongRadio(widget.seed);
  });

  @override
  Widget build(BuildContext context) {
    final s = widget.seed;
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    ref.watch(queueProvider);
    final current = ref.watch(playbackStateProvider).value?.queueIndex ?? 0;
    final more = ref.watch(_moreLikeProvider(s.id));
    final label = Row(
      children: [
        Icon(Icons.radio_rounded, size: 16, color: cs.primary),
        const SizedBox(width: 6),
        Text(
          'SONG RADIO',
          style: t.labelSmall?.copyWith(color: cs.primary, letterSpacing: 1.2, fontWeight: FontWeight.w700),
        ),
      ],
    );
    final list = ListView(
      // desktop, from the very top: the header's art runs under the see-through bar (it leaves the bar's room
      // itself)
      padding: isDesktop ? EdgeInsets.zero : null,
      children: [
        if (isDesktop) ...[
          // the same big header as an album's or a playlist's page, and its round play button (a right click on
          // it: the song's menu)
          MenuArea(onMenu: () => showSongMenu(context, ref, s), child: CollectionHeader(
            cover: s.coverArt,
            title: s.title,
            artist: s.artist,
            album: s.album,
            lines: [
              label,
              const SizedBox(height: 6),
              Text(
                'Based on ${s.artist}. This song, then songs that sound like it, without end.',
                style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            ],
          )),
          _RadioPlay(on: _on, onStart: _play),
        ] else
          Stack(
            children: [
              Positioned.fill(
                child: ArtBackdrop(cover: s.coverArt, artist: s.artist, album: s.album, strength: 0.3),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(20, MediaQuery.paddingOf(context).top + kToolbarHeight, 20, 16),
                child: Row(
                  children: [
                    Cover(s.coverArt, size: 112, radius: 14, artist: s.artist, album: s.album),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          label,
                          const SizedBox(height: 6),
                          Text(s.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: t.titleLarge),
                          Text('Based on ${s.artist}', style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        FutureBuilder<bool>(
          future: _started,
          builder: (ctx, snap) {
            if (!_on) {
              if (_started != null && snap.connectionState != ConnectionState.done) {
                return const Padding(
                  padding: EdgeInsets.all(32),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              if (_started != null && snap.data != true) {
                return const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text(
                    'No sound-alikes for this song yet. AudioMuse may not have analysed it; try another song.',
                  ),
                );
              }
              // something else plays by now (or the page was come back to): the radio isn't restarted unasked
              return Padding(
                padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.tonalIcon(
                    onPressed: _play,
                    icon: const Icon(Icons.radio_rounded),
                    label: const Text('Start this radio'),
                  ),
                ),
              );
            }
            final upcoming = audioHandler.songs.skip(current + 1).take(40).toList();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SectionTitle('Up next', subtitle: 'Songs that sound like it. It keeps going as you listen.'),
                if (upcoming.isNotEmpty) const SongTableHeader(),
                for (var i = 0; i < upcoming.length; i++) SongTile(upcoming[i], queueIndex: current + 1 + i),
              ],
            );
          },
        ),
        ...switch (more) {
          AsyncData(:final value) when value.isNotEmpty => [
            SectionTitle('More like this, not in your library', subtitle: '$tapWord to preview or download'),
            for (final x in value) SongTile(x),
          ],
          _ => const <Widget>[],
        },
        const SizedBox(height: 32),
      ],
    );
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: overArtBar(context),
        surfaceTintColor: Colors.transparent,
        // desktop: the song's name in the bar once the big header has scrolled away
        title: isDesktop ? _title.title('Song radio · ${s.title}') : null,
      ),
      body: isDesktop ? _title.wrap(list) : list,
    );
  }
}

/// The radio page's round button (desktop): pauses and resumes the radio while it plays, else starts it.
class _RadioPlay extends ConsumerWidget {
  const _RadioPlay({required this.on, required this.onStart});
  final bool on;
  final VoidCallback onStart;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final playing = ref.watch(playbackStateProvider.select((s) => s.value?.playing ?? false));
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 16, 8),
      child: Align(
        alignment: Alignment.centerRight,
        child: SizedBox(
          width: 56,
          height: 56,
          child: Tooltip(
            message: !on
                ? 'Start this radio'
                : playing
                ? 'Pause'
                : 'Play',
            child: FilledButton(
              style: FilledButton.styleFrom(shape: const CircleBorder(), padding: EdgeInsets.zero),
              onPressed: !on
                  ? onStart
                  : playing
                  ? audioHandler.pause
                  : audioHandler.play,
              child: Icon(on && playing ? Icons.pause_rounded : Icons.play_arrow_rounded, size: 32),
            ),
          ),
        ),
      ),
    );
  }
}

/// Discovery rows for the Discover tab: songs you don't have, picked from what you play.
final discoveriesProvider = FutureProvider.autoDispose<List<(String, List<Song>)>>((ref) async {
  final c = ref.watch(clientProvider);
  if (c == null || !ref.watch(repoProvider).online) return const [];
  try {
    return await c.discoveries();
  } catch (_) {
    return const [];
  }
});

/// A compact card for a song you don't have: cover with a play-preview button, download on tap.
class DiscoveryCard extends ConsumerWidget {
  const DiscoveryCard(this.song, {super.key});
  final Song song;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final previewing = ref.watch(mediaItemProvider).value?.id == song.id;
    return SizedBox(
      width: 140,
      child: Tappable(
        onTap: () => showSongMenu(context, ref, song),
        onSecondaryTap: () => showSongMenu(context, ref, song),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                AspectRatio(
                  aspectRatio: 1,
                  child: Cover(
                    song.coverArt,
                    size: double.infinity,
                    radius: 14,
                    artist: song.artist,
                    album: song.album,
                  ),
                ),
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: Material(
                    color: cs.primary,
                    shape: const CircleBorder(),
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: () => audioHandler.playSongs([song], allowLookup: true),
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: Icon(
                          previewing ? Icons.graphic_eq_rounded : Icons.play_arrow_rounded,
                          size: 20,
                          color: cs.onPrimary,
                        ),
                      ),
                    ),
                  ),
                ),
                if (song.lookup == LookupState.downloading)
                  const Positioned(left: 6, top: 6, child: LookupBadge(LookupState.downloading)),
              ],
            ),
            const SizedBox(height: 8),
            Text(song.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.titleSmall),
            Text(
              song.artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
