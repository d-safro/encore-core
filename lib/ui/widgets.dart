import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import '../core/host.dart';
import '../core/platform.dart';
import 'dart:ui';

import 'package:crypto/crypto.dart';

import 'package:audio_service/audio_service.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show SliverConstraints, SliverGridLayout, SliverGridRegularTileLayout;
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter_cache_manager/flutter_cache_manager.dart' show BaseCacheManager;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:go_router/go_router.dart';

import '../core/appearance.dart';
import '../core/settings.dart';
import '../data/account.dart';
import '../data/cover_cache.dart';
import '../data/saved_covers.dart';
import '../data/library.dart';
import '../data/local_files.dart' show isLocalFileId;
import '../data/models.dart';
import '../data/my_library.dart';
import '../data/online_art.dart';
import '../playback/handler.dart';
import '../playback/skip.dart' show skipLabel;
import 'actions.dart';
import 'state.dart';

/// Artwork: the server's cover, cached; if the server has none, one found online (iTunes / Deezer).
/// Give [artist] + [album] (or [artistImage] for a person) so the online lookup knows what to find.
class Cover extends ConsumerWidget {
  const Cover(
    this.coverArt, {
    super.key,
    this.size = 56,
    this.radius = 10,
    this.icon = Icons.album_outlined,
    this.circle = false,
    this.artist = '',
    this.album = '',
    this.artistImage = false,
    this.smudge = false,
  });
  final String coverArt, artist, album;
  final double size, radius;
  final IconData icon;
  final bool circle, artistImage;

  /// The picture as a smudge of its colours: read a few dots wide and stretched over its space, which
  /// smooths it out with no blur to compute (ArtBackdrop's soft kind).
  final bool smudge;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (size.isFinite) return _build(context, ref, size);
    // a cover that fills its space: size it to that space, so a grid card fetches a card-sized picture
    return LayoutBuilder(
      builder: (ctx, box) {
        final w = box.maxWidth.isFinite ? box.maxWidth : MediaQuery.sizeOf(ctx).width;
        return _build(ctx, ref, w, fill: true);
      },
    );
  }

  Widget _build(BuildContext context, WidgetRef ref, double side, {bool fill = false}) {
    final c = ref.watch(clientProvider);
    final cs = Theme.of(context).colorScheme;
    final placeholder = Container(
      color: cs.surfaceContainerHigh,
      alignment: Alignment.center,
      child: Icon(icon, color: cs.onSurfaceVariant.withValues(alpha: 0.6), size: (side * 0.4).clamp(16, 64)),
    );
    final canLookUp = artist.isNotEmpty && (artistImage || album.isNotEmpty);
    Widget online() => canLookUp
        ? _OnlineCover(artistImage ? 'artist' : 'album', artist, album, placeholder, smudge: smudge)
        : placeholder;
    final shown = (side * MediaQuery.devicePixelRatioOf(context)).round();
    final px = smudge ? smudgeDots : shown;
    final bucket = coverBucket(px);
    final quality = smudge ? FilterQuality.high : FilterQuality.medium; // (medium is what pictures get anyway)
    final Widget img;
    if (coverArt.startsWith('http')) {
      // a picture from elsewhere (an audiobook's, from Audiobookshelf)
      img = CachedNetworkImage(
        imageUrl: coverArt,
        fit: BoxFit.cover,
        width: fill ? null : side,
        height: fill ? null : side,
        memCacheWidth: px,
        filterQuality: smudge ? FilterQuality.high : FilterQuality.low,
        errorWidget: (_, _, _) => placeholder,
        placeholder: (_, _) => placeholder,
      );
    } else if (coverArt.startsWith('file:')) {
      // your own playlist picture, kept on the phone
      img = Image.file(
        File(coverArt.substring(5)),
        fit: BoxFit.cover,
        width: fill ? null : side,
        height: fill ? null : side,
        cacheWidth: px,
        filterQuality: quality,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => placeholder,
      );
    } else if (coverArt.isEmpty || c == null) {
      img = online();
    } else {
      final key = '${c.creds.base}|$coverArt|$bucket';
      // already looked up this session: draw it straight away (no placeholder flash when scrolling back)
      final known = _coverMemo.containsKey(key);
      final AsyncValue<File?> file = known
          ? AsyncData(_coverMemo[key])
          : ref.watch(_serverCoverProvider((coverArt, bucket)));
      img = switch (file) {
        AsyncData(:final value) when value != null => Image.file(
          value,
          fit: BoxFit.cover,
          width: fill ? null : side,
          height: fill ? null : side,
          cacheWidth: px,
          filterQuality: quality,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => online(),
        ),
        AsyncLoading() => placeholder,
        _ => online(),
      };
    }
    final box = fill ? SizedBox.expand(child: img) : SizedBox(width: side, height: side, child: img);
    if (circle) return ClipOval(child: box);
    return ClipRRect(borderRadius: BorderRadius.circular(AppLook.of(context).r(radius)), child: box);
  }
}

/// How many dots wide a smudged cover is read (see [Cover.smudge]).
const smudgeDots = 24;

/// The sizes covers are asked for and cached at, smallest first.
const coverBuckets = [200, 500, 1000];

/// The size a cover shown [px] pixels wide is asked for.
int coverBucket(int px) => coverBuckets.firstWhere((b) => px <= b, orElse: () => coverBuckets.last);

const _placeholderLength = noCoverLength; // Navidrome's "no cover" image (cover_cache.dart)
const _placeholderMd5 = noCoverMd5;

/// Covers already resolved this session (file, or null for "the server has none"), newest last.
final _coverMemo = <String, File?>{};

/// After the picture cache is emptied.
void forgetCovers() {
  _coverMemo.clear();
  _rechecked.clear(); // and every cover shown is asked about again
}
void _remember(String key, File? f) {
  _coverMemo.remove(key);
  _coverMemo[key] = f;
  if (_coverMemo.length > 3000) _coverMemo.remove(_coverMemo.keys.first);
}

Future<File?> _checked(File f) async {
  final len = await f.length();
  if (len < 64) return null;
  if (len == _placeholderLength && md5.convert(await f.readAsBytes()).toString() == _placeholderMd5) return null;
  final head = await f.openRead(0, 1).first;
  if (head.isNotEmpty && head.first == 0x7B) return null; // '{': an error message, not an image
  return f;
}

/// How long a cover on the device is shown before the server is asked whether it has changed.
const coverRecheck = Duration(days: 1);
final _rechecked = <String, DateTime>{}; // when each cover was last asked about in this run (or is being asked)

/// Asks the server for a cover shown from the device again, when the device's copy was last checked more than
/// [every] ago (the cache entry's age; a copy kept with the downloads counts as unchecked until there's one).
/// The answer is stored as the cache entry either way, so it's asked about once a day at most. Returns the new
/// picture when it differs from [shown], else null. A server's own ids stay the same when a cover is replaced
/// (Conductor's do; Navidrome's changed with the file), so without this the old picture showed for good.
@visibleForTesting
Future<File?> recheckCover(
  BaseCacheManager cache,
  String key,
  Uri url,
  File shown, {
  Duration every = coverRecheck,
}) async {
  final hit = await cache.getFileFromCache(key);
  if (hit != null && DateTime.now().difference(await hit.file.lastModified()) < every) return null;
  final r = await http.get(url).timeout(const Duration(seconds: 20));
  final bytes = r.bodyBytes;
  // only a real picture replaces the one shown: not an error, nor "no cover" while the server has trouble
  if (r.statusCode != 200 || bytes.length < 64 || bytes.first == 0x7B || isNoCover(bytes)) return null;
  final same = md5.convert(bytes) == md5.convert(await shown.readAsBytes());
  final f = await cache.putFile(key, bytes, key: key, fileExtension: 'jpg');
  return same ? null : f;
}

/// The picture of cover [id] that the picture cache has at another size than [size] (the largest there is),
/// for when there's no server and nothing at [size]: a list showed it small, and now its page wants it large.
/// It isn't remembered as the picture for [size]: once there's a server again, the right one is fetched.
@visibleForTesting
Future<File?> coverAtOtherSize(BaseCacheManager cache, String server, String id, int size) async {
  try {
    for (final other in coverBuckets.reversed) {
      if (other == size) continue;
      final hit = await cache.getFileFromCache('$server|$id|$other');
      final f = hit == null ? null : await _checked(hit.file);
      if (f != null) return f;
    }
  } catch (_) {}
  return null;
}

/// The server's cover as a cached file, or null when the server has no real picture. A picture on the
/// device is shown as it is, and a missing one fetched (never while offline); once a day the server is asked
/// in the background whether a shown picture has changed (see [recheckCover]), and a new one shows right away.
final _serverCoverProvider = FutureProvider.autoDispose.family<File?, (String, int)>((ref, k) async {
  final c = ref.watch(clientProvider);
  if (c == null) return null;
  final offline = ref.watch(offlineProvider);
  // the URL carries a fresh login token each time; the cache key is what identifies the picture
  final key = '${c.creds.base}|${k.$1}|${k.$2}';
  final cache = coverCache;
  // the copy kept with the downloads: used when there's no server, or when it's big enough anyway
  final kept = savedCovers?.best(c.creds.base, k.$1, k.$2);
  File? fallback() {
    final f = kept?.$1;
    if (f != null) _remember(key, f);
    return f;
  }

  // with no server and nothing at this size: the picture at another size, when the picture cache has one
  Future<File?> otherSize() => coverAtOtherSize(cache, c.creds.base, k.$1, k.$2);

  // in the background: has the server's picture changed since this one? Then it's shown instead (and kept
  // with the downloads, so it's the new one offline too)
  void recheck(File shown) {
    final now = DateTime.now(), last = _rechecked[key];
    if (offline || (last != null && now.difference(last) < coverRecheck)) return;
    _rechecked[key] = now;
    unawaited(() async {
      try {
        final f = await recheckCover(cache, key, c.coverUrl(k.$1, size: k.$2), shown);
        if (f == null) return;
        final saved = savedCovers;
        if (kept != null && saved != null) {
          for (final size in SavedCovers.sizes) {
            final r = await http.get(c.coverUrl(k.$1, size: size)).timeout(const Duration(seconds: 20));
            if (r.statusCode == 200) await saved.save(c.creds.base, k.$1, size, r.bodyBytes);
          }
        }
        await FileImage(shown).evict();
        _remember(key, f);
        if (ref.mounted) ref.invalidateSelf();
      } catch (_) {
        _rechecked.remove(key); // network trouble: asked again next time it's shown
      }
    }());
  }

  try {
    final hit = await cache.getFileFromCache(key);
    if (hit != null) {
      final f = await _checked(hit.file);
      // a real picture is shown as it is (and checked once a day). Navidrome's "no picture" is asked about again
      // after 6 hours, and anything else (an error the server sent while it had trouble) right away: one bad
      // moment mustn't hide a cover for good.
      final noCover = f == null && await hit.file.length() == _placeholderLength;
      final fresh = DateTime.now().difference(await hit.file.lastModified()) < const Duration(hours: 6);
      if (f != null) {
        _remember(key, f);
        recheck(f);
        return f;
      }
      if (offline) return fallback() ?? await otherSize();
      if (noCover && fresh) {
        _remember(key, null);
        return null;
      }
      await cache.removeFile(key);
    }
    if (kept != null && kept.$2 >= k.$2) {
      recheck(kept.$1);
      return fallback();
    }
    // not remembered when missing: it may be there next time we're online
    if (offline) return fallback() ?? await otherSize();
    final got = await cache.downloadFile(c.coverUrl(k.$1, size: k.$2).toString(), key: key);
    final f = await _checked(got.file);
    if (f == null && (await got.file.length()) != _placeholderLength) {
      await cache.removeFile(key); // an error message, not Navidrome's "no cover": try again next time
      return fallback();
    }
    _remember(key, f);
    return f;
  } catch (_) {
    // network trouble: a missing one isn't remembered, so it's tried again
    return fallback() ?? await otherSize();
  }
});

class _OnlineCover extends ConsumerWidget {
  const _OnlineCover(this.kind, this.artist, this.album, this.placeholder, {this.smudge = false});
  final String kind, artist, album;
  final Widget placeholder;
  final bool smudge;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final url = ref.watch(onlineArtProvider((kind, artist, album))).value;
    if (url == null) return placeholder;
    return CachedNetworkImage(
      imageUrl: url,
      cacheManager: coverCache,
      fit: BoxFit.cover,
      memCacheWidth: smudge ? smudgeDots : null,
      filterQuality: smudge ? FilterQuality.high : FilterQuality.low,
      placeholder: (_, _) => placeholder,
      errorWidget: (_, _, _) => placeholder,
    );
  }
}

/// A page's name that fades into the top bar once its header has scrolled away.
class ScrollTitle {
  final shown = ValueNotifier(false);
  Widget title(String text) => ValueListenableBuilder<bool>(
    valueListenable: shown,
    builder: (context, v, _) => AnimatedOpacity(
      opacity: v ? 1 : 0,
      duration: motion(context, const Duration(milliseconds: 180)),
      child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
    ),
  );
  Widget wrap(Widget body) => NotificationListener<ScrollUpdateNotification>(
    onNotification: (n) {
      if (n.depth == 0) shown.value = n.metrics.pixels > 280;
      return false;
    },
    child: body,
  );
}

/// For pages whose header art runs under the app bar: see-through at the top, solid once the list is
/// scrolled under it (so the back button never floats over song titles).
/// Desktop: the page's own colour, so it reads as one bar with the window's top bar above it (a lighter band
/// there looked like a second bar stacked under the first).
WidgetStateColor overArtBar(BuildContext context) {
  final cs = Theme.of(context).colorScheme;
  final c = isDesktop ? cs.surface : cs.surfaceContainer;
  return WidgetStateColor.resolveWith((s) => s.contains(WidgetState.scrolledUnder) ? c : Colors.transparent);
}

/// A blurred, darkened copy of the artwork behind a header or the player.
class ArtBackdrop extends StatelessWidget {
  const ArtBackdrop({
    super.key,
    required this.cover,
    this.artist = '',
    this.album = '',
    this.height,
    this.strength = 0.55,
    this.art,
    this.soft = false,
  });
  final String cover, artist, album;
  final double? height;
  final double strength;
  final Widget? art; // behind the header instead of the cover (Liked songs has no picture: its own colours)

  /// For a backdrop as big as a desktop window (the full-screen player): the cover as a smudge of its
  /// colours instead of a blur. A blur over the whole of a large window is heavy to draw again for every
  /// frame of what moves on top of it, and some graphics drivers draw only a band of it.
  final bool soft;
  @override
  Widget build(BuildContext context) {
    final bg = Theme.of(context).scaffoldBackgroundColor;
    // clipped: a blur paints past its box, and the header's would run on as a lighter band under the row below
    // it (the play buttons), and under the bar once the page is scrolled
    return SizedBox(
      height: height,
      width: double.infinity,
      child: ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            art ??
                (soft
                    ? Cover(cover, size: double.infinity, radius: 0, artist: artist, album: album, smudge: true)
                    : ImageFiltered(
                        imageFilter: ImageFilter.blur(sigmaX: 50, sigmaY: 50, tileMode: TileMode.decal),
                        child: Cover(cover, size: double.infinity, radius: 0, artist: artist, album: album),
                      )),
            // the fade into the page
            BigGradient(
                LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    bg.withValues(alpha: strength),
                    bg.withValues(alpha: 0.85),
                    bg,
                  ],
                  stops: const [0, 0.7, 1],
                ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A gradient over a big area (a page's header, the whole window): drawn small and stretched to its space.
/// Drawn at its own size, a renderer that counts in half-precision numbers (software rendering, and some
/// graphics drivers) loses count a short way into anything more than about 256 dots long: past that point
/// the gradient was one solid colour, so a header's picture showed as a band with a hard edge and the
/// full-screen player's backdrop as a strip along the top. Small boxes (cards, tiles) don't need this.
/// It needs a space with a size (it fills it).
class BigGradient extends StatelessWidget {
  const BigGradient(this.gradient, {super.key});
  final Gradient gradient;
  @override
  Widget build(BuildContext context) => ClipRect(
    // a hair past every side: a stretched box's edge is soft, and what's behind showed through it as a line
    child: FractionallySizedBox(
      widthFactor: 1.02,
      heightFactor: 1.02,
      child: FittedBox(
        fit: BoxFit.fill,
        child: SizedBox(
          width: 64,
          height: 64,
          child: DecoratedBox(decoration: BoxDecoration(gradient: gradient)),
        ),
      ),
    ),
  );
}

/// Builds the right thing for loading / error / data. Data that is asked for again (a heart changed, the device went
/// offline) stays up until the new data is here, so a list keeps its place; not another account's, though.
class AsyncView<T> extends ConsumerStatefulWidget {
  const AsyncView(this.value, this.builder, {super.key, this.onRetry, this.error});
  final AsyncValue<T> value;
  final Widget Function(T data) builder;
  final VoidCallback? onRetry;
  final Widget Function(Object error)? error; // instead of the usual message and Retry

  @override
  ConsumerState<AsyncView<T>> createState() => _AsyncViewState<T>();
}

class _AsyncViewState<T> extends ConsumerState<AsyncView<T>> {
  bool _up = false; // this account's data is on screen

  @override
  Widget build(BuildContext context) {
    final AsyncView(:value, :onRetry, :error) = widget;
    ref.listen(clientProvider.select((c) => (c?.creds.base, c?.creds.username)), (_, _) => setState(() => _up = false));
    if (!value.isLoading) _up = value.hasValue && !value.hasError;
    return value.when(
      skipLoadingOnReload: _up,
      data: widget.builder,
      loading: () => const Center(
        child: Padding(padding: EdgeInsets.all(32), child: CircularProgressIndicator()),
      ),
      error: (e, _) => error != null ? error(e) : Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_outlined, size: 36, color: Theme.of(context).colorScheme.onSurfaceVariant),
              const SizedBox(height: 8),
              Text('$e', textAlign: TextAlign.center),
              if (onRetry != null) TextButton(onPressed: onRetry, child: const Text('Try again')),
            ],
          ),
        ),
      ),
    );
  }
}

class LookupBadge extends StatelessWidget {
  const LookupBadge(this.state, {super.key, this.size = 16});
  final LookupState state;
  final double size;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final (icon, color, tip) = switch (state) {
      LookupState.downloading => (Icons.hourglass_top_rounded, cs.tertiary, 'Your server is getting it'),
      LookupState.failed => (Icons.error_outline, cs.error, 'No copy found'),
      _ => (Icons.cloud_download_outlined, cs.primary, 'Not in your library'),
    };
    return Tooltip(
      message: tip,
      child: Icon(icon, size: size, color: color),
    );
  }
}

/// Marks a song, album or artist that's on the server and not in your library (an account with its own library).
class NotMineBadge extends StatelessWidget {
  const NotMineBadge({super.key, this.size = 16});
  final double size;
  @override
  Widget build(BuildContext context) => Tooltip(
    message: 'On the server, not in your library',
    child: Icon(Icons.library_add_outlined, size: size, color: Theme.of(context).colorScheme.onSurfaceVariant),
  );
}

/// One song row: cover, title, artist; taps play [list] from this song; long press / ⋮ opens the menu.
/// How long an animation runs: none with Reduce animations (Appearance) or the phone's "Remove animations".
Duration motion(BuildContext context, Duration d) => MediaQuery.disableAnimationsOf(context) ? Duration.zero : d;

/// What a screen reader says for a song row.
String songSemanticsLabel(
  Song s, {
  bool current = false,
  bool downloaded = false,
  bool liked = false,
  bool available = true,
  bool mine = true,
}) =>
    [
      s.title,
      if (s.artist.isNotEmpty) s.artist,
      if (s.duration != null) formatDuration(s.duration),
      if (current) 'playing',
      if (downloaded) 'downloaded',
      if (liked) 'liked',
      if (s.isLookup) 'not in your library yet',
      if (!s.isLookup && !mine) 'on the server, not in your library',
      if (!available) 'not available offline',
    ].join(', ');

class SongTile extends ConsumerWidget {
  const SongTile(
    this.song, {
    super.key,
    this.list,
    this.index,
    this.showCover = true,
    this.showTrack = false,
    this.queueIndex,
    this.trailing,
    this.playContext,
    this.inPlaylist,
    this.onOpen,
  });
  final Song song;
  final VoidCallback? onOpen; // told when the row, or its title's link, is opened (search remembers it)
  final PlayContext? playContext; // the album / playlist this list is, for smart shuffle
  /// The playlist this row is in and where, when it's yours: its menu then has "Remove from this playlist".
  final PlaylistSpot? inPlaylist;
  final List<Song>? list;
  final int? index, queueIndex;
  final bool showCover, showTrack;
  final Widget? trailing;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current = ref.watch(mediaItemProvider.select((m) => m.value?.id == song.id));
    // only this song's part of the download state, so a download's progress doesn't redraw every row
    final (progress, onPhone) = ref.watch(
      downloadsProvider.select((d) => (d.progress[song.id], d.files.containsKey(song.id))),
    );
    final hearted = ref.hearted(song);
    // on the server and not in your library (an account with its own): marked, with a button to add it
    final mine = song.isLookup || (ref.watch(libraryMarksProvider.select((m) => m[song.id])) ?? song.inLibrary);
    final offline = ref.watch(offlineProvider);
    final available = !offline || onPhone || isLocalFileId(song.id);
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final dim = song.isLookup || !available;
    final compact = AppLook.of(context).compact;
    final VoidCallback? play = !(available || song.isLookup)
        ? null
        : () {
            onOpen?.call();
            if (queueIndex != null) {
              audioHandler.skipToQueueItem(queueIndex!);
            } else if (song.isLookup && !audioHandler.autoGet) {
              showSongMenu(context, ref, song); // ask first (the setting is off)
            } else {
              // a song you don't have plays from its list when the list has it, else on its own
              final l = list != null && list!.contains(song) ? list! : [song];
              audioHandler.playSongs(l, index: index != null && l.length > 1 ? index! : l.indexOf(song), context: playContext);
            }
          };
    void menu() => showSongMenu(context, ref, song, queueIndex: queueIndex, playlist: inPlaylist);
    // desktop: the hover highlight is a rounded row set in from the panel's edges (the content stays where it
    // was: the row's own padding is that much smaller)
    const inset = 8.0;
    final edge = isDesktop ? inset : 0.0;
    Widget tile = InkWell(
      onTap: play,
      onSecondaryTap: menu,
      onLongPress: menu,
      borderRadius: isDesktop ? BorderRadius.circular(8) : null,
      // desktop, a wide list: a table row (title and artist, album, length); else the phone's row
      child: LayoutBuilder(
        builder: (context, box) => isDesktop && queueIndex == null && trailing == null && box.maxWidth + 2 * edge >= 760
            ? _WideSongRow(song: song, current: current, dim: dim, showTrack: showTrack, showCover: showCover,
                hearted: hearted, progress: progress, onPhone: onPhone, menu: menu, mine: mine, onOpen: onOpen)
            : Padding(
        padding: EdgeInsets.fromLTRB(16 - edge, compact ? 2 : 6, isDesktop ? 0 : 4, compact ? 2 : 6),
        child: Row(
          children: [
            if (showTrack)
              SizedBox(
                width: 28,
                child: current
                    ? Icon(Icons.graphic_eq_rounded, size: 18, color: cs.primary)
                    : Text('${song.track ?? ''}', style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
              )
            else if (showCover)
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Opacity(
                  opacity: dim ? 0.55 : 1,
                  child: Cover(
                    song.coverArt,
                    size: compact ? 38 : 46,
                    radius: 8,
                    icon: Icons.music_note_outlined,
                    artist: song.artist,
                    album: song.album,
                  ),
                ),
              ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (song.isLookup)
                        Padding(padding: const EdgeInsets.only(right: 6), child: LookupBadge(song.lookup, size: 15)),
                      if (!mine) const Padding(padding: EdgeInsets.only(right: 6), child: NotMineBadge(size: 15)),
                      if (queueIndex != null && audioHandler.isSuggested(song.id))
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Tooltip(
                            message: 'Smart shuffle pick',
                            child: Icon(Icons.auto_awesome, size: 15, color: cs.primary),
                          ),
                        ),
                      Flexible(
                        child: NameLink(
                          song.title,
                          to: showTrack ? null : NameLink.albumOf(song), // the album page lists it already
                          onOpen: onOpen,
                          style: t.bodyLarge?.copyWith(
                            fontWeight: FontWeight.w500,
                            color: current ? cs.primary : (dim ? cs.onSurfaceVariant : cs.onSurface),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      if (onPhone)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: Icon(Icons.arrow_circle_down_rounded, size: 14, color: cs.primary),
                        ),
                      if (hearted)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: Icon(Icons.favorite_rounded, size: 13, color: cs.primary),
                        ),
                      if (isDesktop && !showTrack && song.artist.isNotEmpty) ...[
                        // desktop: the artist is a link
                        Flexible(
                          child: NameLink(
                            song.artist,
                            to: NameLink.artistOf(song.artistId),
                            style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                          ),
                        ),
                        Text(
                          song.duration == null ? '' : ' · ${formatDuration(song.duration)}',
                          style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ] else
                        Expanded(
                          child: Text(
                            [
                              showTrack ? '' : song.artist,
                              formatDuration(song.duration),
                            ].where((e) => e.isNotEmpty).join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            trailing ??
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (progress != null)
                      SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, value: progress > 0 ? progress : null),
                      ),
                    if (!mine && !offline && queueIndex == null)
                      IconButton(
                        tooltip: 'Add to my library',
                        icon: Icon(Icons.add_rounded, color: cs.onSurfaceVariant),
                        onPressed: () => addToMyLibrary(context, ref, [song.id], '"${song.title}"'),
                      ),
                    IconButton(
                      tooltip: 'More',
                      icon: Icon(Icons.more_horiz_rounded, color: cs.onSurfaceVariant),
                      onPressed: menu,
                    ),
                  ],
                ),
          ],
        ),
      ),
      ),
    );
    if (isDesktop) tile = Padding(padding: const EdgeInsets.symmetric(horizontal: inset), child: tile);
    // a screen reader hears the row as one item ("title, artist, length, playing, downloaded, liked") with the
    // row's buttons as actions, instead of every link and icon on its own
    tile = Semantics(
      container: true,
      button: true,
      enabled: play != null,
      excludeSemantics: trailing == null,
      label: songSemanticsLabel(song, current: current, downloaded: onPhone, liked: hearted, available: available, mine: mine),
      onTap: play,
      onLongPress: menu,
      customSemanticsActions: {
        if (!song.isLookup) CustomSemanticsAction(label: 'Play next'): () => audioHandler.playNext([song]),
        if (!isPodcastId(song.id))
          CustomSemanticsAction(label: hearted ? 'Unlike' : 'Like'): () => toggleStarSong(context, ref, song),
        if (!mine && !offline)
          const CustomSemanticsAction(label: 'Add to my library'): () =>
              addToMyLibrary(context, ref, [song.id], '"${song.title}"'),
        const CustomSemanticsAction(label: 'More options'): menu,
      },
      child: tile,
    );
    // desktop: drag songs onto the queue, Liked songs or a playlist in the sidebar
    if (isDesktop && queueIndex == null && !song.isLookup) tile = songDragSource(songs: [song], child: tile);
    return tile;
  }
}

/// Desktop: how wide a page of options (names with a switch or a button at the right) runs on a wide window.
const optionsWidth = 860.0;

/// A page's list of options, or of names with a button at the end. On a wide desktop window it keeps to
/// [optionsWidth] at the left (a switch sat a window's width from its name); the spare room is padding, so the
/// page still scrolls from anywhere over it. A phone, or a narrow window: a plain list.
class OptionsList extends StatelessWidget {
  const OptionsList({super.key, required this.children, this.bottom = 0});
  final List<Widget> children;
  final double bottom; // room under the last one
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) => ListView(
      padding: EdgeInsets.only(bottom: bottom, right: isDesktop ? math.max(0, box.maxWidth - optionsWidth) : 0),
      children: children,
    ),
  );
}

/// Desktop: a control that would stretch across a wide window (a segmented choice, a wide button) keeps a
/// sensible width, on the left in line with the page; a phone is narrow anyway, so nothing changes there.
class DesktopWidth extends StatelessWidget {
  const DesktopWidth({super.key, required this.child, this.max = 520});
  final Widget child;
  final double max;
  @override
  Widget build(BuildContext context) => isDesktop
      ? Align(alignment: Alignment.centerLeft, child: ConstrainedBox(constraints: BoxConstraints(maxWidth: max), child: child))
      : child;
}

/// Desktop: a page that would otherwise run across the whole window (a list with nothing beside it) as a centred,
/// readable column; [on] false (or a phone) leaves it as it is.
class DesktopColumn extends StatelessWidget {
  const DesktopColumn({super.key, required this.child, this.on = true, this.max = 860});
  final Widget child;
  final bool on;
  final double max;
  @override
  Widget build(BuildContext context) => isDesktop && on
      ? Center(child: ConstrainedBox(constraints: BoxConstraints(maxWidth: max), child: child))
      : child;
}

/// An artist on a shelf (similar artists, search, your top artists): a round picture with the name under it, and
/// the same rounded hover highlight as an album card.
class ArtistCircleCard extends StatelessWidget {
  const ArtistCircleCard({
    super.key,
    required this.name,
    required this.cover,
    this.onTap,
    this.subtitle,
    this.badge,
    this.size = 96,
    this.artist = '',
    this.artistImage = false,
  });
  final String name, cover, artist;
  final String? subtitle;
  final VoidCallback? onTap;
  final Widget? badge; // in the picture's corner (⬇)
  final double size;
  final bool artistImage;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    const outset = 6.0;
    // The hover box hugs the picture and the name: a shelf gives each card its whole height, so the box ran on
    // far below the name; and the room above keeps the row from cutting off its top edge. Every card's box is
    // as wide as the card, whatever the length of the name.
    return SizedBox(
      width: size + 14,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: outset),
            child: Tappable(
              onTap: onTap,
              radius: 14,
              outset: outset,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Center(
                    child: SizedBox.square(
                      dimension: size,
                      child: Stack(
                        children: [
                          Cover(cover, size: size, circle: true, icon: Icons.person_outline, artist: artist, artistImage: artistImage),
                          if (badge != null) Positioned(right: 0, top: 0, child: badge!),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    name,
                    maxLines: subtitle == null ? 2 : 1,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: t.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  if (subtitle != null)
                    Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class AlbumCard extends ConsumerWidget {
  const AlbumCard(this.album, {super.key, this.width, this.showArtist = true, this.showYear = false, this.onOpen});
  final Album album;
  final VoidCallback? onOpen; // told when it's opened or played (search remembers it)
  final double? width; // default: the card size picked in Settings → Appearance
  final bool showArtist, showYear;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    // the album's menu: a long press on the phone, a right click on the desktop
    void menu() => showAlbumMenu(context, ref, album);
    // what an album that isn't in the library (or isn't yours) says so with, in the picture's corner
    Widget corner(Widget badge) => Positioned(
      right: 6,
      top: 6,
      child: Container(
        padding: const EdgeInsets.all(5),
        decoration: BoxDecoration(color: cs.surface.withValues(alpha: 0.85), shape: BoxShape.circle),
        child: badge,
      ),
    );
    return SizedBox(
      width: width ?? AppLook.of(context).cardWidth,
      child: Tappable(
        onTap: () {
          onOpen?.call();
          context.push('/album/${album.id}');
        },
        onSecondaryTap: menu,
        onLongPress: menu,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                AspectRatio(
                  aspectRatio: 1,
                  child: Cover(
                    album.coverArt,
                    size: double.infinity,
                    radius: 14,
                    artist: album.artist,
                    album: album.name,
                  ),
                ),
                // desktop: a play button on hover, like a desktop music app
                if (isDesktop && !album.isLookup)
                  Positioned.fill(
                    child: HoverPlay(
                      onPlay: () async {
                        onOpen?.call();
                        final songs = (await ref.read(repoProvider).album(album.id)).songs;
                        await audioHandler.playSongs(
                          songs,
                          context: PlayContext.album(album.id, album.name),
                          source: 'album:${album.id}',
                        );
                      },
                    ),
                  ),
                if (album.isLookup)
                  corner(LookupBadge(album.lookup))
                else if (!album.inLibrary)
                  corner(const NotMineBadge()),
              ],
            ),
            const SizedBox(height: 8),
            NameLink(album.name, to: album.isLookup ? null : '/album/${album.id}', onOpen: onOpen, style: t.titleSmall),
            if (showArtist && isDesktop && album.artistId.isNotEmpty)
              // desktop: the artist is a link of its own
              Row(
                children: [
                  Flexible(
                    child: NameLink(
                      album.artist,
                      to: NameLink.artistOf(album.artistId),
                      style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ),
                  if (showYear && album.year != null)
                    Text(' · ${album.year}', style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
                ],
              )
            else if (showArtist || showYear)
              Text(
                [if (showArtist) album.artist, if (showYear && album.year != null) '${album.year}'].join(' · '),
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

/// The grid that cards with a picture share (albums, and on the desktop playlists, artists and podcasts): as many
/// across as Appearance › Card size allows, the picture square, the name and a line under it. The phone's starts
/// at the page's margin, in line with the title and the tabs above it (its cards ran to 8 px from the screen's
/// edges, 4 px apart).
SliverGridDelegate coverGrid(BuildContext context) {
  final look = AppLook.of(context);
  final scaler = MediaQuery.textScalerOf(context);
  // the gap, a name and a smaller line at the text size in use: with large text the two lines no longer fit
  // the space a fixed shape left under the picture
  final words = 8 + scaler.scale(20) + scaler.scale(16) + 2;
  return isDesktop
      ? CoverGrid(maxExtent: look.gridExtent, mainAxisSpacing: 12, crossAxisSpacing: 16, words: words)
      // (16 less: the margins took that much, and a phone keeps the number of cards across it had)
      : CoverGrid(maxExtent: look.gridExtent - 16, mainAxisSpacing: 8, crossAxisSpacing: 12, words: words);
}

/// The room a [Shelf] leaves under its cards' pictures: [least], and with large text what the gap, [names] names and
/// [small] smaller lines take (a fixed height cut the last of them off).
double underCard(BuildContext context, double least, {int names = 1, int small = 1}) {
  final scaler = MediaQuery.textScalerOf(context);
  final lines = names * scaler.scale(14) * 20 / 14 + small * scaler.scale(12) * 16 / 12;
  return math.max(least, 8 + lines + 2);
}

/// See [coverGrid]. Cards at most [maxExtent] wide, each as tall as its width with [words] under it, and never
/// squatter than 0.74 to 1 (the shape the grids had).
class CoverGrid extends SliverGridDelegate {
  const CoverGrid({
    required this.maxExtent,
    required this.words,
    this.mainAxisSpacing = 0,
    this.crossAxisSpacing = 0,
  });
  final double maxExtent, words, mainAxisSpacing, crossAxisSpacing;

  /// How many cards go across [width].
  int across(double width) => math.max(1, (width / (maxExtent + crossAxisSpacing)).ceil());

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) {
    final n = across(constraints.crossAxisExtent);
    final w = math.max(0.0, constraints.crossAxisExtent - crossAxisSpacing * (n - 1)) / n;
    final h = math.max(w / 0.74, w + words);
    return SliverGridRegularTileLayout(
      crossAxisCount: n,
      mainAxisStride: h + mainAxisSpacing,
      crossAxisStride: w + crossAxisSpacing,
      childMainAxisExtent: h,
      childCrossAxisExtent: w,
      reverseCrossAxis: axisDirectionIsReversed(constraints.crossAxisDirection),
    );
  }

  @override
  bool shouldRelayout(CoverGrid old) =>
      old.maxExtent != maxExtent ||
      old.words != words ||
      old.mainAxisSpacing != mainAxisSpacing ||
      old.crossAxisSpacing != crossAxisSpacing;
}

/// A page's "add" action (New playlist, Add podcast, Add station). The phone has a floating button; the
/// desktop puts this button at the top right of the page instead (a mouse doesn't need a big floating target,
/// and it doesn't cover the list's last row).
class AddButton extends StatelessWidget {
  const AddButton(this.label, {super.key, required this.onPressed});
  final String label;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
    child: Align(
      alignment: Alignment.centerRight,
      child: FilledButton.tonalIcon(
        icon: const Icon(Icons.add_rounded, size: 20),
        label: Text(label),
        onPressed: onPressed,
      ),
    ),
  );
}

/// A page with nothing to show yet: an icon, what's missing and how to get some, the same everywhere
/// (some pages were blank, others had one small line of text).
class EmptyState extends StatelessWidget {
  const EmptyState(this.icon, this.title, {super.key, this.hint, this.action, this.scrolls = false});
  final IconData icon;
  final String title;
  final String? hint;
  final Widget? action;

  /// For a page's whole body: still in the middle, but where the space is shorter than the words (a small phone
  /// with large text, a phone held sideways, the keyboard up) it scrolls instead of running off the bottom.
  /// Leave it off inside a list or a sliver, which scroll already.
  final bool scrolls;

  @override
  Widget build(BuildContext context) {
    if (!scrolls) return _content(context);
    return CustomScrollView(slivers: [SliverFillRemaining(hasScrollBody: false, child: _content(context))]);
  }

  Widget _content(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 48, color: cs.onSurfaceVariant.withValues(alpha: 0.7)),
              const SizedBox(height: 12),
              Text(title, style: t.titleMedium, textAlign: TextAlign.center),
              if (hint != null) ...[
                const SizedBox(height: 6),
                Text(hint!, style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant), textAlign: TextAlign.center),
              ],
              if (action != null) ...[const SizedBox(height: 16), action!],
            ],
          ),
        ),
      ),
    );
  }
}

/// A titled horizontal row (home, artist pages, discover).
class Shelf extends StatefulWidget {
  const Shelf({
    super.key,
    required this.title,
    required this.children,
    this.onMore,
    this.height,
    this.textHeight,
    this.subtitle,
    this.onEnd,
  });
  final VoidCallback? onEnd; // the row's end is near: there may be more to add to it
  final String title;
  final String? subtitle;
  final List<Widget> children;
  final VoidCallback? onMore;
  final double? height; // default: fits an album card of the chosen size plus [textHeight] for its lines
  final double? textHeight; // default: a name and one smaller line

  @override
  State<Shelf> createState() => _ShelfState();
}

class _ShelfState extends State<Shelf> {
  final _ctl = ScrollController();
  // desktop: whether ‹ and › have anywhere to go (no arrows at all when the row fits)
  bool _back = false, _on = false;

  void _ends() {
    if (!_ctl.hasClients) return;
    final p = _ctl.position;
    if (p.extentAfter < 600) widget.onEnd?.call();
    final back = p.pixels > 1, on = p.pixels < p.maxScrollExtent - 1;
    if (back != _back || on != _on) {
      setState(() {
        _back = back;
        _on = on;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _ctl.addListener(_ends);
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  /// Desktop: ‹ › page the row (a mouse wheel scrolls the page, not the row).
  void _page(int dir) {
    if (!_ctl.hasClients) return;
    final p = _ctl.position;
    final to = (p.pixels + dir * p.viewportDimension * 0.8).clamp(0.0, p.maxScrollExtent);
    final d = motion(context, const Duration(milliseconds: 350));
    d == Duration.zero ? _ctl.jumpTo(to) : _ctl.animateTo(to, duration: d, curve: Curves.easeOutCubic);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.children.isEmpty) return const SizedBox.shrink();
    Widget list = ListView.separated(
      controller: _ctl,
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      itemCount: widget.children.length,
      separatorBuilder: (_, _) => const SizedBox(width: 14),
      itemBuilder: (_, i) => widget.children[i],
    );
    if (isDesktop) {
      // the row's size is known once it's laid out (and changes with the window)
      list = NotificationListener<ScrollMetricsNotification>(
        onNotification: (_) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _ends();
          });
          return false;
        },
        child: list,
      );
      // the row can also be dragged with the mouse
      list = ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          dragDevices: {PointerDeviceKind.mouse, PointerDeviceKind.touch, PointerDeviceKind.trackpad},
          scrollbars: false,
        ),
        child: list,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionTitle(
          widget.title,
          subtitle: widget.subtitle,
          onMore: widget.onMore,
          trailing: isDesktop && (_back || _on)
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Scroll ${widget.title} back',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.chevron_left_rounded),
                      onPressed: _back ? () => _page(-1) : null,
                    ),
                    IconButton(
                      tooltip: 'Scroll ${widget.title} on',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.chevron_right_rounded),
                      onPressed: _on ? () => _page(1) : null,
                    ),
                  ],
                )
              : null,
        ),
        SizedBox(
          height: widget.height ?? AppLook.of(context).cardWidth + (widget.textHeight ?? underCard(context, 58)),
          child: list,
        ),
      ],
    );
  }
}

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key, this.trailing, this.subtitle, this.onMore});
  final String text;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onMore;
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 28, 8, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(text, style: t.titleLarge?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.3)),
                if (subtitle != null)
                  Text(subtitle!, style: t.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ],
            ),
          ),
          ?trailing,
          if (onMore != null) TextButton(onPressed: onMore, child: const Text('See all')),
        ],
      ),
    );
  }
}

/// A page's title in its top bar. One that doesn't fit beside the bar's buttons (a small phone, large text) is
/// drawn smaller, down to [least] of its size, before it ends in "…": "Add podcast" read "Ad…" there. A long
/// title can name a [short] one to show where even that isn't enough ("Queue" for "Queue · 6 songs").
class PageTitle extends StatelessWidget {
  const PageTitle(this.text, {super.key, this.short});
  final String text;
  final String? short;

  /// How small the title may get, as a part of its own size (about the size of a row's name).
  static const least = 0.7;

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style;
    final size = style.fontSize;
    return LayoutBuilder(
      builder: (context, box) {
        // how much smaller [words] must be drawn to fit (1: as they are; under [least]: they don't fit)
        double fit(String words) {
          if (size == null || !box.maxWidth.isFinite) return 1;
          final p = TextPainter(
            text: TextSpan(text: words, style: style),
            maxLines: 1,
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
          )..layout();
          final w = p.width;
          p.dispose();
          // (a hair under what fits: a width worked out in parts of a pixel mustn't end in "…" after all)
          return w <= box.maxWidth ? 1 : box.maxWidth / w * 0.99;
        }

        var shown = text;
        var scale = fit(text);
        if (scale < least && short != null) {
          shown = short!;
          scale = fit(shown);
        }
        scale = scale.clamp(least, 1.0);
        return Text(
          shown,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          // the whole title for a screen reader, whichever is drawn
          semanticsLabel: shown == text ? null : text,
          style: scale == 1.0 ? null : style.copyWith(fontSize: size! * scale),
        );
      },
    );
  }
}

/// A name that stays on one line in a narrow, fixed place (a segment of a segmented button, a mood's tile): where it doesn't
/// fit it's drawn smaller, not broken in the middle of a word ("Mont" over "h", on a small phone with large text).
class OneLine extends StatelessWidget {
  const OneLine(this.text, {super.key, this.style, this.alignment = Alignment.center});
  final String text;
  final TextStyle? style;
  final AlignmentGeometry alignment;
  @override
  Widget build(BuildContext context) => FittedBox(
    fit: BoxFit.scaleDown,
    alignment: alignment,
    child: Text(text, maxLines: 1, softWrap: false, style: style),
  );
}

/// Fades [child]'s left and right ends out over [width]: for a row that scrolls sideways under the screen's
/// edges (the Library's tabs), where a name cut off by the edge in the middle of a letter looked broken.
class EdgeFade extends StatelessWidget {
  const EdgeFade({super.key, required this.child, this.width = 14});
  final Widget child;
  final double width;
  @override
  Widget build(BuildContext context) => ShaderMask(
    blendMode: BlendMode.dstIn,
    shaderCallback: (r) {
      final w = r.width <= 0 ? 0.0 : (width / r.width).clamp(0.0, 0.5);
      return LinearGradient(
        colors: const [Color(0x00000000), Color(0xFF000000), Color(0xFF000000), Color(0x00000000)],
        stops: [0, w, 1 - w, 1],
      ).createShader(r);
    },
    child: child,
  );
}

/// The floating bar above the navigation: what's playing, progress, play/pause. Tap opens the player.
class MiniPlayer extends ConsumerWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final item = ref.watch(mediaItemProvider).value;
    if (item == null) return const SizedBox.shrink();
    final state = ref.watch(playbackStateProvider).value;
    final pos = ref.watch(positionProvider).value;
    final playing = state?.playing ?? false;
    final song = ref.watch(currentSongProvider);
    final liked = song != null && ref.hearted(song);
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final loading =
        state?.processingState == AudioProcessingState.loading ||
        state?.processingState == AudioProcessingState.buffering;
    final frac = pos == null || pos.duration.inMilliseconds == 0
        ? 0.0
        : (pos.position.inMilliseconds / pos.duration.inMilliseconds).clamp(0.0, 1.0);
    final look = AppLook.of(context);
    final style = look.miniPlayer;
    final flat = style == MiniPlayerStyle.flat;
    final slim = style == MiniPlayerStyle.slim;
    // a plain hairline: no gap between the played part and the rest (the newer Material bar draws one)
    final progress = LinearProgressIndicator(
      value: frac,
      minHeight: 2,
      backgroundColor: cs.onSurface.withValues(alpha: 0.08),
      trackGap: 0,
    );
    final bar = Material(
      // flat: a full-width strip that sits on the tabs; else a floating card
      color: flat ? cs.surfaceContainer : cs.surfaceContainerHigh,
      borderRadius: flat ? null : BorderRadius.circular(look.r(slim ? 12 : 16)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => context.push('/player'),
        child: Stack(
          children: [
            Padding(
              padding: slim ? const EdgeInsets.fromLTRB(6, 4, 2, 4) : EdgeInsets.fromLTRB(flat ? 12 : 8, 8, 4, 8),
              child: Row(
                children: [
                  HeroMode(enabled: !MediaQuery.disableAnimationsOf(context), child: Hero(
                    tag: 'cover',
                    child: Cover(
                      song?.coverArt ?? '',
                      size: slim ? 34 : 42,
                      radius: slim ? 6 : 8,
                      icon: Icons.music_note_outlined,
                      artist: song?.artist ?? '',
                      album: song?.album ?? '',
                    ),
                  )),
                  SizedBox(width: slim ? 10 : 12),
                  Expanded(
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onHorizontalDragEnd: (d) {
                        final v = d.primaryVelocity ?? 0;
                        if (v < -300) audioHandler.skipToNext();
                        if (v > 300) audioHandler.skipToPrevious();
                      },
                      child: slim
                          // slim: title and artist on one line
                          ? Text.rich(
                              TextSpan(
                                text: item.title,
                                style: t.titleSmall,
                                children: [
                                  if ((item.artist ?? '').isNotEmpty)
                                    TextSpan(
                                      text: '  ·  ${item.artist}',
                                      style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                                    ),
                                ],
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            )
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.titleSmall),
                                Text(
                                  item.artist ?? '',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                                ),
                              ],
                            ),
                    ),
                  ),
                  if (!slim && song != null && !isPodcastId(song.id))
                    IconButton(
                      tooltip: liked ? 'Unlike' : 'Like',
                      icon: Icon(
                        liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                        color: liked ? cs.primary : null,
                      ),
                      onPressed: () => toggleStarSong(context, ref, song),
                    ),
                  loading
                      ? Padding(
                          padding: EdgeInsets.all(slim ? 9 : 12),
                          child: const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(strokeWidth: 2.5),
                          ),
                        )
                      : IconButton(
                        tooltip: playing ? 'Pause' : 'Play',
                          iconSize: slim ? 26 : 30,
                          visualDensity: slim ? VisualDensity.compact : null,
                          icon: Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
                          onPressed: playing ? audioHandler.pause : audioHandler.play,
                        ),
                ],
              ),
            ),
            if (flat)
              Positioned(left: 0, right: 0, top: 0, child: progress)
            else
              Positioned(
                left: 12,
                right: 12,
                bottom: 0,
                child: ClipRRect(borderRadius: BorderRadius.circular(2), child: progress),
              ),
          ],
        ),
      ),
    );
    if (flat) return bar;
    return Padding(padding: const EdgeInsets.fromLTRB(8, 0, 8, 6), child: bar);
  }
}

/// Round play button, shuffle, and optional extras, for album / playlist / artist pages.
/// [source] names the page's songs (the same key given to playSongs): while they're what's playing, the
/// button shows pause and pauses / resumes instead of starting over.
class PlayButtons extends ConsumerWidget {
  const PlayButtons({
    super.key,
    required this.onPlay,
    required this.onShuffle,
    this.source,
    this.extra = const [],
    this.leading = const [],
    this.busy = false,
  });
  final VoidCallback? onPlay, onShuffle; // null: there's nothing to play, so no buttons for it
  final bool busy; // the songs are on their way: play turns, and another tap does nothing
  final String? source;
  final List<Widget> extra, leading;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final playing = ref.watch(playbackStateProvider.select((s) => s.value?.playing ?? false));
    ref.watch(queueProvider);
    final ours = source != null && audioHandler.playSource == source && audioHandler.songs.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 16, 8),
      child: Row(
        children: [
          // What's on the left has the room the two buttons leave, and is drawn a little smaller where that isn't
          // enough: an album's five buttons are 240 px wide and a 360 px phone has 224 for them, which pushed
          // the play button off the screen's edge.
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Row(mainAxisSize: MainAxisSize.min, children: [...leading, ...extra]),
              ),
            ),
          ),
          if (onPlay == null)
            const SizedBox(height: 56)
          else ...[
            IconButton(
              iconSize: 26,
              tooltip: 'Shuffle',
              icon: const Icon(Icons.shuffle_rounded),
              onPressed: busy ? () {} : onShuffle,
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 56,
              height: 56,
              child: FilledButton(
                style: FilledButton.styleFrom(shape: const CircleBorder(), padding: EdgeInsets.zero),
                onPressed: busy
                    ? () {}
                    : !ours
                    ? onPlay
                    : playing
                    ? audioHandler.pause
                    : audioHandler.play,
                child: busy
                    ? SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(
                          strokeWidth: 3,
                          color: Theme.of(context).colorScheme.onPrimary,
                          semanticsLabel: 'Getting the songs',
                        ),
                      )
                    // named for a screen reader, which otherwise says only "button"
                    : Icon(
                        ours && playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                        size: 32,
                        semanticLabel: ours && playing ? 'Pause' : 'Play',
                      ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Spotify-style download switch for a whole collection: keeps it on the phone, new songs included.
class DownloadToggle extends ConsumerWidget {
  const DownloadToggle({super.key, required this.pinKey, required this.songs});
  final String pinKey;
  final Future<List<Song>> Function() songs;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!can.downloads) return const SizedBox.shrink(); // a browser keeps nothing
    final dl = ref.watch(downloadsProvider);
    final on = dl.pins.contains(pinKey);
    final cs = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: on ? 'Downloaded ($tapWordLower to remove)' : 'Download',
      iconSize: 28,
      icon: Icon(
        on ? Icons.arrow_circle_down_rounded : Icons.arrow_circle_down_outlined,
        color: on ? cs.primary : null,
      ),
      onPressed: () async {
        final n = ref.read(downloadsProvider.notifier);
        final list = (await songs()).where((s) => !s.isLookup).toList();
        if (on) {
          if (context.mounted &&
              await confirm(
                context,
                'Remove download?',
                'These songs stay on your server; they just leave the $deviceWord.',
                ok: 'Remove',
              )) {
            await n.unpin(pinKey, list);
          }
        } else {
          await n.pin(pinKey, list);
          if (context.mounted) toast(context, 'Downloading ${nSongs(list.length)}, and new ones as they\'re added');
        }
      },
    );
  }
}

/// "1 song" / "12 songs".
String nSongs(int n) => plural(n, 'song');

/// "1 album" / "3 albums" (or [many] when it isn't just an s).
String plural(int n, String one, [String? many]) => n == 1 ? '1 $one' : '$n ${many ?? '${one}s'}';

/// Encore's logo: a record whose label is a lowercase "e". Drawn in code, so it's sharp at any size
/// (the same geometry as the launcher icon: record r 29.5, grooves every 3, label r 17.5, e r 9.5).
class EncoreLogo extends StatelessWidget {
  const EncoreLogo({super.key, this.size = 64});
  final double size;
  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: CustomPaint(painter: _LogoPainter()),
  );
}

/// The logo's colours: the record's gradient runs from [encoreLogoLight] (top left) to [encoreLogoDeep], and the
/// label and grooves are [encoreLogoInk].
const encoreLogoLight = Color(0xFFDCE3FF);
const encoreLogoDeep = Color(0xFF7C90FF);
const encoreLogoInk = Color(0xFF0D0E15);

/// The record's gradient for a logo centred on [c], at [s] pixels per unit of the logo's drawing.
Shader encoreLogoGradient(Offset c, double s) => const LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [encoreLogoLight, encoreLogoDeep],
).createShader(Rect.fromCircle(center: c, radius: 29.5 * s));

/// The logo's handwritten e (docs/logo.svg) around [c], in the order a pen would write it: the startup
/// animation (startup_animation.dart) draws it stroke by stroke.
Path encoreLogoE(Offset c, double s) {
  double p(double x) => c.dx + x * s;
  double q(double y) => c.dy + y * s;
  return Path()
    ..moveTo(p(-9.49), q(4.55))
    ..cubicTo(p(-4.54), q(4.01), p(2.48), q(1.3), p(5.0), q(-2.65))
    ..cubicTo(p(6.8), q(-5.53), p(5.0), q(-8.33), p(1.76), q(-8.14))
    ..cubicTo(p(-2.2), q(-7.88), p(-5.09), q(-3.2), p(-4.9), q(1.3))
    ..cubicTo(p(-4.73), q(5.8), p(-1.48), q(8.33), p(2.3), q(8.15))
    ..cubicTo(p(5.17), q(7.97), p(7.7), q(6.35), p(9.49), q(4.01));
}

class _LogoPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final s = size.shortestSide / 59; // the record (diameter 59) fills the box
    final c = Offset(size.width / 2, size.height / 2);
    final gradient = encoreLogoGradient(c, s);
    const ink = encoreLogoInk;
    canvas.drawCircle(c, 29.5 * s, Paint()..shader = gradient);
    final groove = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1 * s
      ..color = ink.withValues(alpha: 0.22);
    for (final r in [26.5, 23.5, 20.5]) {
      canvas.drawCircle(c, r * s, groove);
    }
    canvas.drawCircle(c, 17.5 * s, Paint()..color = ink);
    // the handwritten e, measured from the centre
    canvas.drawPath(
      encoreLogoE(c, s),
      Paint()
        ..shader = gradient
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.9 * s
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(_LogoPainter oldDelegate) => false;
}

/// A scrolling page: [header] widgets, then [count] rows built only as they scroll into view (so a playlist
/// of thousands of songs opens instantly), then [footer].
class LazyListView extends StatelessWidget {
  const LazyListView({
    super.key,
    this.header = const [],
    required this.count,
    required this.itemBuilder,
    this.footer = const [],
    this.padding,
  });
  final List<Widget> header, footer;
  final int count;
  final IndexedWidgetBuilder itemBuilder;
  final EdgeInsets? padding;

  @override
  Widget build(BuildContext context) => ListView.builder(
    padding: padding,
    itemCount: header.length + count + footer.length,
    itemBuilder: (ctx, i) {
      if (i < header.length) return header[i];
      i -= header.length;
      if (i < count) return itemBuilder(ctx, i);
      return footer[i - count];
    },
  );
}

/// Desktop: a round play button that shows in the corner while the mouse is over [child]'s area.
class HoverPlay extends StatefulWidget {
  const HoverPlay({super.key, required this.onPlay});
  final Future<void> Function() onPlay;
  @override
  State<HoverPlay> createState() => _HoverPlayState();
}

class _HoverPlayState extends State<HoverPlay> {
  bool _hover = false, _busy = false;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Align(
        alignment: Alignment.bottomRight,
        child: AnimatedOpacity(
          opacity: _hover || _busy ? 1 : 0,
          duration: motion(context, const Duration(milliseconds: 150)),
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: IgnorePointer(
              ignoring: !_hover && !_busy,
              child: FloatingActionButton.small(
                heroTag: null,
                elevation: 2,
                tooltip: 'Play',
                backgroundColor: cs.primary,
                foregroundColor: cs.onPrimary,
                shape: const CircleBorder(),
                onPressed: _busy
                    ? null
                    : () async {
                        setState(() => _busy = true);
                        try {
                          await widget.onPlay();
                        } finally {
                          if (mounted) setState(() => _busy = false);
                        }
                      },
                child: _busy
                    ? SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: cs.onPrimary))
                    : const Icon(Icons.play_arrow_rounded),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Desktop: the column names over a wide song list (the rows are a table there: see _WideSongRow), in the
/// same columns as the rows. Nothing on the phone or a narrow list.
class SongTableHeader extends StatelessWidget {
  const SongTableHeader({super.key, this.showTrack = false});
  final bool showTrack; // an album: track numbers, no album column
  @override
  Widget build(BuildContext context) {
    if (!isDesktop) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant, letterSpacing: 0.8);
    return LayoutBuilder(
      builder: (context, box) => box.maxWidth < 760
          ? const SizedBox.shrink()
          : Container(
              margin: const EdgeInsets.fromLTRB(0, 0, 0, 4),
              padding: const EdgeInsets.fromLTRB(16, 6, 8, 6), // the rows' columns (see SongTile's inset)
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5))),
              ),
              child: Row(
                children: [
                  SizedBox(width: showTrack ? 32 : 52, child: Text(showTrack ? '#' : '', style: style)),
                  Expanded(flex: 5, child: Text('TITLE', style: style)),
                  if (!showTrack)
                    Expanded(
                      flex: 4,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Text('ALBUM', style: style),
                      ),
                    ),
                  const SizedBox(width: 40),
                  SizedBox(
                    width: 52,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Tooltip(
                        message: 'Length',
                        child: Icon(Icons.schedule_rounded, size: 16, color: cs.onSurfaceVariant),
                      ),
                    ),
                  ),
                  const SizedBox(width: 44),
                ],
              ),
            ),
    );
  }
}

/// A song as a table row on a wide desktop list: number or cover, title and artist, album, heart, length, menu.
class _WideSongRow extends ConsumerStatefulWidget {
  const _WideSongRow({
    required this.song,
    required this.current,
    required this.dim,
    required this.showTrack,
    required this.showCover,
    required this.hearted,
    required this.progress,
    required this.onPhone,
    required this.menu,
    this.mine = true,
    this.onOpen,
  });
  final Song song;
  final bool mine; // false: on the server, not in your library
  final bool current, dim, showTrack, showCover, hearted, onPhone;
  final double? progress;
  final VoidCallback menu; // the row's own menu
  final VoidCallback? onOpen;

  @override
  ConsumerState<_WideSongRow> createState() => _WideSongRowState();
}

class _WideSongRowState extends ConsumerState<_WideSongRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final s = widget.song;
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final sub = t.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 0, 4), // + SongTile's 8 each side (its rounded hover)
        child: Row(
          children: [
            if (widget.showTrack)
              SizedBox(
                width: 32,
                child: widget.current
                    ? Icon(Icons.graphic_eq_rounded, size: 18, color: cs.primary)
                    : Text('${s.track ?? ''}', style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
              )
            else if (widget.showCover)
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Opacity(
                  opacity: widget.dim ? 0.55 : 1,
                  child: Cover(s.coverArt, size: 40, radius: 6, icon: Icons.music_note_outlined, artist: s.artist, album: s.album),
                ),
              ),
            Expanded(
              flex: 5,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  NameLink(
                    s.title,
                    to: widget.showTrack ? null : NameLink.albumOf(s), // on its album's page already
                    onOpen: widget.onOpen,
                    style: t.bodyLarge?.copyWith(
                      fontWeight: FontWeight.w500,
                      color: widget.current ? cs.primary : (widget.dim ? cs.onSurfaceVariant : cs.onSurface),
                    ),
                  ),
                  // no artist (a file on this computer without tags): no empty line, the title stays centred
                  if (s.artist.isNotEmpty || widget.onPhone || !widget.mine)
                    Row(
                      children: [
                        if (!widget.mine) const Padding(padding: EdgeInsets.only(right: 4), child: NotMineBadge(size: 14)),
                        if (widget.onPhone)
                          Padding(
                            padding: const EdgeInsets.only(right: 4),
                            child: Icon(Icons.arrow_circle_down_rounded, size: 14, color: cs.primary),
                          ),
                        Flexible(child: NameLink(s.artist, to: NameLink.artistOf(s.artistId), style: sub)),
                      ],
                    ),
                ],
              ),
            ),
            if (!widget.showTrack)
              Expanded(
                flex: 4,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: NameLink(s.album, to: NameLink.albumOf(s), style: sub),
                  ),
                ),
              ),
            // the heart: always when liked, else only under the mouse; for a song that isn't in your library,
            // the button that adds it (its heart is in the menu, and adds it too)
            SizedBox(
              width: 40,
              child: !widget.mine && !widget.hearted
                  ? IconButton(
                      tooltip: 'Add to my library',
                      iconSize: 18,
                      visualDensity: VisualDensity.compact,
                      icon: Icon(Icons.add_rounded, color: cs.onSurfaceVariant),
                      onPressed: () => addToMyLibrary(context, ref, [s.id], '"${s.title}"'),
                    )
                  : (widget.hearted || _hover) && !isPodcastId(s.id)
                  ? IconButton(
                      tooltip: widget.hearted ? 'Unlike' : 'Like',
                      iconSize: 18,
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        widget.hearted ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                        color: widget.hearted ? cs.primary : cs.onSurfaceVariant,
                      ),
                      onPressed: s.isLookup && !audioHandler.autoGet ? null : () => toggleStarSong(context, ref, s),
                    )
                  : null,
            ),
            SizedBox(
              width: 52,
              child: Text(formatDuration(s.duration), textAlign: TextAlign.right, style: sub),
            ),
            SizedBox(
              width: 44,
              child: widget.progress != null
                  ? const Center(child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)))
                  : IconButton(
                      tooltip: 'More',
                      icon: Icon(Icons.more_horiz_rounded, color: cs.onSurfaceVariant),
                      onPressed: widget.menu,
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Something you click that isn't a button or a list row (a cover, a card, a link). It works like
/// GestureDetector and also, with a mouse, shows the hand cursor and a soft gray highlight around it.
class Tappable extends StatefulWidget {
  const Tappable({
    super.key,
    required this.child,
    this.onTap,
    this.onSecondaryTap,
    this.onLongPress,
    this.onDoubleTap,
    this.behavior,
    this.radius = 10,
    this.outset = 4,
  });
  final Widget child;
  final VoidCallback? onTap, onSecondaryTap, onLongPress, onDoubleTap;
  final HitTestBehavior? behavior;
  final double radius, outset; // the highlight's corners, and how far it reaches past the child

  @override
  State<Tappable> createState() => _TappableState();
}

class _TappableState extends State<Tappable> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final clickable = widget.onTap != null;
    final gesture = GestureDetector(
      behavior: widget.behavior,
      onTap: widget.onTap,
      onSecondaryTap: widget.onSecondaryTap,
      onLongPress: widget.onLongPress,
      onDoubleTap: widget.onDoubleTap,
      child: widget.child,
    );
    if (!clickable) return gesture;
    final o = widget.outset;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: -o,
            top: -o,
            right: -o,
            bottom: -o,
            child: IgnorePointer(
              child: AnimatedContainer(
                duration: motion(context, const Duration(milliseconds: 120)),
                decoration: BoxDecoration(
                  color: _hover ? hoverGray(context) : Colors.transparent,
                  borderRadius: BorderRadius.circular(widget.radius + o),
                ),
              ),
            ),
          ),
          gesture,
        ],
      ),
    );
  }
}

/// The gray that clickable things turn under the mouse.
Color hoverGray(BuildContext context) => Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.09);

/// A song, album or artist name that takes you to its page. On the desktop, pointing at it underlines it in
/// white and turns the pointer into a hand (just the underline: no gray box around it); on the phone it stays
/// plain text (a tap there plays the row), unless [phoneToo].
class NameLink extends StatefulWidget {
  const NameLink(
    this.text, {
    super.key,
    this.to,
    this.onTap,
    this.onOpen,
    this.style,
    this.maxLines = 1,
    this.textAlign,
    this.phoneToo = false,
  });
  final String text;
  final String? to; // a route, e.g. /artist/<id>
  final VoidCallback? onTap; // instead of [to]
  final VoidCallback? onOpen; // told as well when [to] opens
  final TextStyle? style;
  final int maxLines;
  final TextAlign? textAlign;
  final bool phoneToo;

  /// The album page of a song: for a song you don't have (⬇), the catalog's whole album; none for podcast episodes
  /// and radio.
  static String? albumOf(Song s) => s.albumId.isEmpty || isPodcastId(s.id) || (s.isLookup && !s.albumId.startsWith('dz-a-'))
      ? null
      : '/album/${s.albumId}';

  /// The artist page of a song or album.
  static String? artistOf(String artistId) => artistId.isEmpty ? null : '/artist/$artistId';

  @override
  State<NameLink> createState() => _NameLinkState();
}

class _NameLinkState extends State<NameLink> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final to = widget.to;
    final go = widget.onTap ?? (to == null
        ? null
        : () {
            widget.onOpen?.call();
            context.push(to);
          });
    final active = go != null && (isDesktop || widget.phoneToo);
    final text = Text(
      widget.text,
      maxLines: widget.maxLines,
      overflow: TextOverflow.ellipsis,
      textAlign: widget.textAlign,
      style: _hover && active
          ? (widget.style ?? const TextStyle()).copyWith(
              decoration: TextDecoration.underline,
              decorationColor: Theme.of(context).colorScheme.onSurface, // white on the dark theme
            )
          : widget.style,
    );
    if (!active) return text;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: go, child: text),
    );
  }
}

/// The skip back / forward icon: a circling arrow with the seconds inside, like Material's replay_10 (which
/// has only 5, 10 and 30).
class SkipIcon extends StatelessWidget {
  const SkipIcon({super.key, required this.seconds, required this.forward, this.size = 24, this.color});
  final int seconds;
  final bool forward;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ?? IconTheme.of(context).color;
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: size,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Transform.flip(flipX: forward, child: Icon(Icons.replay_rounded, size: size, color: c)),
            Padding(
              padding: EdgeInsets.only(top: size * 0.1),
              child: Text(
                '$seconds',
                textScaler: TextScaler.noScaling, // sized to the icon, not the text
                style: TextStyle(fontSize: size * 0.3, height: 1, fontWeight: FontWeight.w700, color: c),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Skip back or forward by the seconds in Settings › Playback. [shortcut]: a key that does it too, shown in the
/// tooltip (desktop).
class SkipButton extends ConsumerWidget {
  const SkipButton({super.key, required this.forward, this.size = 24, this.shortcut, this.color});
  final bool forward;
  final double size;
  final String? shortcut;
  final Color? color;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(settingsProvider);
    final n = forward ? s.skipForward : s.skipBack;
    final label = skipLabel(n, forward: forward);
    return IconButton(
      tooltip: shortcut == null ? label : '$label ($shortcut)',
      iconSize: size,
      icon: SkipIcon(seconds: n, forward: forward, size: size, color: color),
      onPressed: () => audioHandler.skipBy(Duration(seconds: forward ? n : -n)),
    );
  }
}
