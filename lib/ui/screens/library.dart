import 'package:material_ui/material_ui.dart';
import '../../core/platform.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/appearance.dart';
import '../../core/settings.dart';
import '../../data/follows.dart';
import '../../data/library.dart';
import '../../data/resync.dart';
import '../../data/library_pins.dart';
import '../../data/models.dart';
import '../../data/playlist_covers.dart';
import '../../playback/handler.dart';
import '../actions.dart';
import '../state.dart';
import '../widgets.dart';
import 'browse.dart' show CollectionHeader;
import 'getting.dart' show GettingTile;
import 'local_music.dart' show LocalMusicTile;
import 'smart_playlist.dart';
import 'podcasts.dart';

const _sortTypes = {
  AlbumSort.recent: ('recent', 'Recently played'),
  AlbumSort.newest: ('newest', 'Recently added'),
  AlbumSort.alphabetical: ('alphabeticalByName', 'Name'),
  AlbumSort.artist: ('alphabeticalByArtist', 'Artist'),
  AlbumSort.year: ('byYear', 'Year'),
  AlbumSort.frequent: ('frequent', 'Most played'),
  AlbumSort.starred: ('starred', 'Liked'),
  AlbumSort.random: ('random', 'Random'),
};

class LibraryScreen extends ConsumerWidget {
  const LibraryScreen({super.key, this.initialTab = 0, this.asked});
  final int initialTab;

  /// The tab the address names and which time it was asked for. A new one is gone to also when the Library is open
  /// already; without one (the bar at the bottom) it stays on the tab it's on.
  final (int, Object?)? asked;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return DefaultTabController(
      length: 7,
      initialIndex: initialTab,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Library'),
          actions: [
            // desktop: Folders and Radio stations are in the sidebar
            if (!isDesktop)
            IconButton(
              icon: const Icon(Icons.folder_outlined),
              tooltip: 'Folders',
              onPressed: () => context.push('/folders'),
            ),
            if (!isDesktop)
            IconButton(
              icon: const Icon(Icons.cell_tower_rounded),
              tooltip: 'Radio stations',
              onPressed: () => context.push('/radio'),
            ),
          ],
          bottom: const PreferredSize(
            preferredSize: Size.fromHeight(52),
            child: Padding(padding: EdgeInsets.only(bottom: 8), child: _Tabs()),
          ),
        ),
        body: _GoToTab(
          asked,
          child: const TabBarView(
            children: [
              _PlaylistsTab(),
              PodcastsTab(),
              AlbumsTab(),
              _ArtistsTab(),
              _SongsTab(),
              _FavouritesTab(),
              _GenresTab(),
            ],
          ),
        ),
      ),
    );
  }
}

/// See [LibraryScreen.asked].
class _GoToTab extends StatefulWidget {
  const _GoToTab(this.asked, {required this.child});
  final (int, Object?)? asked;
  final Widget child;
  @override
  State<_GoToTab> createState() => _GoToTabState();
}

class _GoToTabState extends State<_GoToTab> {
  @override
  void didUpdateWidget(_GoToTab old) {
    super.didUpdateWidget(old);
    final to = widget.asked;
    if (to == null || to == old.asked) return;
    // (not while the page is being built: the tabs hear of it at once)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) DefaultTabController.of(context).index = to.$1.clamp(0, 6);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _Tabs extends StatelessWidget {
  const _Tabs();
  @override
  Widget build(BuildContext context) {
    final bar = TabBar(
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      // the phone: the first tab's name starts under the page's title (it sat 10 px to its right)
      padding: isDesktop ? const EdgeInsets.symmetric(horizontal: 8) : const EdgeInsets.only(right: 8),
      labelPadding: isDesktop ? null : const EdgeInsets.symmetric(horizontal: 16),
      // desktop: the tab is in the address, so the sidebar shows where you are (Songs, Genres…) and back returns
      onTap: isDesktop ? (i) => GoRouter.of(context).go('/library?tab=$i') : null,
      tabs: const [
        Tab(text: 'Playlists', height: 36),
        Tab(text: 'Podcasts', height: 36),
        Tab(text: 'Albums', height: 36),
        Tab(text: 'Artists', height: 36),
        Tab(text: 'Songs', height: 36),
        Tab(text: 'Liked', height: 36),
        Tab(text: 'Genres', height: 36),
      ],
    );
    // desktop: on the left under the title, like the rest of the page. The phone: seven tabs are wider than the
    // screen, and the ones that run off its edges fade out there
    return isDesktop ? Align(alignment: Alignment.centerLeft, child: bar) : EdgeFade(child: bar);
  }
}

/// Paged album grid / list with sort choice. Also used for "see all" from the home screen.
class AlbumsTab extends ConsumerStatefulWidget {
  const AlbumsTab({super.key, this.fixedType});
  final String? fixedType;
  @override
  ConsumerState<AlbumsTab> createState() => _AlbumsTabState();
}

class _AlbumsTabState extends ConsumerState<AlbumsTab> {
  void _safeSetState(VoidCallback f) {
    if (mounted) setState(f);
  }

  final _albums = <Album>[];
  int _from = 0; // where the next page starts
  bool _loading = false, _done = false;
  bool _bare = false; // there are no albums at all (not only none in this order)
  String? _error;
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  bool get _playedOnly => _type == 'recent' || _type == 'frequent';
  String get _type => widget.fixedType ?? _sortTypes[ref.read(settingsProvider).albumSort]!.$1;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 600) _more();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _more());
  }

  /// Once a page is in, or the window has another size: another page where what's there leaves nothing to scroll (a
  /// very large window). Not after an error, which would be asked for over and over.
  void _fill() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && _error == null && _scroll.hasClients && _scroll.position.extentAfter < 600) _more();
  });

  void _sort(AlbumSort by) {
    ref.read(settingsProvider.notifier).update({'albumSort': by.name});
    _reset();
  }

  int _asked = 0; // goes up when the list starts over: a page asked for before that isn't added to it

  Future<void> _reset() async {
    _asked++;
    _safeSetState(() {
      _albums.clear();
      _from = 0;
      _done = false;
      _loading = false;
      _error = null;
    });
    await _more();
  }

  Future<void> _more() async {
    if (_loading || _done) return;
    final asked = _asked;
    _safeSetState(() => _loading = true);
    try {
      final repo = ref.read(repoProvider);
      final page = _type == 'starred'
          ? (await repo.starred()).albums
          : await repo.albums(_type, size: 60, offset: _from);
      // nothing played: or is there nothing to play?
      final bare = page.isEmpty && _from == 0 && _playedOnly && (await repo.albums('alphabeticalByName', size: 1)).isEmpty;
      if (asked != _asked) return;
      _safeSetState(() {
        _error = null;
        _bare = bare;
        _from += page.length;
        _albums.addAll(page.where((a) => !a.isLookup));
        _done = page.length < 60 || _type == 'starred' || _type == 'random' && _albums.length >= 240;
      });
    } catch (e) {
      if (asked == _asked) _safeSetState(() => _error = '$e');
    } finally {
      if (asked == _asked) {
        _safeSetState(() => _loading = false);
        _fill();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final grid = ref.watch(settingsProvider.select((s) => s.albumGrid));
    final sort = ref.watch(settingsProvider.select((s) => s.albumSort));
    ref.listen(
      repoProvider.select((r) => (r.online, r.client)),
      (_, _) => _reset(),
    ); // went on/offline, or another server
    ref.listen(resyncsProvider, (_, _) => _reset()); // "Resync with the server": the list again, from the top
    final header = widget.fixedType != null
        ? null
        : Padding(
            // the phone: the sort button's icon starts at the page's margin, under the tabs' first name
            padding: EdgeInsets.fromLTRB(isDesktop ? 12 : 4, 8, 4, 0),
            child: Row(
              children: [
                MenuAnchor(
                  builder: (ctx, ctl, _) => TextButton.icon(
                    icon: const Icon(Icons.sort),
                    label: Text(_sortTypes[sort]!.$2),
                    onPressed: () => ctl.isOpen ? ctl.close() : ctl.open(),
                  ),
                  menuChildren: [
                    for (final e in _sortTypes.entries)
                      MenuItemButton(
                        leadingIcon: Icon(e.key == sort ? Icons.check : null),
                        onPressed: () => _sort(e.key),
                        child: Text(e.value.$2),
                      ),
                  ],
                ),
                const Spacer(),
                IconButton(
                  tooltip: grid ? 'Show as a list' : 'Show as a grid',
                  icon: Icon(grid ? Icons.view_list_outlined : Icons.grid_view_outlined),
                  onPressed: () => ref.read(settingsProvider.notifier).update({'albumGrid': !grid}),
                ),
              ],
            ),
          );
    if (_error != null && _albums.isEmpty) {
      return AsyncView<void>(AsyncError(_error!, StackTrace.empty), (_) => const SizedBox(), onRetry: _reset);
    }
    return RefreshIndicator(
      onRefresh: _reset,
      child: NotificationListener<ScrollMetricsNotification>(onNotification: (_) {
        _fill();
        return false;
      }, child: CustomScrollView(
        controller: _scroll,
        slivers: [
          if (header != null) SliverToBoxAdapter(child: header),
          if (grid)
            SliverPadding(
              // the grid's left edge is in line with the page title
              padding: isDesktop ? const EdgeInsets.fromLTRB(16, 4, 16, 24) : const EdgeInsets.fromLTRB(16, 4, 16, 8),
              sliver: SliverGrid(
                gridDelegate: coverGrid(context),
                delegate: SliverChildBuilderDelegate(
                  (_, i) => AlbumCard(_albums[i], width: double.infinity),
                  childCount: _albums.length,
                ),
              ),
            )
          else
            SliverList.builder(
              itemCount: _albums.length,
              itemBuilder: (_, i) {
                final a = _albums[i];
                // the album's menu: a long press on the phone, a right click on the desktop
                void menu() => showAlbumMenu(context, ref, a);
                return GestureDetector(onSecondaryTap: menu, child: ListTile(
                  leading: Cover(a.coverArt, size: AppLook.of(context).compact ? 44 : 52),
                  title: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: isDesktop && a.artistId.isNotEmpty
                      ? Row(
                          children: [
                            Flexible(child: NameLink(a.artist, to: NameLink.artistOf(a.artistId))),
                            if (a.year != null) Text(' · ${a.year}'),
                          ],
                        )
                      : Text([a.artist, if (a.year != null) '${a.year}'].join(' · '), maxLines: 1),
                  onTap: () => context.push('/album/${a.id}'),
                  onLongPress: menu,
                ));
              },
            ),
          if (_loading)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              ),
            ),
          if (!_loading && _done && _albums.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: switch (_type) {
                'starred' => const EmptyState(
                  Icons.album_outlined,
                  'No liked albums yet',
                  hint: 'Like an album and it shows up here.',
                ),
                // these two have only what this account has played (offline, the downloaded ones stand in for them)
                'recent' || 'frequent' when !_bare && ref.watch(repoProvider).online => EmptyState(
                  Icons.album_outlined,
                  'Nothing played yet',
                  hint: 'Albums show up here once you\'ve played something from them.',
                  action: widget.fixedType != null
                      ? null
                      : FilledButton.tonal(
                          onPressed: () => _sort(AlbumSort.alphabetical),
                          child: const Text('Show all albums'),
                        ),
                ),
                'recent' when !ref.watch(repoProvider).online => EmptyState(
                  Icons.album_outlined,
                  'No downloaded albums yet',
                  hint: 'You\'re offline. The albums you have songs downloaded from show up here.',
                ),
                _ => const EmptyState(
                  Icons.album_outlined,
                  'No albums yet',
                  hint: 'They show up here once your server has scanned your music.',
                ),
              },
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 16)),
        ],
      )),
    );
  }
}

class AlbumListScreen extends StatelessWidget {
  const AlbumListScreen({super.key, required this.type, required this.title});
  final String type, title;
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(title)),
    body: AlbumsTab(fixedType: type),
  );
}

class _ArtistsTab extends ConsumerWidget {
  const _ArtistsTab();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncView(ref.watch(artistsProvider), (List<Artist> artists) {
      final list = artists.where((a) => !a.isLookup).toList();
      if (isDesktop) return _ArtistGrid(list);
      return RefreshIndicator(
        onRefresh: () async => ref.invalidate(artistsProvider),
        child: ListView.builder(
          itemCount: list.length + 1,
          itemBuilder: (_, i) {
            if (i == 0) return const _FollowingTile();
            final a = list[i - 1];
            return ListTile(
              leading: Cover(a.coverArt, size: 48, circle: true, icon: Icons.person),
              title: Text(a.name),
              subtitle: a.albumCount != null ? Text(plural(a.albumCount!, 'album')) : null,
              trailing: a.starred ? const Icon(Icons.favorite, size: 18) : null,
              onTap: () => context.push('/artist/${a.id}'),
            );
          },
        ),
      );
    }, onRetry: () => ref.invalidate(artistsProvider));
  }
}

/// Desktop: artists as round pictures in a grid, like the albums beside them (a list of rows left most of a wide
/// window empty). Built as they scroll into view: a library can have thousands.
class _ArtistGrid extends StatelessWidget {
  const _ArtistGrid(this.artists);
  final List<Artist> artists;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return CustomScrollView(
      slivers: [
        const SliverToBoxAdapter(child: _FollowingTile()),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          sliver: SliverGrid(
            gridDelegate: coverGrid(context),
            delegate: SliverChildBuilderDelegate(childCount: artists.length, (context, i) {
              final a = artists[i];
              return Tappable(
                onTap: () => context.push('/artist/${a.id}'),
                radius: 14,
                child: Column(
                  children: [
                    AspectRatio(
                      aspectRatio: 1,
                      child: Cover(a.coverArt, size: double.infinity, circle: true, icon: Icons.person_outline),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Flexible(
                          child: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.titleSmall),
                        ),
                        if (a.starred)
                          Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: Icon(Icons.favorite_rounded, size: 14, color: cs.primary, semanticLabel: 'Liked'),
                          ),
                      ],
                    ),
                    if (a.albumCount != null)
                      Text(
                        plural(a.albumCount!, 'album'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                  ],
                ),
              );
            }),
          ),
        ),
      ],
    );
  }
}

/// Top of the Artists tab: the artists you follow, with their new releases and shows.
class _FollowingTile extends ConsumerWidget {
  const _FollowingTile();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final n = ref.watch(followsProvider).length;
    return ListTile(
      leading: CircleAvatar(
        radius: 24,
        backgroundColor: cs.primaryContainer,
        child: Icon(Icons.how_to_reg_rounded, color: cs.onPrimaryContainer),
      ),
      title: const Text('Following'),
      subtitle: Text(n == 0 ? 'New releases and shows from artists you follow' : '${plural(n, 'artist')} · new releases · shows'),
      onTap: () => context.push('/following'),
    );
  }
}

class _SongsTab extends ConsumerStatefulWidget {
  const _SongsTab();
  @override
  ConsumerState<_SongsTab> createState() => _SongsTabState();
}

class _SongsTabState extends ConsumerState<_SongsTab> {
  void _safeSetState(VoidCallback f) {
    if (mounted) setState(f);
  }

  final _songs = <Song>[];
  bool _loading = false, _done = false;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 800) _more();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _more());
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  int _asked = 0; // goes up when the list starts over: a page asked for before that isn't added to it

  Future<void> _more() async {
    if (_loading || _done) return;
    final asked = _asked;
    _safeSetState(() => _loading = true);
    try {
      final page = await ref.read(repoProvider).allSongs(size: 200, offset: _songs.length);
      if (asked != _asked) return;
      _safeSetState(() {
        _songs.addAll(page);
        _done = page.length < 200;
      });
    } catch (_) {
      if (asked == _asked) _done = true;
    } finally {
      if (mounted && asked == _asked) _safeSetState(() => _loading = false);
    }
  }

  /// The list again, from the top.
  Future<void> _reset() async {
    _asked++;
    _safeSetState(() {
      _songs.clear();
      _done = false;
      _loading = false;
    });
    await _more();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(resyncsProvider, (_, _) => _reset()); // "Resync with the server": as the server has them now
    return ListView.builder(
      controller: _scroll,
      itemCount: _songs.length + 2,
      itemBuilder: (_, i) {
        if (i == 0) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (can.localFiles) const LocalMusicTile(), // files on this device that aren't on the server (local_music.dart)
              PlayButtons(
            source: 'songs',
            onPlay: () async =>
                audioHandler.playSongs(await ref.read(repoProvider).randomSongs(size: 500), source: 'songs'),
            onShuffle: () async => audioHandler.playSongs(
              await ref.read(repoProvider).randomSongs(size: 500),
              shuffle: true,
              source: 'songs',
            ),
              ),
            ],
          );
        }
        if (i == _songs.length + 1) {
          return _loading
              ? const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: CircularProgressIndicator()),
                )
              : const SizedBox(height: 16);
        }
        return SongTile(_songs[i - 1], list: _songs, index: i - 1);
      },
    );
  }
}

class _PlaylistsTab extends ConsumerWidget {
  const _PlaylistsTab();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final online = ref.watch(repoProvider).online;
    return Scaffold(
      floatingActionButton: online && !isDesktop
          ? FloatingActionButton.extended(
              icon: const Icon(Icons.add),
              label: const Text('New playlist'),
              onPressed: () => showNewPlaylistSheet(context, ref),
            )
          : null,
      body: AsyncView(ref.watch(playlistsProvider), (List<Playlist> lists) {
        final covers = ref.watch(playlistCoversProvider);
        if (isDesktop) return _PlaylistGrid(lists: lists, online: online);
        return RefreshIndicator(
          onRefresh: () async => ref.invalidate(playlistsProvider),
          child: ListView(
            children: [
              if (online && isDesktop) AddButton('New playlist', onPressed: () => showNewPlaylistSheet(context, ref)),
              const _LikedTile(),
              const GettingTile(),
              for (final pin in ref.watch(libraryPinsProvider)) _PinnedTile(pin),
              if (lists.isNotEmpty) const SectionTitle('Playlists'),
              for (final p in lists)
                GestureDetector(onSecondaryTap: () => showCollectionMenu(
                    context,
                    ref,
                    p.name,
                    () async => (await ref.read(repoProvider).playlist(p.id)).songs,
                    pin: LibraryPin('playlist', p.id, p.name, cover: p.coverArt, subtitle: 'Playlist'),
                  ), child: ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                  leading: Cover(
                    shownPlaylistCover(covers[p.id], p.coverArt),
                    size: 54,
                    icon: Icons.queue_music_rounded,
                  ),
                  title: Text(p.name, style: Theme.of(context).textTheme.titleSmall),
                  subtitle: Row(
                    children: [
                      if (ref.watch(downloadsProvider).pins.contains('playlist:${p.id}'))
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child: Icon(
                            Icons.arrow_circle_down_rounded,
                            size: 14,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ),
                      Text('${p.songCount ?? 0} songs · ${formatDuration(p.duration)}'),
                    ],
                  ),
                  onTap: () => context.push('/playlist/${p.id}'),
                  onLongPress: () => showCollectionMenu(
                    context,
                    ref,
                    p.name,
                    () async => (await ref.read(repoProvider).playlist(p.id)).songs,
                    pin: LibraryPin('playlist', p.id, p.name, cover: p.coverArt, subtitle: 'Playlist'),
                  ),
                )),
              ..._likedAlbumRows(context, ref),
              const SizedBox(height: 88),
            ],
          ),
        );
      }, onRetry: () => ref.invalidate(playlistsProvider)),
    );
  }
}

class _GenresTab extends ConsumerWidget {
  const _GenresTab();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncView(ref.watch(genresProvider), (List<Genre> genres) {
      if (isDesktop) return _GenreGrid(genres);
      return ListView(
        children: [
          for (final g in genres)
            ListTile(
              // a tile, like the other tabs' rows, in the genre's own colour (the desktop's tiles have it too): the
              // same gray tile on every row gave the eye nothing to find a genre by
              leading: _GenreTile(g.name),
              title: Text(g.name),
              subtitle: Text(
                [if (g.albumCount > 0) plural(g.albumCount, 'album'), if (g.songCount > 0) nSongs(g.songCount)].join(' · '),
              ),
              onTap: () => context.push('/genre/${Uri.encodeComponent(g.name)}'),
            ),
        ],
      );
    }, onRetry: () => ref.invalidate(genresProvider));
  }
}

/// The phone's tile at the start of a genre's row, in the genre's colour.
class _GenreTile extends StatelessWidget {
  const _GenreTile(this.name);
  final String name;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: 46,
      height: 46,
      decoration: BoxDecoration(
        color: genreColor(name, cs.brightness),
        borderRadius: BorderRadius.circular(AppLook.of(context).r(8)),
      ),
      child: Icon(Icons.label_outline, size: 22, color: cs.onSurface.withValues(alpha: 0.85)),
    );
  }
}

/// A genre's own colour, the same every time (from its name): what tells the tiles apart at a glance.
/// Deep on the dark theme and pale on the light one, so the name reads on it in the theme's text colour.
Color genreColor(String name, Brightness brightness) {
  var h = 7;
  for (final c in name.toLowerCase().codeUnits) {
    h = (h * 31 + c) & 0x7fffffff;
  }
  return HSLColor.fromAHSL(1, (h % 360).toDouble(), 0.42, brightness == Brightness.dark ? 0.27 : 0.82).toColor();
}

/// Desktop: genres as coloured tiles in a grid (rows with the same gray label icon on each, across a wide window,
/// read as a settings list).
class _GenreGrid extends StatelessWidget {
  const _GenreGrid(this.genres);
  final List<Genre> genres;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(AppLook.of(context).r(14));
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 250,
        mainAxisExtent: 104,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
      ),
      itemCount: genres.length,
      itemBuilder: (context, i) {
        final g = genres[i];
        final color = genreColor(g.name, cs.brightness);
        return Material(
          color: color,
          borderRadius: radius,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => context.push('/genre/${Uri.encodeComponent(g.name)}'),
            child: Stack(
              children: [
                // a faint record in the corner, half off the tile
                Positioned(
                  right: -18,
                  bottom: -22,
                  child: Icon(Icons.album_rounded, size: 92, color: cs.onSurface.withValues(alpha: 0.10)),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        g.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700, height: 1.15),
                      ),
                      const Spacer(),
                      Text(
                        [
                          if (g.albumCount > 0) plural(g.albumCount, 'album'),
                          if (g.songCount > 0) nSongs(g.songCount),
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: t.bodySmall?.copyWith(color: cs.onSurface.withValues(alpha: 0.75)),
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
  }
}

/// Liked songs' picture: a heart on the app's two colours (it has no cover of its own).
class LikedArt extends StatelessWidget {
  const LikedArt({super.key, this.heart = 48});
  final double heart; // the heart's size
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // (BigGradient: behind Liked songs' header this is as wide as the page)
    return Stack(
      fit: StackFit.expand,
      children: [
        BigGradient(
          LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [cs.primary, cs.tertiary]),
        ),
        if (heart > 0) Center(child: Icon(Icons.favorite_rounded, color: cs.onPrimary, size: heart)),
      ],
    );
  }
}

/// Liked songs as a playlist of its own (pinned at the top of the Library, like Spotify's).
class LikedSongsScreen extends StatefulWidget {
  const LikedSongsScreen({super.key});
  @override
  State<LikedSongsScreen> createState() => _LikedSongsScreenState();
}

class _LikedSongsScreenState extends State<LikedSongsScreen> {
  final _title = ScrollTitle();

  @override
  Widget build(BuildContext context) {
    if (!isDesktop) {
      return Scaffold(
        appBar: AppBar(title: const Text('Liked songs')),
        body: const _FavouritesTab(songsOnly: true),
      );
    }
    // desktop: the same big header as a playlist's page (it's listed among them), its name in the bar once the
    // header has scrolled away
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: overArtBar(context),
        surfaceTintColor: Colors.transparent,
        title: _title.title('Liked songs'),
      ),
      body: _title.wrap(const _FavouritesTab(songsOnly: true, header: true)),
    );
  }
}

class _LikedTile extends ConsumerWidget {
  const _LikedTile();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final n = ref.watch(starredProvider).value?.songs.where((s) => !s.isLookup).length;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      leading: Container(
        width: 54,
        height: 54,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [cs.primary, cs.tertiary],
          ),
        ),
        child: Icon(Icons.favorite_rounded, color: cs.onPrimary, size: 26),
      ),
      title: Text('Liked songs', style: Theme.of(context).textTheme.titleSmall),
      subtitle: Row(
        children: [
          Icon(Icons.push_pin, size: 13, color: cs.primary),
          const SizedBox(width: 4),
          Text(n == null ? 'Playlist' : 'Playlist · ${nSongs(n)}'),
        ],
      ),
      onTap: () => context.push('/liked'),
    );
  }
}

/// Desktop: playlists as covers in a grid, like Albums (a list of rows left most of a wide window empty).
class _PlaylistGrid extends ConsumerWidget {
  const _PlaylistGrid({required this.lists, required this.online});
  final List<Playlist> lists;
  final bool online;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final covers = ref.watch(playlistCoversProvider);
    final pins = ref.watch(libraryPinsProvider);
    final cs = Theme.of(context).colorScheme;
    final liked = ref.watch(starredProvider).value?.songs.length;
    Widget card({
      required Widget cover,
      required String title,
      required String subtitle,
      required VoidCallback onTap,
      VoidCallback? onMenu,
      bool pinned = false,
    }) {
      final t = Theme.of(context).textTheme;
      return Tappable(
        onTap: onTap,
        onSecondaryTap: onMenu,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(aspectRatio: 1, child: cover),
            const SizedBox(height: 8),
            Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.titleSmall),
            Row(
              children: [
                if (pinned)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Icon(Icons.push_pin, size: 13, color: cs.primary),
                  ),
                Flexible(
                  child: Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    LibraryPin pinOf(Playlist p) => LibraryPin('playlist', p.id, p.name, cover: p.coverArt, subtitle: 'Playlist');
    final cards = <Widget>[
      card(
        cover: ClipRRect(
          borderRadius: BorderRadius.circular(AppLook.of(context).r(14)),
          child: const LikedArt(),
        ),
        title: 'Liked songs',
        subtitle: liked == null ? 'Playlist' : 'Playlist · ${nSongs(liked)}',
        pinned: true,
        onTap: () => context.push('/liked'),
      ),
      for (final pin in pins)
        card(
          cover: Cover(
            pin.kind == 'album' ? pin.cover : shownPlaylistCover(covers[pin.id], _serverCover(ref, pin)),
            size: double.infinity,
            radius: 14,
            icon: pin.kind == 'album' ? Icons.album_outlined : Icons.queue_music_rounded,
          ),
          title: pin.name,
          subtitle: pin.kind == 'album' ? 'Album' : 'Playlist',
          pinned: true,
          onTap: () => context.push('/${pin.kind}/${pin.id}'),
          onMenu: () => showCollectionMenu(
            context,
            ref,
            pin.name,
            () async => pin.kind == 'album'
                ? (await ref.read(repoProvider).album(pin.id)).songs
                : (await ref.read(repoProvider).playlist(pin.id)).songs,
            pin: pin,
          ),
        ),
      for (final p in lists.where((p) => !pins.any((x) => x.kind == 'playlist' && x.id == p.id)))
        card(
          cover: Cover(
            shownPlaylistCover(covers[p.id], p.coverArt),
            size: double.infinity,
            radius: 14,
            icon: Icons.queue_music_rounded,
          ),
          title: p.name,
          subtitle: '${nSongs(p.songCount ?? 0)} · ${formatDuration(p.duration)}',
          onTap: () => context.push('/playlist/${p.id}'),
          onMenu: () => showCollectionMenu(
            context,
            ref,
            p.name,
            () async => (await ref.read(repoProvider).playlist(p.id)).songs,
            pin: pinOf(p),
          ),
        ),
      for (final a in _likedAlbums(ref))
        card(
          cover: Cover(a.coverArt, size: double.infinity, radius: 14, icon: Icons.album_outlined),
          title: a.name,
          subtitle: _albumLine(a),
          onTap: () => context.push('/album/${a.id}'),
          onMenu: () => showCollectionMenu(
            context,
            ref,
            a.name,
            () async => (await ref.read(repoProvider).album(a.id)).songs,
            pin: _albumPin(a),
          ),
        ),
    ];
    return CustomScrollView(
      slivers: [
        if (online)
          SliverToBoxAdapter(child: AddButton('New playlist', onPressed: () => showNewPlaylistSheet(context, ref))),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
          sliver: SliverGrid(
            gridDelegate: coverGrid(context),
            delegate: SliverChildListDelegate(cards),
          ),
        ),
      ],
    );
  }
}

/// Albums you hearted, newest first, like Spotify's saved albums: listed in the Library below your playlists
/// (hearting an album doesn't put its songs in Liked songs). Pinned ones are shown with the pins instead.
List<Album> _likedAlbums(WidgetRef ref) {
  final pins = ref.watch(libraryPinsProvider);
  final albums = ref.watch(starredProvider).value?.albums ?? const <Album>[];
  return [for (final a in albums) if (!pins.any((x) => x.kind == 'album' && x.id == a.id)) a];
}

String _albumLine(Album a) => a.artist.isEmpty ? 'Album' : 'Album · ${a.artist}';

LibraryPin _albumPin(Album a) => LibraryPin('album', a.id, a.name, cover: a.coverArt, subtitle: _albumLine(a));

List<Widget> _likedAlbumRows(BuildContext context, WidgetRef ref) {
  final albums = _likedAlbums(ref);
  if (albums.isEmpty) return const [];
  Future<List<Song>> songs(Album a) async => (await ref.read(repoProvider).album(a.id)).songs;
  return [
    const SectionTitle('Albums'),
    for (final a in albums)
      GestureDetector(
        onSecondaryTap: () => showCollectionMenu(context, ref, a.name, () => songs(a), pin: _albumPin(a)),
        child: ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
          leading: Cover(a.coverArt, size: 54, icon: Icons.album_outlined),
          title: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.titleSmall),
          subtitle: Text(_albumLine(a), maxLines: 1, overflow: TextOverflow.ellipsis),
          onTap: () => context.push('/album/${a.id}'),
          onLongPress: () => showCollectionMenu(context, ref, a.name, () => songs(a), pin: _albumPin(a)),
        ),
      ),
  ];
}

/// A pinned playlist's cover as the server has it now (the pin keeps the one it had when pinned).
String _serverCover(WidgetRef ref, LibraryPin pin) {
  for (final p in ref.watch(playlistsProvider).value ?? const <Playlist>[]) {
    if (p.id == pin.id) return p.coverArt;
  }
  return pin.cover;
}

class _PinnedTile extends ConsumerWidget {
  const _PinnedTile(this.pin);
  final LibraryPin pin;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final album = pin.kind == 'album';
    return GestureDetector(onSecondaryTap: () => showCollectionMenu(
        context,
        ref,
        pin.name,
        () async => album
            ? (await ref.read(repoProvider).album(pin.id)).songs
            : (await ref.read(repoProvider).playlist(pin.id)).songs,
        pin: pin,
      ), child: ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      leading: Cover(
        pin.kind == 'playlist'
            ? shownPlaylistCover(ref.watch(playlistCoversProvider)[pin.id], _serverCover(ref, pin))
            : pin.cover,
        size: 54,
        icon: album ? Icons.album_outlined : Icons.queue_music_rounded,
      ),
      title: Text(
        pin.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.titleSmall,
      ),
      subtitle: Row(
        children: [
          Icon(Icons.push_pin, size: 13, color: cs.primary),
          const SizedBox(width: 4),
          Expanded(child: Text(pin.subtitle, maxLines: 1, overflow: TextOverflow.ellipsis)),
        ],
      ),
      onTap: () => context.push('/${pin.kind}/${pin.id}'),
      onLongPress: () => showCollectionMenu(
        context,
        ref,
        pin.name,
        () async => album
            ? (await ref.read(repoProvider).album(pin.id)).songs
            : (await ref.read(repoProvider).playlist(pin.id)).songs,
        pin: pin,
      ),
    ));
  }
}

class _FavouritesTab extends ConsumerWidget {
  const _FavouritesTab({this.songsOnly = false, this.header = false});
  final bool songsOnly;
  final bool header; // the Liked songs page on the desktop: a playlist's header above the songs
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncView(ref.watch(starredProvider), (SearchResult r) {
      final songs = r.songs.where((s) => !s.isLookup).toList();
      return RefreshIndicator(
        onRefresh: () async => ref.invalidate(starredProvider),
        child: LazyListView(
          padding: header ? EdgeInsets.zero : null, // the header's colours run under the see-through bar
          count: songs.length,
          itemBuilder: (_, i) => SongTile(songs[i], list: songs, index: i, playContext: const PlayContext.liked()),
          footer: [
            if (r.isEmpty)
              EmptyState(
                Icons.favorite_border_rounded,
                'No liked songs yet',
                hint: isDesktop
                    ? 'Click the heart on a song, or press Ctrl+L while it plays, and it lands here.'
                    : 'Tap the heart on a song and it lands here.',
              ),
          ],
          header: [
            if (header)
              CollectionHeader(
                cover: '',
                title: 'Liked songs',
                art: const LikedArt(heart: 84),
                backdrop: const LikedArt(heart: 0),
                lines: [
                  Text(
                    [
                      'Playlist',
                      nSongs(songs.length),
                      if (songs.isNotEmpty) formatDuration(songs.fold<int>(0, (n, s) => n + (s.duration ?? 0))),
                    ].join(' · '),
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            if (songs.isNotEmpty)
              PlayButtons(
                source: const PlayContext.liked().key,
                onPlay: () => audioHandler.playSongs(songs, context: const PlayContext.liked()),
                onShuffle: () => audioHandler.playSongs(songs, shuffle: true, context: const PlayContext.liked()),
                leading: [DownloadToggle(pinKey: 'starred', songs: () async => songs)],
              ),
            // desktop: a shelf of round pictures, like the albums under it
            if (!songsOnly && r.artists.isNotEmpty && isDesktop)
              Shelf(
                title: 'Artists',
                children: [
                  for (final a in r.artists)
                    ArtistCircleCard(
                      name: a.name,
                      cover: a.coverArt,
                      onTap: () => context.push('/artist/${a.id}'),
                    ),
                ],
              )
            else if (!songsOnly && r.artists.isNotEmpty) ...[
              const SectionTitle('Artists'),
              for (final a in r.artists)
                ListTile(
                  leading: Cover(a.coverArt, size: 44, circle: true, icon: Icons.person),
                  title: Text(a.name),
                  onTap: () => context.push('/artist/${a.id}'),
                ),
            ],
            if (!songsOnly && r.albums.isNotEmpty)
              Shelf(title: 'Albums', children: [for (final a in r.albums) AlbumCard(a)]),
            if (songs.isNotEmpty) ...[
              if (!songsOnly) SectionTitle('Liked songs', subtitle: nSongs(songs.length)),
              if (songsOnly && !header)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                  child: Text(nSongs(songs.length), style: Theme.of(context).textTheme.bodySmall),
                ),
              const SongTableHeader(),
            ],
          ],
        ),
      );
    }, onRetry: () => ref.invalidate(starredProvider));
  }
}
