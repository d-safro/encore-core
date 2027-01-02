import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport, ScrollDirection;
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/appearance.dart';
import '../../core/settings.dart';
import '../../data/account.dart';
import '../../data/anonymous_mode.dart';
import '../../data/library.dart';
import '../../data/lyrics_translation.dart';
import '../../data/local_files.dart' show isLocalFileId;
import '../../data/models.dart';
import '../../data/jam.dart';
import '../../data/online_lyrics.dart';
import '../../core/platform.dart';
import '../../playback/audio_device.dart';
import '../../playback/sound.dart';
import '../../playback/handler.dart';
import '../../playback/private_session.dart';
import '../../playback/skip.dart' show skipShownFor;
import '../actions.dart';
import '../state.dart';
import '../lyric_card.dart';
import '../sound_wave.dart';
import '../widgets.dart';
import 'podcasts.dart';
import 'radio.dart';
import '../../data/cover_cache.dart';
import '../../data/saved_covers.dart';
import '../cast_sheet.dart';
import '../devices_sheet.dart';
import 'jam.dart';
import '../sheets.dart';

/// Colours taken from the current album art (Material You from the cover).
final artSchemeProvider = FutureProvider.autoDispose.family<ColorScheme?, String>((ref, coverArt) async {
  final c = ref.watch(clientProvider);
  if (c == null || coverArt.isEmpty) return null;
  try {
    final kept = savedCovers?.best(c.creds.base, coverArt, 200)?.$1; // kept with the downloads: also offline
    return await ColorScheme.fromImageProvider(
      provider: kept != null
          ? FileImage(kept)
          : CachedNetworkImageProvider(
              c.coverUrl(coverArt, size: 200).toString(),
              cacheKey: '${c.creds.base}|$coverArt|200',
              cacheManager: coverCache,
            ),
      brightness: Brightness.dark,
    );
  } catch (_) {
    return null;
  }
});

/// The desktop's full-screen player: the cover and the controls stay within this width, in the middle of
/// the window, and the controls' column is no wider than [playerControlsWidth].
const playerDesktopWidth = 1180.0, playerControlsWidth = 520.0, playerControlsMin = 420.0;

class PlayerScreen extends ConsumerStatefulWidget {
  const PlayerScreen({super.key});
  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen> {
  bool _lyrics = false;

  @override
  Widget build(BuildContext context) {
    final item = ref.watch(mediaItemProvider).value;
    final song = ref.watch(currentSongProvider);
    final base = Theme.of(context);
    final art = ref.watch(artSchemeProvider(song?.coverArt ?? '')).value;
    // the cover's colours are made for a dark page: on the light theme they're made again for a light one (the
    // heart and the seek bar's knob were a pale orange on pale orange)
    final scheme = art == null || base.brightness == Brightness.dark
        ? art
        : ColorScheme.fromSeed(seedColor: art.primary, brightness: Brightness.light);
    final theme = scheme == null
        ? base
        : base.copyWith(
            colorScheme: base.colorScheme.copyWith(
              primary: scheme.primary,
              onPrimary: scheme.onPrimary,
              primaryContainer: scheme.primaryContainer,
              onPrimaryContainer: scheme.onPrimaryContainer,
              secondaryContainer: scheme.secondaryContainer,
            ),
          );
    if (item == null) {
      return Scaffold(
        appBar: AppBar(),
        body: const EmptyState(
          Icons.music_off_outlined,
          'Nothing playing',
          hint: 'Play a song, an album or a playlist and it shows here.',
          scrolls: true,
        ),
      );
    }
    final look = AppLook.of(context);
    final podcast = song != null && isPodcastId(song.id);
    // episodes rarely have lyrics: they keep the big cover in the lyrics layout
    final layout = podcast && look.playerLayout == PlayerLayout.coverLyrics ? PlayerLayout.bigCover : look.playerLayout;
    final minimal = layout == PlayerLayout.minimal;
    return AnimatedTheme(
      data: theme,
      child: Builder(
        builder: (context) {
          return Scaffold(
            body: Stack(
              children: [
                if (look.playerBlur != PlayerBlur.off)
                  Positioned.fill(
                    child: ArtBackdrop(
                      cover: song?.coverArt ?? '',
                      artist: song?.artist ?? '',
                      album: song?.album ?? '',
                      strength: look.playerBlur == PlayerBlur.strong ? 0.15 : 0.45,
                      // the desktop's window is far bigger than a phone: no blur over all of it (see ArtBackdrop)
                      soft: isDesktop,
                    ),
                  ),
                SafeArea(
                  child: GestureDetector(
                    onVerticalDragEnd: (d) {
                      if ((d.primaryVelocity ?? 0) > 600) context.pop();
                    },
                    child: Builder(
                      builder: (context) {
                        final art = _Art(key: ValueKey('art-${item.id}'), song: song, small: minimal);
                        final main = AnimatedSwitcher(
                          duration: motion(context, const Duration(milliseconds: 250)),
                          child: _lyrics && song != null
                              ? LyricsView(key: ValueKey('lyrics-${song.id}'), song: song)
                              : layout == PlayerLayout.coverLyrics && song != null
                              // a smaller cover with the words under it; the lyrics button shows only the words
                              ? LayoutBuilder(
                                  key: ValueKey('both-${item.id}'),
                                  builder: (ctx, box) => Column(
                                    children: [
                                      SizedBox(height: box.maxHeight * 0.48, child: art),
                                      Expanded(child: LyricsView(song: song, compact: true)),
                                    ],
                                  ),
                                )
                              : art,
                        );
                        final controls = [
                          _Titles(item: item, song: song, large: minimal),
                          const _SeekBar(),
                          const _Controls(),
                          _BottomRow(song: song, lyrics: _lyrics, onLyrics: () => setState(() => _lyrics = !_lyrics)),
                        ];
                        // landscape / tablets: cover (or lyrics) on the left, everything else on the right
                        final size = MediaQuery.sizeOf(context);
                        if (isDesktop && size.width >= 700) {
                          // the desktop's window: the cover and the controls side by side in the middle of
                          // it, however wide it is, with the sound wave over the seek bar and the skip buttons
                          // in the row with the others (a window has the room a phone doesn't)
                          return Column(
                            children: [
                              _TopBar(song: song),
                              Expanded(
                                child: Center(
                                  child: ConstrainedBox(
                                    constraints: const BoxConstraints(maxWidth: playerDesktopWidth),
                                    child: Padding(
                                      padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
                                      child: Row(
                                        children: [
                                          Expanded(child: main),
                                          const SizedBox(width: 16),
                                          // the controls: a little under half the width, never narrower than
                                          // their seven buttons; the cover has the rest
                                          SizedBox(
                                            width: (size.width * 0.44).clamp(playerControlsMin, playerControlsWidth),
                                            child: Center(
                                              child: SizedBox(
                                                child: SingleChildScrollView(
                                                  child: Column(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      controls[0],
                                                      const Padding(
                                                        padding: EdgeInsets.fromLTRB(24, 20, 24, 0),
                                                        child: SoundWave(),
                                                      ),
                                                      const _SeekBar(skips: false),
                                                      const _Controls(skips: true),
                                                      controls[3],
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          );
                        }
                        if (size.width > size.height && size.width >= 600) {
                          return Column(
                            children: [
                              _TopBar(song: song),
                              Expanded(
                                child: Row(
                                  children: [
                                    Expanded(child: main),
                                    Expanded(
                                      child: Center(
                                        child: SingleChildScrollView(
                                          child: Column(mainAxisSize: MainAxisSize.min, children: controls),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          );
                        }
                        return Column(children: [_TopBar(song: song), Expanded(child: main), ...controls]);
                      },
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _TopBar extends ConsumerWidget {
  const _TopBar({required this.song});
  final Song? song;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = song;
    final file = s == null ? null : ref.watch(downloadsProvider.select((d) => d.files[s.id]));
    final local = file != null;
    final wifi = ref.watch(onWifiProvider);
    final set = ref.watch(settingsProvider);
    final fmt = wifi ? set.wifiFormat : set.mobileFormat;
    final radio = audioHandler.radioSeed;
    final station = audioHandler.radioStation;
    final from = station != null
        ? 'Radio station · ${station.name}'
        : radio != null
        ? 'Song radio · ${radio.title}'
        : s != null && audioHandler.isAutoplay(s.id)
        ? autoplayLabel()
        : (s?.album ?? '');
    final quality = s == null
        ? ''
        : local
        ? 'Downloaded · ${file.split('.').last.toUpperCase()}'
        : fmt == 'raw'
        ? '${s.suffix.toUpperCase()}${s.bitRate != null ? ' · ${s.bitRate} kbps' : ''}'
        : '${fmt.toUpperCase()} · ${wifi ? set.wifiBitrate : set.mobileBitrate} kbps';
    final t = Theme.of(context).textTheme;
    final hidden = ref.watch(anonymousProvider);
    final private = hidden || privateSessionOn(ref.watch(privateSessionProvider), DateTime.now());
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
      child: Row(
        children: [
          IconButton(tooltip: 'Close player', icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 30), onPressed: () => context.pop()),
          Expanded(
            child: Column(
              children: [
                // the album's name (when that's what it says) opens the album too
                NameLink(
                  from,
                  to: s != null && from == s.album && from.isNotEmpty ? NameLink.albumOf(s) : null,
                  phoneToo: true,
                  textAlign: TextAlign.center,
                  style: t.labelMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // the private session's badge: plays aren't counted or shared
                    if (private) ...[
                      Icon(hidden ? Icons.visibility_off_rounded : Icons.lock_rounded, size: 12, color: Theme.of(context).colorScheme.primary),
                      const SizedBox(width: 4),
                    ],
                    Flexible(
                      child: Text(
                        private ? '${hidden ? 'Anonymous mode' : 'Private session'}${quality.isEmpty ? '' : ' · $quality'}' : quality,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: t.labelSmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          ValueListenableBuilder<CastInfo?>(
            valueListenable: castInfo,
            builder: (ctx, info, _) => IconButton(
              tooltip: info == null ? 'Your devices, speakers and TVs' : 'Playing on ${info.name}',
              icon: Icon(
                info == null ? Icons.devices_rounded : Icons.cast_connected_rounded,
                color: info == null ? null : Theme.of(ctx).colorScheme.primary,
              ),
              // casting: straight to the speaker's controls; else your devices (Cast is one tap further)
              onPressed: () => info == null ? showDevicesSheet(ctx) : showCastSheet(ctx),
            ),
          ),
          IconButton(
            tooltip: 'Ensemble · Listen together',
            icon: Icon(
              Icons.groups_rounded,
              color: ref.watch(jamProvider).active ? Theme.of(context).colorScheme.primary : null,
            ),
            onPressed: () => showJamSheet(context),
          ),
          IconButton(
            tooltip: 'More',
            icon: const Icon(Icons.more_horiz_rounded),
            onPressed: s == null ? null : () => showPlayingMenu(context, ref, s),
          ),
        ],
      ),
    );
  }
}

/// The menu for what is playing: a song's menu, an episode's, or for an audiobook its chapters.
Future<void> showPlayingMenu(BuildContext context, WidgetRef ref, Song s) async {
  if (isAudiobookId(s.id)) {
    context.push('/audiobook/${s.id.substring(3, s.id.lastIndexOf('-'))}'); // its chapters
    return;
  }
  if (!isPodcastId(s.id)) return showSongMenu(context, ref, s, nowPlaying: true);
  final e = await ref.read(clientProvider)?.podcastEpisode(s.id).catchError((_) => null);
  if (e != null && context.mounted) await showEpisodeMenu(context, ref, e);
}

/// Desktop: a right click on [child] (the playing song's cover or its name, wherever they are shown) opens the
/// menu for what is playing. A radio station has none.
class PlayingMenuArea extends ConsumerWidget {
  const PlayingMenuArea({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context, WidgetRef ref) => MenuArea(
    onMenu: () {
      final s = audioHandler.currentSong;
      if (s != null) showPlayingMenu(context, ref, s);
    },
    child: child,
  );
}

class _Art extends StatelessWidget {
  const _Art({super.key, required this.song, this.small = false});
  final Song? song;
  final bool small; // the minimal layout: a small cover at the bottom left, over the big titles
  @override
  Widget build(BuildContext context) {
    final look = AppLook.of(context);
    return LayoutBuilder(
      builder: (ctx, box) {
        final size = small
            ? (box.biggest.shortestSide - 40).clamp(80.0, 168.0)
            : (box.biggest.shortestSide - 40).clamp(120.0, 520.0);
        final starred = audioHandler.currentSong?.starred ?? false;
        // the swipes and double-tap, as actions a screen reader offers
        final cover = Semantics(
          image: true,
          label: song == null ? 'Cover' : 'Cover of ${song?.album}',
          hint: 'Swipe for the next or previous song, double-tap to like',
          customSemanticsActions: {
            const CustomSemanticsAction(label: 'Next song'): audioHandler.skipToNext,
            const CustomSemanticsAction(label: 'Previous song'): audioHandler.skipToPrevious,
            CustomSemanticsAction(label: starred ? 'Unlike' : 'Like'): () =>
                audioHandler.setRating(Rating.newHeartRating(!starred)),
          },
          child: PlayingMenuArea(child: GestureDetector(
          onHorizontalDragEnd: (d) {
            final v = d.primaryVelocity ?? 0;
            if (v < -300) audioHandler.skipToNext();
            if (v > 300) audioHandler.skipToPrevious();
          },
          onDoubleTap: () {
            final s = audioHandler.currentSong;
            if (s != null) audioHandler.setRating(Rating.newHeartRating(!s.starred));
          },
          child: HeroMode(enabled: !MediaQuery.disableAnimationsOf(context), child: Hero(
            tag: 'cover',
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(look.r(22)),
                boxShadow: small ? null : const [BoxShadow(color: Colors.black54, blurRadius: 48, offset: Offset(0, 20))],
              ),
              child: Cover(
                song?.coverArt ?? '',
                size: size,
                radius: small ? 14 : 22,
                icon: Icons.music_note_outlined,
                artist: song?.artist ?? '',
                album: song?.album ?? '',
              ),
            ),
          )),
        )),
        );
        if (small) {
          return Align(
            alignment: Alignment.bottomLeft,
            child: Padding(padding: const EdgeInsets.fromLTRB(24, 0, 24, 8), child: cover),
          );
        }
        return Center(child: cover);
      },
    );
  }
}

class ShuffleButton extends StatelessWidget {
  const ShuffleButton({super.key, required this.kind});
  final ShuffleKind kind;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final on = kind != ShuffleKind.off;
    return IconButton(
      tooltip: switch (kind) {
        ShuffleKind.off => 'Shuffle',
        ShuffleKind.on => 'Smart shuffle',
        ShuffleKind.smart => 'Shuffle off',
      },
      icon: Stack(
        clipBehavior: Clip.none,
        children: [
          Icon(Icons.shuffle_rounded, color: on ? cs.primary : cs.onSurfaceVariant),
          if (kind == ShuffleKind.smart)
            Positioned(right: -6, top: -6, child: Icon(Icons.auto_awesome, size: 13, color: cs.primary)),
        ],
      ),
      onPressed: () {
        final next = switch (kind) {
          ShuffleKind.off => ShuffleKind.on,
          ShuffleKind.on => ShuffleKind.smart,
          ShuffleKind.smart => ShuffleKind.off,
        };
        audioHandler.setShuffleKind(next);
        toast(context, switch (next) {
          ShuffleKind.on => 'Shuffle on',
          ShuffleKind.smart => 'Smart shuffle on: songs that fit are mixed in, marked with ✦',
          ShuffleKind.off => 'Shuffle off',
        });
      },
    );
  }
}

/// Shown under the title while a smart-shuffle pick plays: keep it (save to the list) or drop it.
class SmartPickBar extends ConsumerWidget {
  const SmartPickBar(this.song, {super.key});
  final Song song;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final ctx = audioHandler.playContext;
    final keepLabel = switch (ctx?.kind) {
      'playlist' => 'Add to ${ctx!.name}',
      'starred' => 'Add to Liked songs',
      _ => 'Add to a playlist',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
        decoration: BoxDecoration(color: cs.primary.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(14)),
        child: Row(
          children: [
            Icon(Icons.auto_awesome, size: 16, color: cs.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Smart shuffle pick',
                style: t.labelLarge?.copyWith(color: cs.primary, fontWeight: FontWeight.w600),
              ),
            ),
            IconButton(
              tooltip: keepLabel,
              icon: Icon(Icons.add_circle_outline_rounded, color: cs.primary),
              onPressed: () async {
                try {
                  final done = await audioHandler.keepSuggestion(song);
                  if (done != null) {
                    if (context.mounted) toast(context, done);
                  } else if (context.mounted) {
                    await addToPlaylist(context, ref, [song]);
                  }
                } catch (e) {
                  if (context.mounted) toast(context, "Couldn't save it: $e");
                }
              },
            ),
            IconButton(
              tooltip: 'Not for this mix',
              icon: Icon(Icons.remove_circle_outline_rounded, color: cs.onSurfaceVariant),
              onPressed: () async {
                await audioHandler.dropSuggestion(song);
                if (context.mounted) toast(context, "Removed. It won't be suggested for this list again");
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _Titles extends ConsumerWidget {
  const _Titles({required this.item, required this.song, this.large = false});
  final MediaItem item;
  final Song? song;
  final bool large; // the minimal layout's big titles
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final s = song;
    final liked = s != null && ref.hearted(s);
    final row = Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 12, 0),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // the song's name opens its album (with the songs you don't have, ⬇, to play or fetch); the
                // desktop: a right click on it, the song's menu
                PlayingMenuArea(child: NameLink(
                  item.title,
                  to: s == null ? null : NameLink.albumOf(s),
                  phoneToo: true,
                  maxLines: large ? 2 : 1,
                  style: large
                      ? t.headlineLarge?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -1, height: 1.1)
                      : t.headlineSmall?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.5),
                )),
                const SizedBox(height: 2),
                NameLink(
                  item.artist ?? '',
                  // a song's artist, or for an episode the show and who makes it
                  onTap: s == null
                      ? null
                      : isPodcastId(s.id)
                      ? (s.albumId.isEmpty ? null : () => context.push(podcasterPath(show: s.albumId)))
                      : s.artistId.isEmpty
                      ? null
                      : () => context.push('/artist/${s.artistId}'),
                  phoneToo: true,
                  style: (large ? t.titleLarge : t.titleMedium)?.copyWith(
                    color: cs.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          if (s != null && !isPodcastId(s.id))
            IconButton(
              tooltip: liked ? 'Unlike' : 'Like',
              iconSize: 28,
              icon: Icon(
                liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                color: liked ? cs.primary : null,
              ),
              onPressed: () => toggleStarSong(context, ref, s),
            ),
        ],
      ),
    );
    if (s == null || !audioHandler.isSuggested(s.id)) return row;
    return Column(mainAxisSize: MainAxisSize.min, children: [row, SmartPickBar(s)]);
  }
}

class _SeekBar extends ConsumerStatefulWidget {
  const _SeekBar({this.skips = true});
  final bool skips; // the skip buttons between the times (the desktop's window has them in the row below)
  @override
  ConsumerState<_SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends ConsumerState<_SeekBar> {
  double? _drag;
  String _fmt(Duration d) => formatDuration(d.inSeconds);

  @override
  Widget build(BuildContext context) {
    final p = ref.watch(positionProvider).value ?? const PositionData(Duration.zero, Duration.zero, Duration.zero);
    final max = p.duration.inMilliseconds.toDouble();
    final value = (_drag ?? p.position.inMilliseconds.toDouble()).clamp(0.0, max > 0 ? max : 1.0);
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final skip =
        widget.skips && skipShownFor(ref.watch(settingsProvider), ref.watch(mediaItemProvider).value?.id);
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
      child: Column(
        children: [
          SliderTheme(
            data: SliderTheme.of(context)
                .copyWith(trackHeight: 4, thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6)),
            child: Slider(
              value: value,
              max: max > 0 ? max : 1,
              label: 'Position',
              // a screen reader says "1:12 of 3:40", not a percentage
              semanticFormatterCallback: (v) =>
                  '${_fmt(Duration(milliseconds: v.round()))} of ${_fmt(p.duration)}',
              secondaryTrackValue: p.buffered.inMilliseconds.toDouble().clamp(0.0, max > 0 ? max : 1.0),
              onChanged: max > 0 ? (v) => setState(() => _drag = v) : null,
              onChangeEnd: (v) {
                audioHandler.seek(Duration(milliseconds: v.round()));
                setState(() => _drag = null);
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start, // the times stay just under the slider
              children: [
                ExcludeSemantics( // the slider says it already
                  child: Text(
                    _fmt(Duration(milliseconds: value.round())),
                    style: t.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
                const Spacer(),
                // skip back / forward by seconds, between the times (the row of big buttons is full)
                if (skip) ...[
                  const SkipButton(key: ValueKey('skip-back'), forward: false, size: 30),
                  const SizedBox(width: 28),
                  const SkipButton(key: ValueKey('skip-forward'), forward: true, size: 30),
                  const Spacer(),
                ],
                ExcludeSemantics(
                  child: Text(
                    '-${_fmt(p.duration - Duration(milliseconds: value.round()))}',
                    style: t.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Controls extends ConsumerWidget {
  const _Controls({this.skips = false});
  final bool skips; // skip back / forward by seconds on either side of play (the desktop's window)
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final st = ref.watch(playbackStateProvider).value;
    final playing = st?.playing ?? false;
    final shuffle = switch (st?.shuffleMode) {
      AudioServiceShuffleMode.group => ShuffleKind.smart,
      AudioServiceShuffleMode.all => ShuffleKind.on,
      _ => ShuffleKind.off,
    };
    final repeat = st?.repeatMode ?? AudioServiceRepeatMode.none;
    final cs = Theme.of(context).colorScheme;
    final loading =
        st?.processingState == AudioProcessingState.loading || st?.processingState == AudioProcessingState.buffering;
    final skip = skips && skipShownFor(ref.watch(settingsProvider), ref.watch(mediaItemProvider).value?.id);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          ShuffleButton(kind: shuffle),
          IconButton(
            tooltip: 'Previous',
            iconSize: 42,
            icon: const Icon(Icons.skip_previous_rounded),
            onPressed: audioHandler.skipToPrevious,
          ),
          if (skip) const SkipButton(key: ValueKey('skip-back'), forward: false, size: 30),
          SizedBox(
            width: 74,
            height: 74,
            child: FilledButton(
              style: FilledButton.styleFrom(
                shape: const CircleBorder(),
                padding: EdgeInsets.zero,
                backgroundColor: cs.onSurface,
                foregroundColor: cs.surface,
              ),
              onPressed: playing ? audioHandler.pause : audioHandler.play,
              child: loading
                  ? SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 3, color: cs.surface))
                  : Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded, size: 42),
            ),
          ),
          if (skip) const SkipButton(key: ValueKey('skip-forward'), forward: true, size: 30),
          IconButton(tooltip: 'Next', iconSize: 42, icon: const Icon(Icons.skip_next_rounded), onPressed: audioHandler.skipToNext),
          IconButton(
            tooltip: 'Repeat',
            icon: Icon(
              repeat == AudioServiceRepeatMode.one ? Icons.repeat_one_rounded : Icons.repeat_rounded,
              color: repeat == AudioServiceRepeatMode.none ? cs.onSurfaceVariant : cs.primary,
            ),
            onPressed: () => audioHandler.setRepeatMode(switch (repeat) {
              AudioServiceRepeatMode.none => AudioServiceRepeatMode.all,
              AudioServiceRepeatMode.all => AudioServiceRepeatMode.one,
              _ => AudioServiceRepeatMode.none,
            }),
          ),
        ],
      ),
    );
  }
}

class _BottomRow extends ConsumerWidget {
  const _BottomRow({required this.song, required this.lyrics, required this.onLyrics});
  final Song? song;
  final bool lyrics;
  final VoidCallback onLyrics;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final extras = ref.watch(playerExtrasProvider).value ?? const PlayerExtras();
    final cs = Theme.of(context).colorScheme;
    final sleeping = extras.sleepAt != null || extras.sleepAfterTrack;
    final output = ref.watch(_outputProvider).value;
    Color c(bool on) => on ? cs.primary : cs.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // where the sound plays takes the room the four buttons leave, and its name ends in "…" there (a long
          // headphone name on a narrow phone, or large text, pushed Queue off the edge)
          Flexible(
            child: LayoutBuilder(
              builder: (context, box) {
                final name = output?.$1 ?? (isWeb ? 'This browser' : (isDesktop ? 'This computer' : 'This phone'));
                final colour = output != null && output.$2 != 'speaker' ? cs.primary : cs.onSurfaceVariant;
                final icon = Icon(switch (output?.$2) {
                  'bluetooth' => Icons.bluetooth_audio_rounded,
                  'headphones' => Icons.headphones_rounded,
                  'tv' => Icons.tv_rounded,
                  _ => Icons.speaker_rounded,
                }, size: 20);
                // Room for only a few letters of the name (a small phone with large text showed "This…"): the
                // icon alone says more, and the name is what it's called to a screen reader and on a long press.
                final style = Theme.of(context).textTheme.labelLarge;
                final p = TextPainter(
                  text: TextSpan(text: name, style: style),
                  maxLines: 1,
                  textDirection: Directionality.of(context),
                  textScaler: MediaQuery.textScalerOf(context),
                )..layout();
                final wanted = p.width, letter = p.height * 0.55;
                p.dispose();
                const around = 52.0; // the button's padding, its icon and the gap after it
                if (box.maxWidth - around < math.min(wanted, letter * 7)) {
                  return IconButton(
                    key: const ValueKey('output-icon'),
                    tooltip: 'Playing on $name',
                    color: colour,
                    icon: icon,
                    onPressed: () => showSoundPanel(context, ref),
                  );
                }
                return TextButton.icon(
                  style: TextButton.styleFrom(foregroundColor: colour),
                  onPressed: () => showSoundPanel(context, ref),
                  icon: icon,
                  label: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 150),
                    child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                );
              },
            ),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: 'Lyrics',
                icon: Icon(Icons.lyrics_outlined, color: c(lyrics)),
                onPressed: onLyrics,
              ),
              IconButton(
                tooltip: 'Song radio',
                icon: Icon(Icons.radio_rounded, color: c(audioHandler.radioSeed != null)),
                onPressed: song == null ? null : () => openSongRadio(context, song!),
              ),
              IconButton(
                tooltip: 'Sleep timer',
                icon: Icon(sleeping ? Icons.bedtime_rounded : Icons.bedtime_outlined, color: c(sleeping)),
                onPressed: () => showSleepTimer(context, ref),
              ),
              IconButton(
                tooltip: 'Queue',
                icon: Icon(Icons.queue_music_rounded, color: cs.onSurfaceVariant),
                onPressed: () => context.push('/queue'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Where the sound plays, refreshed every few seconds while the player is open.
final _outputProvider = StreamProvider.autoDispose<(String, String)>((ref) async* {
  while (true) {
    yield await AudioDevice.output();
    await Future.delayed(const Duration(seconds: 4));
  }
});

Future<void> showSleepTimer(BuildContext context, WidgetRef ref) async {
  final extras = audioHandler.currentExtras;
  await showAppSheet(
    useRootNavigator: true,
    context: context,
    showDragHandle: true,
    builder: (ctx) {
      void set(Duration? d, {bool afterTrack = false}) {
        audioHandler.setSleepTimer(d, afterTrack: afterTrack);
        Navigator.pop(ctx);
      }

      return SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: const Text('Sleep timer'),
                subtitle: extras.sleepAt != null
                    ? Text('Stops at ${TimeOfDay.fromDateTime(extras.sleepAt!).format(ctx)}')
                    : extras.sleepAfterTrack
                    ? const Text('Stops after this song')
                    : null,
              ),
              for (final m in [5, 10, 15, 30, 45, 60, 90])
                ListTile(
                  leading: const Icon(Icons.timer_outlined),
                  title: Text('$m minutes'),
                  onTap: () => set(Duration(minutes: m)),
                ),
              ListTile(
                leading: const Icon(Icons.music_off_outlined),
                title: const Text('End of this song'),
                onTap: () => set(null, afterTrack: true),
              ),
              if (extras.sleepAt != null || extras.sleepAfterTrack)
                ListTile(leading: const Icon(Icons.close), title: const Text('Turn off'), onTap: () => set(null)),
            ],
          ),
        ),
      );
    },
  );
}

/// Sound panel: output device, system volume, boost, speed and pitch, equalizer, ReplayGain, mono/balance. In a
/// browser what a page can set: the speed and ReplayGain.
Future<void> showSoundPanel(BuildContext context, WidgetRef ref) async {
  var (vol, maxVol) = can.deviceSound ? await AudioDevice.volume() : (0, 1);
  var output = await AudioDevice.output();
  if (!context.mounted) return;
  final noPitch = desktopEffectMissing('pitch'), noSkipSilence = desktopEffectMissing('skipSilence');
  await showAppSheet(
    useRootNavigator: true,
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => Consumer(
      builder: (ctx, ref, _) {
        final s = ref.watch(settingsProvider);
        final n = ref.read(settingsProvider.notifier);
        final t = Theme.of(ctx).textTheme;
        final cs = Theme.of(ctx).colorScheme;
        return StatefulBuilder(
          builder: (ctx, set) {
            Widget label(String text) => Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
              child: Text(text, style: t.labelLarge?.copyWith(color: cs.onSurfaceVariant)),
            );
            return SafeArea(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                      child: Text('Sound', style: t.titleLarge),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Material(
                        color: cs.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(16),
                        child: ListTile(
                          leading: Icon(switch (output.$2) {
                            'bluetooth' => Icons.bluetooth_audio_rounded,
                            'headphones' => Icons.headphones_rounded,
                            'tv' => Icons.tv_rounded,
                            _ => Icons.speaker_rounded,
                          }, color: cs.primary),
                          title: Text(output.$1),
                          subtitle: const Text('Playing on'),
                          trailing: !can.deviceSound ? null : FilledButton.tonal(
                            onPressed: () async {
                              if (isDesktop) {
                                final id = await pickOutputDevice(ctx);
                                if (id != null) await setDesktopDevice(id);
                                output = await AudioDevice.output();
                                set(() {});
                                return;
                              }
                              await AudioDevice.showOutputSwitcher();
                              await Future.delayed(const Duration(seconds: 2));
                              output = await AudioDevice.output();
                              set(() {});
                            },
                            child: const Text('Change'),
                          ),
                        ),
                      ),
                    ),
                    if (can.deviceSound) label('Volume'),
                    if (can.deviceSound) Row(
                      children: [
                        const SizedBox(width: 12),
                        const Icon(Icons.volume_down_rounded),
                        Expanded(
                          child: Semantics(label: 'Volume', child: Slider(
                            value: vol.toDouble().clamp(0, maxVol.toDouble()),
                            max: maxVol.toDouble(),
                            divisions: maxVol,
                            onChanged: (v) {
                              set(() => vol = v.round());
                              AudioDevice.setVolume(vol);
                            },
                          )),
                        ),
                        const Icon(Icons.volume_up_rounded),
                        const SizedBox(width: 12),
                      ],
                    ),
                    label('Speed  ${s.speed.toStringAsFixed(2)}×'),
                    Slider(value: s.speed, min: 0.5, max: 2.0, divisions: 30, onChanged: (v) => n.update({'speed': v})),
                    if (can.deviceSound) label('Pitch  ${s.pitch.toStringAsFixed(2)}×'),
                    if (can.deviceSound) Slider(
                      value: s.pitch,
                      min: 0.5,
                      max: 2.0,
                      divisions: 30,
                      onChanged: noPitch != null ? null : (v) => n.update({'pitch': v}),
                    ),
                    if (can.deviceSound && noPitch != null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                        child: Text(noPitch, style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
                      ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Wrap(
                        spacing: 8,
                        children: [
                          ActionChip(
                            label: Text(can.deviceSound ? 'Reset speed & pitch' : 'Reset speed'),
                            onPressed: () => n.update({'speed': 1.0, 'pitch': 1.0}),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Divider(),
                    if (can.deviceSound) ListTile(
                      leading: const Icon(Icons.equalizer_rounded),
                      title: const Text('Equalizer'),
                      subtitle: Text(s.eqEnabled ? 'On' : 'Off'),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () {
                        Navigator.pop(ctx);
                        context.push('/equalizer');
                      },
                    ),
                    SwitchListTile(
                      secondary: const Icon(Icons.graphic_eq_rounded),
                      title: const Text('Even out loudness'),
                      subtitle: const Text('ReplayGain: songs play at the same volume'),
                      value: s.replayGain != ReplayGainMode.off,
                      onChanged: (v) =>
                          n.update({'replayGain': v ? ReplayGainMode.auto.name : ReplayGainMode.off.name}),
                    ),
                    if (can.deviceSound) SwitchListTile(
                      secondary: const Icon(Icons.fast_forward_rounded),
                      title: const Text('Skip silence'),
                      subtitle: noSkipSilence != null ? Text(noSkipSilence) : null,
                      value: s.skipSilence && noSkipSilence == null,
                      onChanged: noSkipSilence != null ? null : (v) => n.update({'skipSilence': v}),
                    ),
                    if (can.deviceSound) ListTile(
                      leading: const Icon(Icons.surround_sound_rounded),
                      title: Text(isDesktop ? 'Sound settings' : 'Mono audio and left/right balance'),
                      subtitle: Text(isDesktop
                          ? '${Platform.isWindows ? 'Windows\'' : 'KDE\'s'} volume, devices and balance (they apply to every app)'
                          : 'Android\'s audio settings (they apply to every app)'),
                      trailing: const Icon(Icons.open_in_new_rounded, size: 18),
                      onTap: () => AudioDevice.openSettings(isDesktop ? 'sound' : 'accessibility'),
                    ),
                    if (can.deviceSound) ListTile(
                      leading: const Icon(Icons.bluetooth_rounded),
                      title: const Text('Bluetooth devices'),
                      trailing: const Icon(Icons.open_in_new_rounded, size: 18),
                      onTap: () => AudioDevice.openSettings('bluetooth'),
                    ),
                    const SizedBox(height: 12),
                  ],
                ),
              ),
            );
          },
        );
      },
    ),
  );
}

/// Desktop: choose where the sound plays (the sound server's devices). The chosen id, or null.
Future<String?> pickOutputDevice(BuildContext context) {
  final devices = currentOutputDevices();
  final now = desktopDevice;
  return showDialog<String>(
    context: context,
    useRootNavigator: true,
    builder: (ctx) => SimpleDialog(
      title: const Text('Play on'),
      children: [
        for (final d in devices)
          ListTile(
            leading: Icon(switch (d.kind) {
              'bluetooth' => Icons.bluetooth_audio_rounded,
              'headphones' => Icons.headphones_rounded,
              'tv' => Icons.tv_rounded,
              _ => Icons.speaker_rounded,
            }),
            title: Text(d.name),
            trailing: d.id == now ? const Icon(Icons.check_rounded) : null,
            onTap: () => Navigator.pop(ctx, d.id),
          ),
        if (devices.length <= 1)
          const Padding(
            padding: EdgeInsets.fromLTRB(24, 8, 24, 8),
            child: Text('Other devices show up here once a song has started.'),
          ),
      ],
    ),
  );
}

/// Synced lyrics follow the song (tap a line to jump there); plain lyrics just scroll.
class LyricsView extends ConsumerStatefulWidget {
  const LyricsView({super.key, required this.song, this.compact = false});
  final bool compact; // under the cover: smaller words, less padding
  final Song song;
  @override
  ConsumerState<LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends ConsumerState<LyricsView> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  final _keys = <int, GlobalKey>{};
  int _current = -1;
  Duration _at = Duration.zero; // where the song was at the last look
  bool _byHand = false; // you scrolled the words yourself: they stay there until the sung line is near, or you jump
  // translated / romanized second lines: stays on from song to song
  String _mode = prefs.getString('lyricsTranslate') ?? 'off';

  void _setMode(String m) {
    setState(() => _mode = _mode == m ? 'off' : m);
    prefs.setString('lyricsTranslate', _mode);
  }

  /// Bring line [i] into view. The list only has the lines near the screen, so for one far off (lyrics opened well
  /// into a song, a long jump) it first goes to about where that line is, going by the lines it has.
  void _follow(int i, [int tries = 10]) {
    if (!mounted || i != _current || !_scroll.hasClients) return;
    final ctx = _keys[i]?.currentContext;
    if (ctx != null) {
      _byHand = false;
      Scrollable.ensureVisible(ctx, alignment: 0.4, duration: motion(context, const Duration(milliseconds: 300)));
      return;
    }
    if (_byHand || i < 0 || tries == 0) return;
    int? first, last;
    var top = 0.0, bottom = 0.0; // of the lines it has, in the list
    for (final e in _keys.entries) {
      final box = e.value.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.hasSize) continue;
      final at = RenderAbstractViewport.of(box).getOffsetToReveal(box, 0).offset;
      if (first == null || e.key < first) (first, top) = (e.key, at);
      if (last == null || e.key > last) (last, bottom) = (e.key, at + box.size.height);
    }
    if (first == null || last == null) return;
    final line = (bottom - top) / (last - first + 1), p = _scroll.position;
    final to = i > last ? bottom + (i - last - 1) * line : top - (first - i) * line;
    _scroll.jumpTo((to - p.viewportDimension * 0.4).clamp(p.minScrollExtent, p.maxScrollExtent));
    WidgetsBinding.instance.addPostFrameCallback((_) => _follow(i, tries - 1));
  }

  /// The Translate / Romanize chips over the words, and why there's no translation when there isn't.
  Widget _translateBar(Lyrics l, AsyncValue<LyricsTranslation>? tr) {
    if (isLocalFileId(widget.song.id)) return const SizedBox.shrink(); // private: Libretto would send them to the server
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final busy = tr?.isLoading ?? false;
    final v = tr?.value;
    final target = lyricsTargetLanguage(ref.watch(settingsProvider).lyricsLanguage);
    final lang = lyricsLanguages[target];
    final song = widget.song, texts = l.lines.map((e) => e.text);
    final translatable = !lyricsAlreadyIn(texts, target, title: song.title, artist: song.artist);
    final note = v == null
        ? null
        : v.error != null
        ? lyricsTranslationProblem(v.error)
        : v.same
        ? (_mode == 'romanize' ? 'Already in the Latin alphabet' : 'Already in $lang')
        : null;
    Widget spinner() => const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2));
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            children: [
              if (translatable)
                FilterChip(
                  avatar: busy && _mode == 'translate' ? spinner() : const Icon(Icons.translate_rounded, size: 18),
                  label: Text('Libretto · Translate into $lang'),
                  selected: _mode == 'translate',
                  showCheckmark: false,
                  onSelected: (_) => _setMode('translate'),
                ),
              if (needsRomanizing(texts, title: song.title, artist: song.artist))
                FilterChip(
                  avatar: busy && _mode == 'romanize' ? spinner() : const Icon(Icons.abc_rounded, size: 18),
                  label: const Text('Romanize'),
                  selected: _mode == 'romanize',
                  showCheckmark: false,
                  onSelected: (_) => _setMode('romanize'),
                ),
            ],
          ),
          if (busy)
            Text('Libretto is translating on your server; the first time takes a moment',
                style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
          if (note != null) Text(note, style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final lyrics = ref.watch(lyricsProvider(widget.song.id));
    final pos = ref.watch(positionProvider).value?.position ?? Duration.zero;
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    if ((pos - _at).abs() > const Duration(seconds: 3)) _byHand = false; // you jumped in the song
    _at = pos;
    return lyrics.when(
      loading: () {
        _current = -1; // the list starts at the top again
        _byHand = false;
        return const Center(child: CircularProgressIndicator());
      },
      error: (e, _) => Center(child: Text('$e')),
      data: (l) {
        if (l.isEmpty) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('No lyrics for this song'),
                const SizedBox(height: 8),
                TextButton.icon(
                  icon: const Icon(Icons.search_rounded),
                  label: const Text('Search lyrics'),
                  onPressed: () => showChooseLyrics(context, ref, widget.song),
                ),
              ],
            ),
          );
        }
        final song = widget.song, texts = l.lines.map((e) => e.text);
        final target = lyricsTargetLanguage(ref.watch(settingsProvider).lyricsLanguage);
        // already in that language (going by most lines): not sent to be translated
        final skip = _mode == 'translate' && lyricsAlreadyIn(texts, target, title: song.title, artist: song.artist);
        final tr = _mode == 'off' || skip || isLocalFileId(song.id)
            ? null
            : ref.watch(lyricsTranslationProvider(
                (id: song.id, romanize: _mode == 'romanize', text: linesToTranslate(texts, title: song.title, artist: song.artist)),
              ));
        final second = tr?.value;
        var cur = -1;
        if (l.synced) {
          for (var i = 0; i < l.lines.length; i++) {
            if ((l.lines[i].start ?? Duration.zero) <= pos) cur = i;
          }
          if (cur != _current) {
            _current = cur;
            WidgetsBinding.instance.addPostFrameCallback((_) => _follow(cur));
          }
        }
        return ShaderMask(
          shaderCallback: (r) => const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Colors.transparent, Colors.white, Colors.white, Colors.transparent],
            stops: [0, 0.08, 0.92, 1],
          ).createShader(r),
          blendMode: BlendMode.dstIn,
          child: NotificationListener<UserScrollNotification>(onNotification: (n) {
            if (n.direction != ScrollDirection.idle) _byHand = true;
            return false;
          }, child: ListView.builder(
            controller: _scroll,
            padding: EdgeInsets.symmetric(horizontal: 24, vertical: widget.compact ? 20 : 48),
            itemCount: l.lines.length + 2,
            itemBuilder: (_, row) {
              if (row == 0) return _translateBar(l, tr);
              final i = row - 1;
              if (i == l.lines.length) {
                return Padding(
                  padding: const EdgeInsets.only(top: 24),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          l.source.isEmpty ? 'Lyrics from your server' : 'Lyrics from ${l.source}',
                          style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ),
                      TextButton(
                        onPressed: () => showChooseLyrics(context, ref, widget.song),
                        child: const Text('Wrong lyrics?'),
                      ),
                    ],
                  ),
                );
              }
              final line = l.lines[i];
              final active = l.synced && i == cur;
              return InkWell(
                key: _keys.putIfAbsent(i, GlobalKey.new),
                onTap: line.start == null ? null : () => audioHandler.seek(line.start!),
                // hold a line: a picture of it to share (lyric_card.dart)
                onLongPress: line.text.trim().isEmpty ? null : () => showLyricCard(context, widget.song, l.lines, i),
                // more room between lines than inside a line that wraps, so a wrapped line reads as one
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      AnimatedDefaultTextStyle(
                        duration: motion(context, const Duration(milliseconds: 200)),
                        style: (l.synced ? (widget.compact ? t.titleMedium! : t.titleLarge!) : t.bodyLarge!).copyWith(
                          color: !l.synced || active ? cs.onSurface : cs.onSurface.withValues(alpha: 0.45),
                          fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                          height: 1.2,
                        ),
                        child: Text(line.text.isEmpty ? '♪' : line.text),
                      ),
                      // the translation / romanization, muted under the line
                      if (second?.under(i, line.text) case final u?)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            u,
                            style: (widget.compact ? t.bodyMedium : t.bodyLarge)?.copyWith(
                              color: cs.onSurfaceVariant.withValues(alpha: active || !l.synced ? 0.9 : 0.55),
                              fontStyle: FontStyle.italic,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          )),
        );
      },
    );
  }
}

/// Pick lyrics by hand from every online source (remembered for this song).
Future<void> showChooseLyrics(BuildContext context, WidgetRef ref, Song song) => showAppSheet(
  useRootNavigator: true,
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (_) => FractionallySizedBox(heightFactor: 0.85, child: _ChooseLyrics(song)),
);

class _ChooseLyrics extends ConsumerStatefulWidget {
  const _ChooseLyrics(this.song);
  final Song song;
  @override
  ConsumerState<_ChooseLyrics> createState() => _ChooseLyricsState();
}

class _ChooseLyricsState extends ConsumerState<_ChooseLyrics> {
  late final _title = TextEditingController(text: widget.song.title);
  late final _artist = TextEditingController(text: widget.song.artist);
  late Future<List<LyricsCandidate>> _results = searchLyrics(widget.song.title, widget.song.artist);

  @override
  void dispose() {
    _title.dispose();
    _artist.dispose();
    super.dispose();
  }

  void _search() => setState(() => _results = searchLyrics(_title.text.trim(), _artist.text.trim()));

  void _choose(String? key) {
    pickLyrics(widget.song.id, key);
    ref.invalidate(lyricsProvider(widget.song.id));
    Navigator.pop(context);
  }

  String _len(int? s) => s == null ? '' : ' · ${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final picked = pickedLyrics(widget.song.id);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Row(
              children: [
                Expanded(child: Text('Choose lyrics', style: t.titleLarge)),
                if (picked != null) TextButton(onPressed: () => _choose(null), child: const Text('Back to automatic')),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _title,
                    decoration: const InputDecoration(labelText: 'Title', isDense: true),
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => _search(),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _artist,
                    decoration: const InputDecoration(labelText: 'Artist', isDense: true),
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => _search(),
                  ),
                ),
                IconButton(tooltip: 'Search', icon: const Icon(Icons.search_rounded), onPressed: _search),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: FutureBuilder<List<LyricsCandidate>>(
              future: _results,
              builder: (_, snap) {
                if (snap.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                final list = snap.data ?? const <LyricsCandidate>[];
                if (list.isEmpty) return const Center(child: Text('Nothing found. Try a shorter title.'));
                return ListView(
                  children: [
                    for (final c in list)
                      ListTile(
                        selected: c.key == picked,
                        leading: Icon(c.synced ? Icons.lyrics_rounded : Icons.notes_rounded),
                        title: Text(c.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                          '${c.artist}${_len(c.seconds)} · ${lyricsSourceNames[c.source] ?? c.source}'
                          '${c.synced ? ' · synced' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                        ),
                        onTap: () => _choose(c.key),
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class QueueScreen extends ConsumerWidget {
  const QueueScreen({super.key, this.embedded = false, this.onClose});
  final bool embedded; // in the desktop's side panel: no back button
  final VoidCallback? onClose; // the side panel's » (hides it)
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(queueProvider);
    final current = ref.watch(playbackStateProvider).value?.queueIndex ?? 0;
    final songs = audioHandler.songs;
    final online = ref.watch(repoProvider).online;
    final remaining = songs.skip(current).fold<int>(0, (n, s) => n + (s.duration ?? 0));
    // Next in queue: the songs you added yourself, right after the playing one (rows current+1 to queuedEnd-1)
    var queuedEnd = current + 1;
    while (queuedEnd < songs.length && audioHandler.isQueued(songs[queuedEnd].id)) {
      queuedEnd++;
    }
    final hasQueued = queuedEnd > current + 1;
    // the whole window on a desktop: the buttons go in the column with the songs, not at the window's far edge
    final inColumn = isDesktop && !embedded;
    final actions = <Widget>[
      if (online && songs.isNotEmpty)
        IconButton(
          tooltip: 'Save as playlist',
          icon: const Icon(Icons.playlist_add),
          // autoplay's songs aren't yours: they're left out
          onPressed: () => addToPlaylist(context, ref, songs.where((s) => !audioHandler.isAutoplay(s.id)).toList()),
        ),
      IconButton(
        tooltip: 'Clear',
        icon: const Icon(Icons.clear_all),
        onPressed: () async {
          if (await confirm(context, 'Clear the queue?', 'This stops playback.', ok: 'Clear')) {
            await audioHandler.clearQueue();
            if (context.mounted && !embedded) context.pop();
          }
        },
      ),
    ];
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: !embedded,
        // the desktop's side panel: the same small header as Now playing and Lyrics (», title, buttons)
        leading: embedded && onClose != null
            ? IconButton(
                tooltip: 'Hide the queue',
                icon: const Icon(Icons.keyboard_double_arrow_right_rounded, size: 20),
                onPressed: onClose,
              )
            : null,
        centerTitle: embedded ? true : null,
        toolbarHeight: embedded ? 60 : null,
        titleTextStyle: embedded ? Theme.of(context).textTheme.titleSmall : null,
        title: PageTitle('Queue · ${nSongs(songs.length)}', short: 'Queue'),
        actions: inColumn ? null : actions,
      ),
      // the whole window (the full-screen player's Queue on a desktop): a readable column, not rows 1,500 px wide
      body: DesktopColumn(
        on: !embedded,
        child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Row(
              children: [
                Text('${formatDuration(remaining)} left', style: Theme.of(context).textTheme.bodySmall),
                const Spacer(),
                Consumer(
                  builder: (ctx, ref, _) {
                    final on = ref.watch(settingsProvider.select((s) => s.autoplay));
                    return FilterChip(
                      avatar: const Icon(Icons.all_inclusive, size: 16),
                      label: const Text('Autoplay'),
                      tooltip: 'When what you play runs out, keep going with songs like it',
                      selected: on,
                      onSelected: (v) => ref.read(settingsProvider.notifier).update({'autoplay': v}),
                    );
                  },
                ),
                if (inColumn) ...[const SizedBox(width: 8), ...actions],
              ],
            ),
          ),
          Expanded(
            child: ReorderableListView.builder(
              itemCount: songs.length,
              buildDefaultDragHandles: false,
              onReorder: (a, b) {
                if (b > a) b--;
                audioHandler.moveQueueItem(a, b);
              },
              itemBuilder: (_, i) {
                final s = songs[i];
                // autoplay's songs come under their own heading, apart from what you chose; the songs you added
                // yourself under Next in queue, and the rest of what's playing under Next from …
                final auto = audioHandler.isAutoplay(s.id);
                final headings = <Widget>[
                  if (hasQueued && i == current + 1) const _NextInQueueHeading(),
                  if (hasQueued && i == queuedEnd && !auto) const _NextFromHeading(),
                  if (auto && (i == 0 || !audioHandler.isAutoplay(songs[i - 1].id))) _AutoplayHeading(dim: i < current),
                ];
                final tile = Dismissible(
                  key: ValueKey('q-$i-${s.id}'),
                  direction: DismissDirection.endToStart,
                  background: Container(
                    color: Theme.of(context).colorScheme.errorContainer,
                    alignment: Alignment.centerRight,
                    padding: const EdgeInsets.only(right: 24),
                    child: const Icon(Icons.remove_circle_outline),
                  ),
                  onDismissed: (_) => audioHandler.removeQueueItemAt(i),
                  child: Opacity(
                    opacity: i < current ? 0.5 : 1,
                    child: SongTile(
                      s,
                      queueIndex: i,
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // Automix: each song's tempo, when the server has measured it
                          if (ref.watch(settingsProvider.select((x) => x.automix)) && audioHandler.bpmOf(s.id) != null)
                            Text('${audioHandler.bpmOf(s.id)!.round()} BPM',
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
                          ReorderableDragStartListener(
                            index: i,
                            child: const Padding(padding: EdgeInsets.all(12), child: Icon(Icons.drag_handle)),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
                if (headings.isEmpty) return tile;
                return Column(
                  key: ValueKey('qh-$i-${s.id}'),
                  mainAxisSize: MainAxisSize.min,
                  children: [...headings, tile],
                );
              },
            ),
          ),
        ],
      ),
      ),
    );
  }
}

/// "Autoplay · Songs like …" (the player's top line while autoplay plays).
String autoplayLabel() {
  final seed = audioHandler.autoplaySeed;
  return seed == null ? 'Autoplay' : 'Autoplay · Songs like ${seed.title}';
}

/// The heading over the songs you added yourself (Play next, Add to queue), with a way to clear just them.
class _NextInQueueHeading extends StatelessWidget {
  const _NextInQueueHeading();
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 0),
      child: Row(
        children: [
          Icon(Icons.queue_music, size: 18, color: cs.primary),
          const SizedBox(width: 10),
          Expanded(child: Text('Next in queue', style: t.titleSmall)),
          // only these songs (the bar's Clear empties the whole queue and stops)
          Tooltip(
            message: 'Take out the songs you added',
            child: TextButton(onPressed: () => audioHandler.clearQueued(), child: const Text('Clear')),
          ),
        ],
      ),
    );
  }
}

/// The heading over the rest of what's playing, after the songs you added: "Next from" the album or playlist.
class _NextFromHeading extends StatelessWidget {
  const _NextFromHeading();
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final radio = audioHandler.radioSeed;
    final name = radio != null ? 'Song radio · ${radio.title}' : audioHandler.playContext?.name ?? '';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
      child: Row(
        children: [
          Icon(Icons.album_outlined, size: 18, color: cs.onSurfaceVariant),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              name.isEmpty ? 'Next up' : 'Next from $name',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: t.titleSmall,
            ),
          ),
        ],
      ),
    );
  }
}

/// The heading over autoplay's songs in the queue.
class _AutoplayHeading extends StatelessWidget {
  const _AutoplayHeading({this.dim = false});
  final bool dim;
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final seed = audioHandler.autoplaySeed;
    return Opacity(
      opacity: dim ? 0.5 : 1,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
        child: Row(
          children: [
            Icon(Icons.all_inclusive, size: 18, color: cs.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Autoplay', style: t.titleSmall),
                  Text(
                    seed == null ? 'Songs like what you just played' : 'Songs like ${seed.title} and what you just played',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
