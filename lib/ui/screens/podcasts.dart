import 'dart:async';
import '../../core/appearance.dart';
import '../../core/platform.dart';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../../core/settings.dart';
import '../../data/account.dart';
import '../../data/library.dart';
import '../../data/models.dart';
import '../../data/podcast_search.dart';
import '../../data/subsonic.dart';
import '../../playback/episode_places.dart';
import '../../playback/handler.dart';
import '../actions.dart';
import '../state.dart';
import '../widgets.dart';
import '../sheets.dart';
import 'browse.dart' show CollectionHeader;

// ── Data (the last answers are kept on the phone, for when the server can't be reached) ──
Object? _cached(String key) {
  try {
    final m = jsonDecode(prefs.getString('podcastCache') ?? '{}') as Map<String, dynamic>;
    return m[key];
  } catch (_) {
    return null;
  }
}

void _cache(String key, Object value) {
  Map<String, dynamic> m;
  try {
    m = jsonDecode(prefs.getString('podcastCache') ?? '{}') as Map<String, dynamic>;
  } catch (_) {
    m = {};
  }
  m[key] = value;
  prefs.setString('podcastCache', jsonEncode(m));
}

/// A show with its newest 150 episodes (enough offline; keeps the phone's copy small).
void _cacheShow(PodcastChannel p) {
  final j = p.toJson();
  j['episode'] = (j['episode'] as List).take(150).toList();
  _cache('ch:${p.id}', j);
}

/// While connected: keep the phone's copy of your shows and their latest episodes, for offline use.
Future<void> warmPodcastCache(SubsonicClient c) async {
  try {
    final l = await c.podcasts();
    _cache('list', [for (final p in l) p.toJson()]);
    for (final p in l) {
      final full = await c.podcast(p.id);
      if (full != null) _cacheShow(full);
    }
  } catch (_) {}
}

List<PodcastChannel> _cachedList(String key) => [
  for (final e in (_cached(key) as List?) ?? const [])
    if (e is Map) PodcastChannel.fromJson(e.cast<String, dynamic>()),
];

final podcastsProvider = FutureProvider.autoDispose<List<PodcastChannel>>((ref) async {
  final c = ref.watch(clientProvider);
  if (c == null || !ref.watch(repoProvider).online) return _cachedList('list');
  try {
    final l = await c.podcasts();
    _cache('list', [for (final p in l) p.toJson()]);
    return l;
  } catch (_) {
    return _cachedList('list');
  }
});

final podcastProvider = FutureProvider.autoDispose.family<PodcastChannel?, String>((ref, id) async {
  PodcastChannel? fromCache() {
    final j = _cached('ch:$id');
    return j is Map ? PodcastChannel.fromJson(j.cast<String, dynamic>()) : null;
  }

  final c = ref.watch(clientProvider);
  if (c == null || !ref.watch(repoProvider).online) return fromCache();
  try {
    final p = await c.podcast(id);
    if (p != null) _cacheShow(p);
    return p;
  } catch (_) {
    return fromCache();
  }
});

final newestEpisodesProvider = FutureProvider.autoDispose<List<PodcastEpisode>>((ref) async {
  List<PodcastEpisode> fromCache() => [
    for (final e in (_cached('newest') as List?) ?? const [])
      if (e is Map) PodcastEpisode.fromJson(e.cast<String, dynamic>()),
  ];
  final c = ref.watch(clientProvider);
  if (c == null || !ref.watch(repoProvider).online) return fromCache();
  try {
    final l = await c.newestEpisodes(count: 12);
    _cache('newest', [for (final e in l) e.toJson()]);
    return l;
  } catch (_) {
    return fromCache(); // away, or a server without podcast support
  }
});

/// The phone's copy of your shows with their latest episodes.
List<PodcastChannel> _cachedShows() {
  Map<String, dynamic> m;
  try {
    m = jsonDecode(prefs.getString('podcastCache') ?? '{}') as Map<String, dynamic>;
  } catch (_) {
    return const [];
  }
  return [
    for (final e in (m['list'] as List?) ?? const [])
      if (e is Map)
        PodcastChannel.fromJson(((m['ch:${e['id']}'] as Map?) ?? e).cast<String, dynamic>()),
  ];
}

/// Your podcasts by name, for Search: the phone's copy at once, then everything the server has. Kept for ten
/// minutes, so that it isn't asked for again each time Search is opened.
final podcastNamesProvider = StreamProvider.autoDispose<PodcastNames>((ref) async* {
  final c = ref.watch(clientProvider);
  final online = ref.watch(repoProvider.select((r) => r.online));
  final kept = _cachedShows();
  if (c == null || !online) {
    yield PodcastNames(kept);
    return;
  }
  if (kept.isNotEmpty) yield PodcastNames(kept, complete: false);
  final link = ref.keepAlive();
  final done = Timer(const Duration(minutes: 10), link.close);
  ref.onDispose(done.cancel);
  try {
    yield PodcastNames(await c.podcastsWithEpisodes());
  } catch (_) {
    link.close(); // (ask again the next time)
    yield PodcastNames(kept, supported: kept.isNotEmpty); // away, or a server without podcast support
  }
});

/// Plays an episode known by its id (a recent search), at the place you were in it.
Future<void> playEpisodeAgain(WidgetRef ref, Song e) async {
  PodcastEpisode? now;
  try {
    now = await ref.read(clientProvider)?.podcastEpisode(e.id);
  } catch (_) {}
  return audioHandler.playEpisode(
    now ??
        PodcastEpisode(
          id: e.id,
          channelId: e.albumId,
          title: e.title,
          show: e.album,
          coverArt: e.coverArt,
          suffix: e.suffix,
          duration: e.duration ?? 0,
        ),
  );
}

void refreshPodcastViews(WidgetRef ref, [String? channelId]) {
  ref.invalidate(podcastNamesProvider);
  ref.invalidate(podcastsProvider);
  ref.invalidate(newestEpisodesProvider);
  if (channelId != null) ref.invalidate(podcastProvider(channelId));
}

/// The podcaster page for a show's maker: [name] when known, otherwise worked out from the show.
String podcasterPath({String name = '', String show = ''}) => Uri(
  path: '/podcaster',
  queryParameters: {if (name.isNotEmpty) 'name': name, if (show.isNotEmpty) 'show': show},
).toString();

/// Follows a show on your server by its feed address. True when it worked.
Future<bool> followPodcast(BuildContext context, WidgetRef ref, String url, String name) async {
  final c = ref.read(clientProvider);
  if (c == null) return false;
  try {
    await c.subscribePodcast(url);
    refreshPodcastViews(ref);
    if (context.mounted) toast(context, 'Following $name. New episodes download to your server.');
    return true;
  } catch (e) {
    if (context.mounted) toast(context, "Couldn't add it: $e");
    return false;
  }
}

String _ago(DateTime? d) {
  if (d == null) return '';
  final days = DateTime.now().difference(d).inDays;
  if (days < 1) return 'Today';
  if (days < 2) return 'Yesterday';
  if (days < 7) return '$days days ago';
  const m = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return '${m[d.month - 1]} ${d.day}${d.year != DateTime.now().year ? ', ${d.year}' : ''}';
}

String _length(int seconds) {
  if (seconds <= 0) return '';
  final h = seconds ~/ 3600, min = (seconds % 3600) ~/ 60;
  return h > 0 ? '$h h ${min.toString().padLeft(2, '0')} min' : '${(seconds / 60).round()} min';
}

// ── Library tab ──
class PodcastsTab extends ConsumerWidget {
  const PodcastsTab({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final online = ref.watch(repoProvider).online;
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      floatingActionButton: online && !isDesktop
          ? FloatingActionButton.extended(
              icon: const Icon(Icons.add),
              label: const Text('Add podcast'),
              onPressed: () => context.push('/podcasts/add'),
            )
          : null,
      body: AsyncView(ref.watch(podcastsProvider), (List<PodcastChannel> list) {
        if (list.isEmpty) {
          final empty = EmptyState(
            online ? Icons.podcasts_rounded : Icons.cloud_off_rounded,
            online ? 'No podcasts yet' : "Can't reach your server",
            hint: online
                ? '$tapWord Add podcast to find one.'
                : 'Your shows appear here once the app has seen them online.',
            scrolls: true,
          );
          if (!online || !isDesktop) return empty;
          return Column(
            children: [
              AddButton('Add podcast', onPressed: () => context.push('/podcasts/add')),
              Expanded(child: empty),
            ],
          );
        }
        if (isDesktop) return _PodcastGrid(list, online: online);
        return RefreshIndicator(
          onRefresh: () async {
            try {
              await ref.read(clientProvider)?.refreshPodcasts();
            } catch (_) {}
            await Future.delayed(const Duration(seconds: 2));
            refreshPodcastViews(ref);
          },
          child: ListView(
            padding: EdgeInsets.only(bottom: isDesktop ? 24 : 96),
            children: [
              if (online && isDesktop) AddButton('Add podcast', onPressed: () => context.push('/podcasts/add')),
              for (final p in list)
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  leading: Cover(p.coverArt, size: 56, radius: 10, icon: Icons.podcasts_rounded),
                  title: Text(p.title, style: t.titleSmall, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(
                    [if (p.author.isNotEmpty) p.author, if (p.latest != null) 'Latest: ${_ago(p.latest)}'].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: p.unplayed > 0
                      ? Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(color: cs.primary, borderRadius: BorderRadius.circular(AppLook.of(context).r(5))),
                          child: Text(
                            p.unplayed > 99 ? '99+' : '${p.unplayed}',
                            style: t.labelSmall?.copyWith(color: cs.onPrimary, fontWeight: FontWeight.w700),
                          ),
                        )
                      : null,
                  onTap: () => context.push('/podcast/${p.id}'),
                ),
            ],
          ),
        );
      }, onRetry: () => ref.invalidate(podcastsProvider)),
    );
  }
}

/// Desktop: your shows as covers in a grid, like Playlists and Albums; new episodes counted on the cover's
/// corner.
class _PodcastGrid extends StatelessWidget {
  const _PodcastGrid(this.shows, {required this.online});
  final List<PodcastChannel> shows;
  final bool online;

  @override
  Widget build(BuildContext context) {
    return CustomScrollView(
      slivers: [
        if (online) SliverToBoxAdapter(child: AddButton('Add podcast', onPressed: () => context.push('/podcasts/add'))),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
          sliver: SliverGrid(
            gridDelegate: coverGrid(context),
            delegate: SliverChildBuilderDelegate(childCount: shows.length, (context, i) => PodcastCard(shows[i])),
          ),
        ),
      ],
    );
  }
}

/// A show as a card (the grid on the desktop, a row in Search): its cover with the new episodes counted in the
/// corner, its name, and who makes it.
class PodcastCard extends StatelessWidget {
  const PodcastCard(this.p, {super.key, this.width, this.onOpen});
  final PodcastChannel p;
  final double? width; // default: as wide as there's room for (a grid)
  final VoidCallback? onOpen; // told when it's opened (search remembers it)

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final look = AppLook.of(context);
    final line = [if (p.author.isNotEmpty) p.author, if (p.latest != null) 'Latest: ${_ago(p.latest)}'].join(' · ');
    final card = Tappable(
      onTap: () {
        onOpen?.call();
        context.push('/podcast/${p.id}');
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 1,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Cover(p.coverArt, size: double.infinity, radius: 14, icon: Icons.podcasts_rounded),
                if (p.unplayed > 0)
                  Positioned(
                    top: 8,
                    right: 8,
                    child: Semantics(
                      label: plural(p.unplayed, 'new episode'),
                      excludeSemantics: true,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: cs.primary,
                          borderRadius: BorderRadius.circular(look.r(6)),
                          boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 6)],
                        ),
                        child: Text(
                          p.unplayed > 99 ? '99+' : '${p.unplayed}',
                          style: t.labelSmall?.copyWith(color: cs.onPrimary, fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text(p.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.titleSmall),
          if (line.isNotEmpty)
            Text(
              line,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
        ],
      ),
    );
    return width == null ? card : SizedBox(width: width, child: card);
  }
}

// ── A show ──
class PodcastScreen extends ConsumerStatefulWidget {
  const PodcastScreen({super.key, required this.id});
  final String id;
  @override
  ConsumerState<PodcastScreen> createState() => _PodcastScreenState();
}

class _PodcastScreenState extends ConsumerState<PodcastScreen> {
  bool _aboutOpen = false, _hidePlayed = false;
  int _shown = 50;
  final _title = ScrollTitle();

  @override
  Widget build(BuildContext context) {
    final p = ref.watch(podcastProvider(widget.id));
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      // desktop: the header's art runs under a see-through bar, as on an album's page
      extendBodyBehindAppBar: isDesktop,
      appBar: AppBar(
        backgroundColor: isDesktop ? overArtBar(context) : null,
        surfaceTintColor: isDesktop ? Colors.transparent : null,
        title: isDesktop ? _title.title(p.value?.title ?? '') : null,
        actions: [
          if (p.value != null)
            PopupMenuButton<String>(
              onSelected: (v) async {
                final c = ref.read(clientProvider);
                final ch = p.value!;
                if (c == null) return;
                try {
                  if (v == 'unsubscribe') {
                    if (!await confirm(
                      context,
                      'Unfollow ${ch.title}?',
                      'Its episodes on your server are deleted.',
                      ok: 'Unfollow',
                    )) {
                      return;
                    }
                    await c.unsubscribePodcast(ch.id);
                    refreshPodcastViews(ref);
                    if (context.mounted) context.pop();
                  } else if (v == 'refresh') {
                    await c.refreshPodcasts();
                    await Future.delayed(const Duration(seconds: 3));
                    refreshPodcastViews(ref, ch.id);
                  }
                } catch (e) {
                  if (context.mounted) toast(context, "Couldn't do that: $e");
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'refresh', child: Text('Check for new episodes')),
                PopupMenuItem(value: 'unsubscribe', child: Text('Unfollow')),
              ],
            ),
        ],
      ),
      body: _title.wrap(AsyncView(p, (PodcastChannel? ch) {
        if (ch == null) return const Center(child: Text('This podcast needs your server'));
        final eps = ch.episodes.where((e) => !_hidePlayed || !e.played).toList();
        final resume = ch.episodes.where((e) => e.inProgress).firstOrNull;
        final next = resume ?? ch.episodes.where((e) => !e.played).firstOrNull;
        // under the show's name: who makes it, how many episodes
        final lines = <Widget>[
          if (ch.author.isNotEmpty)
            // its own button for screen readers ("About …"), not read as part of the header
            Semantics(
              container: true,
              button: true,
              label: 'About ${ch.author}',
              excludeSemantics: true,
              onTap: () => context.push(podcasterPath(name: ch.author, show: ch.id)),
              // a link like every other name: underlined when pointed at, no gray box
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: NameLink(
                        ch.author,
                        phoneToo: true,
                        onTap: () => context.push(podcasterPath(name: ch.author, show: ch.id)),
                        style: t.bodyMedium?.copyWith(color: cs.primary, fontWeight: FontWeight.w600),
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, size: 18, color: cs.primary),
                  ],
                ),
              ),
            ),
          if (!isDesktop) const SizedBox(height: 4),
          Text(
            [
              plural(
                ch.episodeCount > ch.episodes.length ? ch.episodeCount : ch.episodes.length,
                'episode',
              ),
              if (ch.unplayed > 0) '${ch.unplayed} new',
            ].join(' · '),
            style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
          if (ch.error.isNotEmpty)
            Text("Couldn't check for new episodes", style: t.bodySmall?.copyWith(color: cs.error)),
        ];
        return RefreshIndicator(
          onRefresh: () async => ref.invalidate(podcastProvider(widget.id)),
          child: ListView(
            padding: const EdgeInsets.only(bottom: 96),
            children: [
              if (isDesktop)
                // the same header as an album's: the cover's colours behind, a big title beside it
                CollectionHeader(cover: ch.coverArt, title: ch.title, icon: Icons.podcasts_rounded, lines: lines)
              else
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Cover(ch.coverArt, size: 120, radius: 14, icon: Icons.podcasts_rounded),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(ch.title, style: t.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
                            ...lines,
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              if (next != null)
                Padding(
                  padding: EdgeInsets.fromLTRB(isDesktop ? 24 : 20, isDesktop ? 12 : 4, 20, 4),
                  child: DesktopWidth(
                    max: 440,
                    child: FilledButton.icon(
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: Text(
                        resume != null ? 'Resume: ${resume.title}' : 'Play latest: ${next.title}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onPressed: () => audioHandler.playEpisode(next),
                    ),
                  ),
                ),
              if (ch.description.isNotEmpty)
                Padding(
                  padding: EdgeInsets.fromLTRB(isDesktop ? 24 : 20, 8, 20, 0),
                  child: InkWell(
                    onTap: () => setState(() => _aboutOpen = !_aboutOpen),
                    child: Text(
                      ch.description,
                      maxLines: _aboutOpen ? null : 3,
                      overflow: _aboutOpen ? null : TextOverflow.ellipsis,
                      style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 0),
                child: Row(
                  children: [
                    Text('Episodes', style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                    const Spacer(),
                    FilterChip(
                      label: const Text('Hide played'),
                      selected: _hidePlayed,
                      onSelected: (v) => setState(() => _hidePlayed = v),
                    ),
                  ],
                ),
              ),
              for (final e in eps.take(_shown)) EpisodeTile(e),
              if (eps.length > _shown)
                Center(
                  child: TextButton(
                    onPressed: () => setState(() => _shown += 100),
                    child: Text('Show more (${eps.length - _shown} older)'),
                  ),
                ),
            ],
          ),
        );
      }, onRetry: () => ref.invalidate(podcastProvider(widget.id)))),
    );
  }
}

class EpisodeTile extends ConsumerWidget {
  const EpisodeTile(this.e, {super.key, this.showCover = false, this.onOpen});
  final PodcastEpisode e;
  final VoidCallback? onOpen; // told when it's played (search remembers it)
  final bool showCover;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final playing = ref.watch(mediaItemProvider.select((m) => m.value?.id == e.id));
    final (progress, onPhone) = ref.watch(
      downloadsProvider.select((d) => (d.progress[e.id], d.files.containsKey(e.id))),
    );
    final offline = ref.watch(offlineProvider);
    final left = e.inProgress && e.duration > 0 ? e.duration - e.position ~/ 1000 : null;
    void play() {
      onOpen?.call();
      audioHandler.playEpisode(e);
    }

    return InkWell(
      onTap: () => offline && !onPhone
          ? toast(context, "This episode isn't downloaded, and your server can't be reached")
          : play(),
      onSecondaryTap: () => showEpisodeMenu(context, ref, e),
      onLongPress: () => showEpisodeMenu(context, ref, e),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 4, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (showCover)
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Cover(e.coverArt, size: 52, radius: 8, icon: Icons.podcasts_rounded),
              ),
            Expanded(
              child: Opacity(
                opacity: e.played || (offline && !onPhone) ? 0.55 : 1,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(text: _ago(e.published)),
                          if (showCover && e.show.isNotEmpty) ...[
                            if (e.published != null) const TextSpan(text: ' · '),
                            WidgetSpan(
                              alignment: PlaceholderAlignment.baseline,
                              baseline: TextBaseline.alphabetic,
                              child: NameLink(
                                e.show,
                                to: podcasterPath(name: e.author, show: e.channelId),
                                phoneToo: true,
                                style: t.labelSmall?.copyWith(color: cs.primary, fontWeight: FontWeight.w600),
                              ),
                            ),
                          ],
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      e.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: t.bodyLarge?.copyWith(fontWeight: FontWeight.w600, color: playing ? cs.primary : null),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        if (e.played)
                          Padding(
                            padding: const EdgeInsets.only(right: 4),
                            child: Icon(Icons.check_circle_rounded, size: 14, color: cs.primary),
                          ),
                        if (onPhone)
                          Padding(
                            padding: const EdgeInsets.only(right: 4),
                            child: Icon(Icons.arrow_circle_down_rounded, size: 14, color: cs.primary),
                          ),
                        Text(
                          e.played
                              ? 'Played'
                              : left != null
                              ? '${_length(left)} left'
                              : _length(e.duration),
                          style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                        ),
                        if (e.inProgress && e.duration > 0) ...[
                          const SizedBox(width: 8),
                          SizedBox(
                            width: 60,
                            child: LinearProgressIndicator(
                              value: (e.position / 1000 / e.duration).clamp(0, 1).toDouble(),
                              minHeight: 3,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ],
                        if (progress != null) ...[
                          const SizedBox(width: 8),
                          SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2, value: progress > 0 ? progress : null),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ),
            IconButton(
              tooltip: playing ? 'Playing' : 'Play',
              icon: Icon(playing ? Icons.graphic_eq_rounded : Icons.play_circle_outline_rounded, color: cs.primary),
              onPressed: play,
            ),
            IconButton(tooltip: 'More', icon: const Icon(Icons.more_horiz_rounded), onPressed: () => showEpisodeMenu(context, ref, e)),
          ],
        ),
      ),
    );
  }
}

Future<void> showEpisodeMenu(BuildContext context, WidgetRef ref, PodcastEpisode e) async {
  final dl = ref.read(downloadsProvider);
  final onPhone = dl.files.containsKey(e.id);
  await showAppSheet(
    context: context,
    menu: true, // the desktop: a menu where the mouse is
    useRootNavigator: true,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) {
      Future<void> act(Future<void> Function() f, [String? done]) async {
        Navigator.pop(ctx);
        try {
          await f();
          refreshPodcastViews(ref, e.channelId);
          if (done != null && context.mounted) toast(context, done);
        } catch (err) {
          if (context.mounted) toast(context, "Couldn't do that: $err");
        }
      }

      final c = ref.read(clientProvider);
      final atPath = GoRouter.of(context).routerDelegate.currentConfiguration.uri.path;
      return SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(e.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                subtitle: e.show.isEmpty ? null : Text(e.show),
              ),
              const Divider(height: 1),
              if (e.channelId.isNotEmpty && atPath != '/podcast/${e.channelId}')
                MenuTile(
                  leading: const Icon(Icons.podcasts_rounded),
                  title: const Text('Go to show'),
                  onTap: () {
                    Navigator.pop(ctx);
                    context.push('/podcast/${e.channelId}');
                  },
                ),
              if (e.author.isNotEmpty || e.channelId.isNotEmpty)
                MenuTile(
                  leading: const Icon(Icons.person_outline),
                  title: Text(e.author.isNotEmpty ? 'About ${e.author}' : 'About the show'),
                  onTap: () {
                    Navigator.pop(ctx);
                    context.push(podcasterPath(name: e.author, show: e.channelId));
                  },
                ),
              if (e.author.isNotEmpty || e.channelId.isNotEmpty) const MenuDivider(),
              MenuTile(
                leading: const Icon(Icons.play_arrow_rounded),
                title: Text(e.inProgress ? 'Resume' : 'Play'),
                onTap: () => act(() => audioHandler.playEpisode(e)),
              ),
              if (e.inProgress)
                MenuTile(
                  leading: const Icon(Icons.replay_rounded),
                  title: const Text('Play from the start'),
                  onTap: () => act(() => audioHandler.playSongs([e.toSong()])),
                ),
              MenuTile(
                leading: const Icon(Icons.playlist_add_rounded),
                title: const Text('Play next'),
                onTap: () => act(() {
                  if (e.inProgress) episodePlaceSeen(e.id, e.position);
                  return audioHandler.playNext([e.toSong()]);
                }, 'Plays next'),
              ),
              const MenuDivider(),
              if (c != null)
                MenuTile(
                  leading: Icon(e.played ? Icons.radio_button_unchecked : Icons.check_circle_outline_rounded),
                  title: Text(e.played ? 'Mark as not played' : 'Mark as played'),
                  onTap: () => act(() => c.podcastProgress(e.id, played: !e.played)),
                ),
              if (c != null)
                MenuTile(
                  leading: Icon(e.downloaded ? Icons.cloud_off_outlined : Icons.cloud_download_outlined),
                  title: Text(e.downloaded ? 'Remove from your server' : 'Save on your server'),
                  subtitle: Text(
                    e.downloaded ? 'It will stream from the podcast again' : 'Kept even if the podcast removes it',
                  ),
                  onTap: () => act(
                    () => c.keepEpisodeOnServer(e.id, !e.downloaded),
                    e.downloaded ? 'Removed from your server' : 'Saving on your server',
                  ),
                ),
              if (can.downloads)
              MenuTile(
                leading: Icon(onPhone ? Icons.delete_outline : Icons.download_rounded),
                title: Text(onPhone ? 'Remove from $deviceWord' : 'Download to $deviceWord'),
                onTap: () => act(
                  () => onPhone
                      ? ref.read(downloadsProvider.notifier).remove([e.id])
                      : ref.read(downloadsProvider.notifier).download([e.toSong()], manual: true),
                  onPhone ? 'Removed from the $deviceWord' : 'Downloading',
                ),
              ),
              if (e.description.isNotEmpty) const MenuDivider(),
              if (e.description.isNotEmpty)
                MenuTile(
                  leading: const Icon(Icons.notes_rounded),
                  title: const Text('Show notes'),
                  onTap: () {
                    Navigator.pop(ctx);
                    showDialog(
                      context: context,
                      builder: (d) => AlertDialog(
                        title: Text(e.title),
                        content: SingleChildScrollView(child: SelectableText(e.description)),
                        actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('Close'))],
                      ),
                    );
                  },
                ),
            ],
          ),
        ),
      );
    },
  );
}

// ── Finding podcasts (Apple's public podcast directory; only the search words are sent) ──
class AddPodcastScreen extends ConsumerStatefulWidget {
  const AddPodcastScreen({super.key, this.initialQuery = ''});
  final String initialQuery; // from Search: look for this at once
  @override
  ConsumerState<AddPodcastScreen> createState() => _AddPodcastScreenState();
}

class _AddPodcastScreenState extends ConsumerState<AddPodcastScreen> {
  final _ctl = TextEditingController();
  Timer? _debounce;
  Future<List<Map<String, dynamic>>>? _results;
  final _adding = <String>{}, _added = <String>{};

  @override
  void initState() {
    super.initState();
    final q = widget.initialQuery.trim();
    if (q.isEmpty) return;
    _ctl.text = q;
    _results = _search(q);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _ctl.dispose();
    super.dispose();
  }

  static Future<List<Map<String, dynamic>>> _search(String q) async {
    final r = await http
        .get(
          Uri.https('itunes.apple.com', '/search', {'media': 'podcast', 'limit': '25', 'term': q}),
          headers: {'User-Agent': 'Encore music player'},
        )
        .timeout(const Duration(seconds: 10));
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    final list = j is Map && j['results'] is List ? j['results'] as List : const [];
    return [
      for (final e in list)
        if (e is Map && '${e['feedUrl'] ?? ''}'.startsWith('http')) e.cast<String, dynamic>(),
    ];
  }

  Future<void> _add(String url, String name) async {
    setState(() => _adding.add(url));
    final ok = await followPodcast(context, ref, url, name);
    if (mounted) setState(() => _adding.remove(url));
    if (ok && mounted) setState(() => _added.add(url));
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    Future<void> feed() async {
      final url = await askText(context, 'Podcast feed (RSS) address', 'https://…');
      if (url != null && url.trim().startsWith('http')) await _add(url.trim(), 'it');
    }

    return Scaffold(
      appBar: AppBar(
        title: const PageTitle('Add podcast'),
        actions: [
          // a narrow phone, or large text: the words left the page's title as "Ad…", so there it's an icon
          if (MediaQuery.sizeOf(context).width / MediaQuery.textScalerOf(context).scale(1) < 330)
            IconButton(tooltip: 'Feed address', icon: const Icon(Icons.link), onPressed: feed)
          else
            TextButton.icon(icon: const Icon(Icons.link), label: const Text('Feed address'), onPressed: feed),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: SearchBar(
              controller: _ctl,
              hintText: 'Search podcasts',
              leading: const Icon(Icons.search),
              elevation: const WidgetStatePropertyAll(0),
              onChanged: (q) {
                _debounce?.cancel();
                _debounce = Timer(const Duration(milliseconds: 450), () {
                  if (mounted) setState(() => _results = q.trim().isEmpty ? null : _search(q.trim()));
                });
              },
            ),
          ),
          Expanded(
            child: _results == null
                ? const EmptyState(Icons.podcasts_rounded, 'Find a podcast', hint: 'Search by its name or its host.', scrolls: true)
                : FutureBuilder<List<Map<String, dynamic>>>(
                    future: _results,
                    builder: (_, snap) {
                      if (snap.connectionState != ConnectionState.done) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      if (snap.hasError) {
                        return const EmptyState(
                          Icons.cloud_off_rounded,
                          "Couldn't search right now",
                          hint: 'Check your connection and try again.',
                          scrolls: true,
                        );
                      }
                      final list = snap.data ?? const [];
                      if (list.isEmpty) {
                        return const EmptyState(Icons.search_off_rounded, 'Nothing found', hint: 'Try other words.', scrolls: true);
                      }
                      return ListView(
                        children: [
                          for (final p in list)
                            ListTile(
                              leading: ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Image.network(
                                  '${p['artworkUrl100'] ?? ''}',
                                  width: 52,
                                  height: 52,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, _, _) =>
                                      const SizedBox(width: 52, height: 52, child: Icon(Icons.podcasts_rounded)),
                                ),
                              ),
                              title: Text('${p['collectionName'] ?? ''}', maxLines: 1, overflow: TextOverflow.ellipsis),
                              subtitle: Text(
                                [
                                  '${p['artistName'] ?? ''}',
                                  if (p['trackCount'] != null) '${p['trackCount']} episodes',
                                ].where((x) => x.isNotEmpty).join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                              ),
                              trailing: _added.contains(p['feedUrl'])
                                  ? Icon(Icons.check_circle, color: cs.primary)
                                  : _adding.contains(p['feedUrl'])
                                  ? const SizedBox(
                                      width: 24,
                                      height: 24,
                                      child: CircularProgressIndicator(strokeWidth: 2),
                                    )
                                  : IconButton(
                                      tooltip: 'Follow',
                                      icon: const Icon(Icons.add_circle_outline),
                                      onPressed: () => _add('${p['feedUrl']}', '${p['collectionName'] ?? 'it'}'),
                                    ),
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

/// Home shelf: the newest episodes of the shows you follow.
class NewEpisodesShelf extends ConsumerWidget {
  const NewEpisodesShelf({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final eps = (ref.watch(newestEpisodesProvider).value ?? const <PodcastEpisode>[]).where((e) => !e.played).toList();
    if (eps.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionTitle('New episodes', onMore: () => context.go('/library?tab=1')),
        for (final e in eps.take(4)) EpisodeTile(e, showCover: true),
      ],
    );
  }
}
