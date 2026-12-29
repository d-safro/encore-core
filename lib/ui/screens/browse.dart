import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart' show SliverConstraints, SliverGridLayout, SliverGridRegularTileLayout;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/account.dart';
import '../../data/artist_extra.dart';
import '../../data/follows.dart';
import '../../data/library.dart';
import '../../data/shows.dart';
import '../../data/library_pins.dart';
import '../../data/models.dart';
import '../../data/my_library.dart';
import '../../data/updates.dart' show openUrl;
import '../../data/share_links.dart';
import '../../data/subsonic.dart' show SubsonicException, friendlyError;
import '../../data/radio_browser.dart';
import '../../core/appearance.dart';
import '../../core/settings.dart';
import '../../playback/handler.dart';
import '../actions.dart';
import '../state.dart';
import '../../core/platform.dart';
import '../widgets.dart';
import '../../data/playlist_covers.dart';
import 'playlist_edit.dart';
import 'transitions_screen.dart';
import '../collab_sheet.dart';
import '../../data/link_import.dart';
import '../link_import_ui.dart';
import 'radio.dart';
import 'following.dart' show ShowTile;
import '../sheets.dart';

/// Re-loads a page every 20 s while it shows songs that are being downloaded (⏳ → real song).
mixin _PollWhileDownloading<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  Timer? _poll;
  void pollIf(bool downloading, VoidCallback refresh) {
    if (downloading && _poll == null) {
      _poll = Timer.periodic(const Duration(seconds: 20), (_) => refresh());
    } else if (!downloading && _poll != null) {
      _poll!.cancel();
      _poll = null;
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }
}

/// Page header: blurred artwork behind, the cover, then title and details, left-aligned.
/// [art] is drawn in the cover's place and behind the header when the page has no picture (Liked songs).
class CollectionHeader extends StatelessWidget {
  const CollectionHeader({
    super.key,
    required this.cover,
    required this.title,
    required this.lines,
    this.circle = false,
    this.icon = Icons.album_outlined,
    this.artist = '',
    this.album = '',
    this.onCoverTap,
    this.art,
    this.backdrop,
  });
  final Widget? art, backdrop; // [backdrop]: behind the header, when it isn't [art] itself
  final String cover, title, artist, album;
  final List<Widget> lines;
  final bool circle;
  final IconData icon;
  final VoidCallback? onCoverTap; // e.g. change a playlist's picture
  Widget _cover(double size) => Tappable(
    onTap: onCoverTap,
    child: Container(
      decoration: BoxDecoration(
        shape: circle ? BoxShape.circle : BoxShape.rectangle,
        borderRadius: circle ? null : BorderRadius.circular(18),
        boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 40, offset: Offset(0, 16))],
      ),
      child: Semantics(
        button: onCoverTap != null,
        label: onCoverTap != null ? 'Change picture' : null,
        child: art != null
            ? Builder(
                builder: (context) => ClipRRect(
                  borderRadius: BorderRadius.circular(AppLook.of(context).r(18)),
                  child: SizedBox.square(dimension: size, child: art),
                ),
              )
            : Cover(
                cover,
                size: size,
                radius: 18,
                circle: circle,
                icon: icon,
                artist: artist,
                album: album,
                artistImage: circle,
              ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) => box.maxWidth >= 720 ? _wide(context) : _narrow(context),
  );

  /// A wide page (desktop, tablet): the cover on the left and a big title beside it, so the songs start
  /// near the top instead of under a screen-high cover.
  Widget _wide(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final top = MediaQuery.paddingOf(context).top + kToolbarHeight;
    return Stack(
      children: [
        Positioned.fill(
          child: ArtBackdrop(cover: cover, artist: artist, album: album, strength: 0.35, art: backdrop ?? art),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(24, top - 8, 24, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              _cover(200),
              const SizedBox(width: 24),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: t.displaySmall?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -1),
                    ),
                    const SizedBox(height: 8),
                    ...lines,
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _narrow(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final w = MediaQuery.sizeOf(context).width;
    final top = MediaQuery.paddingOf(context).top + kToolbarHeight;
    final size = (w * 0.6).clamp(160.0, 300.0);
    return Stack(
      children: [
        Positioned.fill(
          child: ArtBackdrop(cover: cover, artist: artist, album: album, strength: 0.35, art: backdrop ?? art),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(20, top + 4, 20, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(child: _cover(size)),
              const SizedBox(height: 22),
              Text(title, style: t.headlineSmall?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.5)),
              const SizedBox(height: 6),
              ...lines,
            ],
          ),
        ),
      ],
    );
  }
}

// ── Album ──
/// An album or an artist that went while its page was open ("Fix details" put its songs under another name): what was
/// there stays up, not "not found".
AsyncValue<T> _stillShown<T>(AsyncValue<T> v) =>
    v.hasValue && v.error is SubsonicException && (v.error as SubsonicException).code == 70 ? AsyncData(v.requireValue) : v;

class AlbumScreen extends ConsumerStatefulWidget {
  const AlbumScreen({super.key, required this.id});
  final String id;
  @override
  ConsumerState<AlbumScreen> createState() => _AlbumScreenState();
}

class _AlbumScreenState extends ConsumerState<AlbumScreen> with _PollWhileDownloading {
  final _title = ScrollTitle();
  bool _whole = false; // every song of it the server has, not only the ones in your library
  @override
  Widget build(BuildContext context) {
    final album = _stillShown(_whole ? ref.watch(wholeAlbumProvider(widget.id)) : ref.watch(albumProvider(widget.id)));
    // an account with its own library (Conductor's encore.library): the album is the songs of it you have
    final ownLibrary = ref.watch(myLibraryProvider).value?.own ?? false;
    final marks = ref.watch(libraryMarksProvider);
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: overArtBar(context),
        surfaceTintColor: Colors.transparent,
        title: _title.title(album.value?.name ?? ''),
      ),
      body: _title.wrap(AsyncView(album, (Album a) {
        pollIf(a.songs.any((s) => s.lookup == LookupState.downloading), () => ref.invalidate(albumProvider(widget.id)));
        final playable = a.songs.where((s) => !s.isLookup).toList();
        final missing = a.songs.length - playable.length;
        final notMine = playable.where((s) => !(marks[s.id] ?? s.inLibrary)).toList();
        // songs you don't have play too when they're got automatically (the server gets them on trial)
        final auto = ref.watch(settingsProvider.select((s) => s.autoGetSongs)) && audioHandler.autoGet;
        final toPlay = auto ? a.songs.where(audioHandler.usable).toList() : playable;
        final discs = a.songs.map((s) => s.disc ?? 1).toSet();
        final children = <Widget>[const SongTableHeader(showTrack: true)];
        int? lastDisc;
        for (final s in a.songs) {
          if (discs.length > 1 && s.disc != lastDisc) {
            lastDisc = s.disc;
            children.add(SectionTitle('Disc ${s.disc ?? 1}'));
          }
          children.add(SongTile(s, list: toPlay, showTrack: true, playContext: PlayContext.album(a.id, a.name)));
        }
        final t = Theme.of(context).textTheme;
        return RefreshIndicator(
          onRefresh: () async => ref.invalidate(albumProvider(widget.id)),
          child: ListView(
            // from the very top: the header's art runs under the see-through bar (it leaves the bar's room itself)
            padding: EdgeInsets.zero,
            children: [
              CollectionHeader(
                cover: a.coverArt,
                title: a.name,
                artist: a.artist,
                album: a.name,
                lines: [
                  NameLink(a.artist, to: NameLink.artistOf(a.artistId), style: t.titleSmall, phoneToo: true),
                  Text(
                    [
                      if (a.year != null) '${a.year}',
                      if (a.genre.isNotEmpty) a.genre,
                      nSongs(a.songs.length),
                      formatDuration(a.duration ?? a.songs.fold<int>(0, (n, s) => n + (s.duration ?? 0))),
                    ].join(' · '),
                    style: t.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
              if (a.isLookup || missing > 0)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: Card(
                    child: ListTile(
                      leading: const Icon(Icons.cloud_download_outlined),
                      title: Text(
                        a.isLookup ? 'This album isn\'t in your library' : (missing == 1 ? '1 song isn\'t in your library' : '$missing songs aren\'t in your library'),
                      ),
                      subtitle: Text(
                        auto
                            ? 'Playing them gets them for a while; Get keeps them for good'
                            : 'Download them through your server',
                      ),
                      trailing: FilledButton.tonal(
                        onPressed: () => getMissingSongs(context, ref, a),
                        child: const Text('Get'),
                      ),
                    ),
                  ),
                ),
              if (notMine.isNotEmpty && ref.watch(repoProvider).online)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: Card(
                    child: ListTile(
                      leading: const Icon(Icons.library_add_outlined),
                      title: Text(
                        notMine.length == playable.length
                            ? 'This album isn\'t in your library'
                            : (notMine.length == 1 ? '1 song isn\'t in your library' : '${notMine.length} songs aren\'t in your library'),
                      ),
                      subtitle: const Text('It\'s on the server: play it, or add it to list it with your music'),
                      trailing: FilledButton.tonal(
                        onPressed: () => addToMyLibrary(
                          context,
                          ref,
                          [for (final s in notMine) s.id],
                          notMine.length == playable.length ? '"${a.name}"' : nSongs(notMine.length),
                        ),
                        child: const Text('Add'),
                      ),
                    ),
                  ),
                ),
              if (toPlay.isNotEmpty)
                PlayButtons(
                  source: PlayContext.album(a.id, a.name).key,
                  onPlay: () => audioHandler.playSongs(toPlay, context: PlayContext.album(a.id, a.name)),
                  onShuffle: () =>
                      audioHandler.playSongs(toPlay, shuffle: true, context: PlayContext.album(a.id, a.name)),
                  leading: [
                    DownloadToggle(pinKey: 'album:${a.id}', songs: () async => playable),
                    IconButton(
                      tooltip: a.starred ? 'Unlike' : 'Like',
                      iconSize: 26,
                      icon: Icon(
                        a.starred ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                        color: a.starred ? Theme.of(context).colorScheme.primary : null,
                      ),
                      onPressed: () => toggleStarAlbum(context, ref, a),
                    ),
                    if (ref.watch(repoProvider).online)
                      IconButton(
                        tooltip: 'Add to playlist',
                        icon: const Icon(Icons.playlist_add_rounded),
                        onPressed: () => addToPlaylist(context, ref, playable),
                      ),
                    if (ref.watch(repoProvider).online)
                      IconButton(
                        tooltip: 'Share',
                        icon: const Icon(Icons.share_outlined),
                        onPressed: () => shareLink(context, '${a.name} · ${a.artist}', () => albumLink(a)),
                      ),
                    IconButton(
                      tooltip: 'More',
                      icon: const Icon(Icons.more_horiz_rounded),
                      onPressed: () => showCollectionMenu(
                        context,
                        ref,
                        a.name,
                        () async => playable,
                        pin: LibraryPin('album', a.id, a.name, cover: a.coverArt, subtitle: 'Album · ${a.artist}'),
                      ),
                    ),
                  ],
                ),
              ...children,
              if (ownLibrary && !_whole && !a.isLookup && notMine.isEmpty && ref.watch(repoProvider).online)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
                    child: TextButton.icon(
                      icon: const Icon(Icons.unfold_more_rounded, size: 18),
                      label: const Text('Show every song of it on the server'),
                      onPressed: () => setState(() => _whole = true),
                    ),
                  ),
                ),
              const SizedBox(height: 24),
            ],
          ),
        );
      }, onRetry: () => ref.invalidate(_whole ? wholeAlbumProvider(widget.id) : albumProvider(widget.id)))),
    );
  }
}

// ── Artist ──
class ArtistScreen extends ConsumerStatefulWidget {
  const ArtistScreen({super.key, required this.id});
  final String id;
  @override
  ConsumerState<ArtistScreen> createState() => _ArtistScreenState();
}

class _ArtistScreenState extends ConsumerState<ArtistScreen> with _PollWhileDownloading {
  final _title = ScrollTitle();
  bool _bioOpen = false;
  bool _allPopular = false;

  static String _compact(int n) => n >= 1000000
      ? '${(n / 1000000).toStringAsFixed(n >= 10000000 ? 0 : 1)}M'
      : n >= 1000
      ? '${(n / 1000).toStringAsFixed(n >= 10000 ? 0 : 1)}K'
      : '$n';

  /// Popular songs: the artist's top 10 (Deezer), your own copy when you have it, ⬇ when you don't.
  List<Song> _popularSongs(List<Song> topOwn, ArtistExtra extra, List<Song> own) {
    if (extra.top.isEmpty) return topOwn;
    final mine = {
      for (final s in [...topOwn, ...own]) normName(s.title): s,
    };
    return [for (final s in extra.top) mine[normName(s.title)] ?? s];
  }

  List<Widget> _popular(List<Song> list) {
    if (list.isEmpty) return const [];
    final shown = list.take(_allPopular ? 10 : 5).toList();
    final playable = shown.where((s) => !s.isLookup).toList();
    return [
      const SectionTitle('Popular'),
      for (var i = 0; i < shown.length; i++)
        shown[i].isLookup
            ? SongTile(shown[i])
            // its own place (a song can be in the list twice: the one tapped plays)
            : SongTile(shown[i], list: playable, index: shown.take(i).where((s) => !s.isLookup).length),
      if (list.length > 5)
        Padding(
          padding: const EdgeInsets.only(left: 8),
          child: TextButton(
            onPressed: () => setState(() => _allPopular = !_allPopular),
            child: Text(_allPopular ? 'Show less' : 'See more'),
          ),
        ),
    ];
  }

  /// Everything they released: albums, singles & EPs, compilations. Yours open normally; the rest are ⬇.
  List<Widget> _discography(List<Album> own, List<Album> missing, ArtistExtra extra) {
    Shelf shelf(String title, List<Album> l) => Shelf(
      title: title,
      textHeight: underCard(context, 72),
      children: [for (final al in l) AlbumCard(al, showArtist: false, showYear: true)],
    );
    if (extra.albums.isEmpty) {
      return [if (own.isNotEmpty) shelf('Albums', own), if (missing.isNotEmpty) shelf('Not in your library', missing)];
    }
    final byName = {for (final al in own) normName(al.name): al};
    final used = <String>{};
    final groups = <String, List<Album>>{'album': [], 'single': [], 'compile': []};
    for (final (al, type) in extra.albums) {
      final k = normName(al.name);
      final mine = byName[k];
      if (mine != null) used.add(mine.id);
      final g = type == 'ep' || type == 'single' ? 'single' : (type == 'compile' ? 'compile' : 'album');
      groups[g]!.add(mine ?? al);
    }
    // your albums Deezer doesn't list (live recordings, bootlegs...) still show, first
    final extraOwn = own.where((al) => !used.contains(al.id)).toList();
    groups['album'] = [...extraOwn, ...groups['album']!];
    return [
      if (groups['album']!.isNotEmpty) shelf('Albums', groups['album']!),
      if (groups['single']!.isNotEmpty) shelf('Singles and EPs', groups['single']!),
      if (groups['compile']!.isNotEmpty) shelf('Compilations', groups['compile']!),
    ];
  }

  bool _gathering = false; // Play or Shuffle was pressed and the songs are on their way

  /// Every song of [albums], a few albums at a time, for [play]. One that can't be had is left out; none at all, and a
  /// message says why.
  Future<void> _playAll(List<Album> albums, Future<void> Function(List<Song> songs) play) async {
    if (_gathering) return;
    final repo = ref.read(repoProvider);
    setState(() => _gathering = true);
    try {
      final songs = <Song>[];
      Object? why;
      for (var i = 0; i < albums.length; i += 6) {
        final some = await Future.wait([
          for (final al in albums.skip(i).take(6))
            repo.album(al.id).then((a) => a.songs, onError: (Object e) {
              why = e;
              return const <Song>[];
            }),
        ]);
        songs.addAll(some.expand((l) => l).where((s) => !s.isLookup));
      }
      if (songs.isEmpty) {
        if (mounted) toast(context, why == null ? 'Nothing here can be played' : 'Couldn\'t get the songs: ${friendlyError(why!)}');
        return;
      }
      unawaited(play(songs));
    } finally {
      if (mounted) setState(() => _gathering = false);
    }
  }

  bool _allShows = false;

  /// Their next concerts (Ticketmaster with a key, else MusicBrainz). Nothing at all when none are known.
  List<Widget> _shows(Artist a, String mbid) {
    final l = ref.watch(artistShowsProvider((a.name, mbid))).value ?? const <Show>[];
    if (l.isEmpty) return const [];
    final city = ref.watch(showsPrefsProvider).city;
    // the ones near you first
    final sorted = [...l.where((s) => city.isNotEmpty && s.near(city)), ...l.where((s) => city.isEmpty || !s.near(city))];
    return [
      SectionTitle(
        'Upcoming shows',
        subtitle: city.isEmpty ? null : '${l.where((s) => s.near(city)).length} near $city',
        onMore: () => context.push('/following?tab=2'),
      ),
      for (final s in sorted.take(_allShows ? 20 : 3)) ShowTile(s, showArtist: false),
      if (l.length > 3)
        Padding(
          padding: const EdgeInsets.only(left: 8),
          child: TextButton(
            onPressed: () => setState(() => _allShows = !_allShows),
            child: Text(_allShows ? 'Show less' : 'All ${l.length} shows'),
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final artist = _stillShown(ref.watch(artistProvider(widget.id)));
    final info = ref.watch(artistInfoProvider(widget.id));
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: overArtBar(context),
        surfaceTintColor: Colors.transparent,
        title: _title.title(artist.value?.name ?? ''),
      ),
      body: _title.wrap(AsyncView(artist, (Artist a) {
        final own = a.albums.where((x) => !x.isLookup).toList()..sort((x, y) => (y.year ?? 0).compareTo(x.year ?? 0));
        final missing = a.albums.where((x) => x.isLookup).toList();
        pollIf(
          missing.any((x) => x.lookup == LookupState.downloading),
          () => ref.invalidate(artistProvider(widget.id)),
        );
        final extraAsync = ref.watch(artistExtraProvider(a.name));
        final extra = extraAsync.value ?? const ArtistExtra();
        // the server's own top songs only when Deezer has none (it's the slower of the two)
        final top = !extraAsync.isLoading && extra.top.isEmpty
            ? ref.watch(topSongsProvider(a.name)).value ?? const <Song>[]
            : const <Song>[];
        final topOwn = top.where((s) => !s.isLookup).take(5).toList();
        final bio = info.value?.biography ?? '';
        final (wiki, wikiUrl) = info.hasValue && bio.isEmpty
            ? ref.watch(artistWikiProvider(a.name)).value ?? ('', '')
            : ('', '');
        final ownSongs = ref.watch(ownArtistSongsProvider(a.name)).value ?? const <Song>[];
        final bioText = bio.isNotEmpty ? bio : wiki;
        final fans = extra.fans;
        final t = Theme.of(context).textTheme;
        final popular = _popularSongs(topOwn, extra, ownSongs);
        final source = 'artist:${a.id}';
        // an artist you have nothing of: the Popular songs, when songs you don't have are got automatically
        final auto = ref.watch(settingsProvider.select((s) => s.autoGetSongs)) && audioHandler.autoGet;
        final hits = own.isNotEmpty ? const <Song>[] : popular.where((s) => auto || !s.isLookup).toList();
        void play({bool shuffle = false}) => own.isEmpty
            ? audioHandler.playSongs(hits, shuffle: shuffle, source: source)
            : _playAll(own, (songs) => audioHandler.playSongs(songs, shuffle: shuffle, source: source));

        return ListView(
          // from the very top: the header's art runs under the see-through bar (it leaves the bar's room itself)
          padding: EdgeInsets.zero,
          children: [
            CollectionHeader(
              cover: a.coverArt,
              title: a.name,
              circle: true,
              icon: Icons.person_outline,
              artist: a.name,
              lines: [
                Text(
                  [
                    if (fans != null) '${_compact(fans)} fans',
                    own.length == 1 ? '1 album in your library' : '${own.length} albums in your library',
                  ].join(' · '),
                  style: t.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
              ],
            ),
            PlayButtons(
              source: source,
              busy: _gathering,
              onPlay: own.isEmpty && hits.isEmpty ? null : play,
              onShuffle: () => play(shuffle: true),
              leading: [
                if (!a.isLookup) _FollowButton(a, mbid: info.value?.mbid ?? ''),
                IconButton(
                  tooltip: a.starred ? 'Unlike' : 'Like',
                  iconSize: 26,
                  icon: Icon(
                    a.starred ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                    color: a.starred ? Theme.of(context).colorScheme.primary : null,
                  ),
                  onPressed: () => toggleStarArtist(context, ref, a),
                ),
                IconButton(
                  tooltip: 'Share',
                  icon: const Icon(Icons.share_outlined),
                  onPressed: () => shareLink(context, a.name, () => artistLink(a.id, a.name)),
                ),
                if (topOwn.isNotEmpty || own.isNotEmpty)
                  IconButton(
                    tooltip: 'Artist radio',
                    icon: const Icon(Icons.radio_rounded),
                    // (from their newest album: only its songs are asked for)
                    onPressed: () => topOwn.isNotEmpty
                        ? openSongRadio(context, topOwn.first)
                        : _playAll(own.take(1).toList(), (songs) async {
                            if (context.mounted) openSongRadio(context, songs.first);
                          }),
                  ),
              ],
            ),
            ..._popular(popular),
            if (bioText.isNotEmpty) ...[
              const SectionTitle('About'),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Material(
                  color: Theme.of(context).colorScheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(16),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => setState(() => _bioOpen = !_bioOpen),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (fans != null)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Text(
                                '${_compact(fans)} fans on Deezer',
                                style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                              ),
                            ),
                          Text(
                            bioText,
                            maxLines: _bioOpen ? null : 4,
                            overflow: _bioOpen ? null : TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 6),
                          if (_bioOpen && bio.isEmpty && wikiUrl.isNotEmpty)
                            TextButton.icon(
                              style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
                              icon: const Icon(Icons.open_in_new_rounded, size: 16),
                              label: const Text('From Wikipedia: read the whole article'),
                              onPressed: () => openUrl(wikiUrl).catchError((_) {}),
                            )
                          else
                            Text(
                              _bioOpen ? (bio.isEmpty ? 'From Wikipedia' : '') : 'Read more',
                              style: t.labelMedium?.copyWith(color: Theme.of(context).colorScheme.primary),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
            ..._discography(own, missing, extra),
            if (info.hasValue && ref.watch(repoProvider).online) ..._shows(a, info.value!.mbid),
            ...switch (ref.watch(soundAlikeArtistsProvider(a.name))) {
              AsyncData(:final value) when value.isNotEmpty => [
                Shelf(
                  title: 'Sounds like',
                  height: 102 + underCard(context, 58, names: 0, small: 2),
                  children: [
                    for (final s in value)
                      ArtistCircleCard(
                        name: s.name,
                        cover: 'ar-${s.id}',
                        artist: s.name,
                        artistImage: true,
                        onTap: () async {
                          final hit = s.id.isNotEmpty
                              ? s
                              : (await ref.read(repoProvider).search(s.name)).artists.firstOrNull;
                          if (hit != null && context.mounted) context.push('/artist/${hit.id}');
                        },
                      ),
                  ],
                ),
              ],
              _ => const <Widget>[],
            },
            if ((info.value?.similar ?? const []).isNotEmpty)
              Shelf(
                title: 'Similar artists',
                height: 102 + underCard(context, 58, names: 0, small: 2),
                children: [
                  for (final s in info.value!.similar)
                    ArtistCircleCard(
                      name: s.name,
                      cover: s.coverArt,
                      onTap: s.id.isEmpty ? null : () => context.push('/artist/${s.id}'),
                    ),
                ],
              ),
            const SizedBox(height: 24),
          ],
        );
      }, onRetry: () => ref.invalidate(artistProvider(widget.id)))),
    );
  }
}

/// Follow / Following, as on Spotify: their new releases and shows then come to you.
class _FollowButton extends ConsumerWidget {
  const _FollowButton(this.a, {required this.mbid});
  final Artist a;
  final String mbid;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(followsProvider.select((l) => l.any((x) => x.id == a.id)));
    return Padding(
      padding: const EdgeInsets.only(left: 12, right: 4),
      child: OutlinedButton(
        style: OutlinedButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          foregroundColor: on ? Theme.of(context).colorScheme.primary : null,
        ),
        onPressed: () {
          ref.read(followsProvider.notifier).toggle(FollowedArtist(a.id, a.name, mbid: mbid, cover: a.coverArt));
          toast(context, on ? 'Unfollowed ${a.name}' : 'Following ${a.name}: new releases and shows will show up');
        },
        child: Text(on ? 'Following' : 'Follow'),
      ),
    );
  }
}

// ── Playlist (with editing) ──
class PlaylistScreen extends ConsumerStatefulWidget {
  const PlaylistScreen({super.key, required this.id});
  final String id;
  @override
  ConsumerState<PlaylistScreen> createState() => _PlaylistScreenState();
}

class _PlaylistScreenState extends ConsumerState<PlaylistScreen> with _PollWhileDownloading {
  final _title = ScrollTitle();

  /// Add songs straight into the playlist: each one is saved as it's added.
  Future<void> _addSongs(Playlist p) async {
    final c = ref.read(clientProvider);
    if (c == null) return;
    final have = {for (final s in p.songs) s.id};
    final container = ProviderScope.containerOf(context);
    await showAddSongs(
      context,
      ref,
      playlistName: p.name,
      has: () => have,
      onAdd: (s) async {
        await c.updatePlaylist(p.id, add: [s.id]);
        have.add(s.id);
        container.invalidate(playlistProvider(p.id));
        container.invalidate(playlistsProvider);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final pl = ref.watch(playlistProvider(widget.id));
    final online = ref.watch(repoProvider).online;
    // a smart playlist: rules, not songs. ({}: they couldn't be read, but the server says the songs of this playlist
    // of yours can't be changed by hand)
    final rules = ref.watch(playlistRulesProvider(widget.id)).value ??
        (pl.hasValue && pl.value!.readonly && ownPlaylist(ref, pl.value!) ? const <String, dynamic>{} : null);
    ref.watch(linkedPlaylistProvider(widget.id)); // did it come from a link? (for the menu)
    final editable = online && pl.hasValue && canEditPlaylist(ref, pl.value!);
    // Desktop: the playlist's menu sits in the row of buttons under the header, where an album's is (alone in the
    // corner of the header's picture, it was easy to miss); a playlist with no songs yet has no such row.
    final inRow = isDesktop && (pl.value?.songs.any((s) => !s.isLookup) ?? false);
    final Widget? menu = pl.hasValue && online
        ? PopupMenuButton<String>(
              // in the row of buttons (desktop) it's the same ⋯ as an album's
              tooltip: inRow ? 'More' : null,
              icon: inRow ? const Icon(Icons.more_horiz_rounded) : null,
              onSelected: (v) async {
                final p = pl.value!;
                final c = ref.read(clientProvider);
                if (c == null) return;
                try {
                  switch (v) {
                    case 'edit':
                      await openPlaylistEditor(context, ref, p, rules: rules);
                    case 'transitions':
                      await Navigator.of(context, rootNavigator: true)
                          .push(MaterialPageRoute(builder: (_) => TransitionsScreen(playlist: p)));
                    case 'invite':
                      await showInviteToEdit(context, p);
                    case 'linked':
                      await showLinkedPlaylist(context, p.id);
                    case 'menu':
                      showCollectionMenu(
                        context,
                        ref,
                        p.name,
                        () async => p.songs,
                        pin: LibraryPin('playlist', p.id, p.name, cover: p.coverArt, subtitle: 'Playlist'),
                      );
                    case 'delete':
                      if (await confirm(context, 'Delete "${p.name}"?', 'This deletes the playlist on your server.')) {
                        await c.deletePlaylist(p.id);
                        await ref.read(playlistCoversProvider.notifier).forget(p.id);
                        ref.invalidate(playlistsProvider);
                        if (context.mounted) context.pop();
                      }
                  }
                } catch (e) {
                  if (context.mounted) toast(context, "Couldn't do that: $e");
                }
              },
              itemBuilder: (_) => [
                // one Edit for everything about it: name, description, picture, who sees it, songs or rules
                if (editable) const PopupMenuItem(value: 'edit', child: Text('Edit')),
                const PopupMenuItem(value: 'menu', child: Text('Pin, queue, download…')),
                if (editable && rules == null)
                  const PopupMenuItem(value: 'invite', child: Text('Chorus · Invite to edit')),
                const PopupMenuItem(value: 'transitions', child: Text('Edit transitions')),
                if (ref.read(linkedPlaylistProvider(widget.id)) != null)
                  const PopupMenuItem(value: 'linked', child: Text('Linked playlist…')),
                if (editable) const PopupMenuItem(value: 'delete', child: Text('Delete')),
              ],
            )
        : null;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: overArtBar(context),
        surfaceTintColor: Colors.transparent,
        title: _title.title(pl.value?.name ?? ''),
        actions: [if (!inRow) ?menu],
      ),
      body: _title.wrap(AsyncView(pl, (Playlist p) {
        final songs = p.songs.where((s) => !s.isLookup).toList();
        final pending = p.songs.length - songs.length;
        final mine = ref.watch(playlistCoversProvider)[p.id];
        if (online && coverIsStale(mine, p.coverArt)) {
          // the server has the new picture now: the phone's copy can go (not while offline: the server's
          // picture may not be on the device, and the copy is)
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => ref.read(playlistCoversProvider.notifier).tidy(p.id, p.coverArt),
          );
        }
        pollIf(pending > 0, () => ref.invalidate(playlistProvider(widget.id)));
        final canAdd = editable && rules == null;
        final edit = editable
            ? IconButton(
                tooltip: 'Edit',
                icon: const Icon(Icons.edit_outlined),
                onPressed: () => openPlaylistEditor(context, ref, p, rules: rules),
              )
            : null;
        final add = canAdd
            ? IconButton(
                tooltip: 'Add songs',
                icon: const Icon(Icons.playlist_add_rounded),
                onPressed: () => _addSongs(p),
              )
            : null;
        return RefreshIndicator(
          onRefresh: () async => ref.invalidate(playlistProvider(widget.id)),
          child: LazyListView(
            padding: EdgeInsets.zero, // the header's art runs under the see-through bar (as on an album)
            header: [
              CollectionHeader(
                cover: shownPlaylistCover(mine, p.coverArt, online: online),
                title: p.name,
                icon: Icons.queue_music_rounded,
                onCoverTap: editable ? () => showPlaylistPicture(context, ref, p) : null,
                lines: [
                  if (p.comment.isNotEmpty) Text(p.comment, style: Theme.of(context).textTheme.bodyMedium),
                  Text(
                    '${nSongs(p.songs.length)} · ${formatDuration(p.duration ?? p.songs.fold<int>(0, (n, s) => n + (s.duration ?? 0)))}'
                    '${online ? (p.public ? ' · Public' : ' · Private') : ''}'
                    '${pending > 0 ? ' · $pending waiting to download' : ''}',
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
              if (songs.isNotEmpty)
                PlayButtons(
                  source: PlayContext.playlist(p.id, p.name).key,
                  onPlay: () => audioHandler.playSongs(songs, context: PlayContext.playlist(p.id, p.name)),
                  onShuffle: () =>
                      audioHandler.playSongs(songs, shuffle: true, context: PlayContext.playlist(p.id, p.name)),
                  leading: [DownloadToggle(pinKey: 'playlist:${p.id}', songs: () async => songs)],
                  extra: [?edit, ?add, if (inRow) ?menu],
                )
              else if (p.songs.isEmpty && canAdd)
                // a new playlist: the one thing to do next, big
                EmptyState(
                  Icons.queue_music_rounded,
                  'No songs yet',
                  hint: 'Find songs in your library and ${isDesktop ? 'click' : 'tap'} + to add them.',
                  action: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      FilledButton.icon(
                        onPressed: () => _addSongs(p),
                        icon: const Icon(Icons.add_rounded),
                        label: const Text('Add songs'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => openPlaylistEditor(context, ref, p),
                        icon: const Icon(Icons.edit_outlined),
                        label: const Text('Edit'),
                      ),
                    ],
                  ),
                )
              else if (edit != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 4, 16, 8),
                  child: Row(children: [edit]),
                ),
              if (p.songs.isNotEmpty) const SongTableHeader(),
            ],
            count: p.songs.length,
            itemBuilder: (_, i) => SongTile(
              p.songs[i],
              list: songs,
              playContext: PlayContext.playlist(p.id, p.name),
              inPlaylist: canAdd && !p.songs[i].isLookup ? PlaylistSpot(p.id, p.name, i) : null,
            ),
            footer: const [SizedBox(height: 24)],
          ),
        );
      }, onRetry: () => ref.invalidate(playlistProvider(widget.id)))),
    );
  }
}

// ── Genre ──
class GenreScreen extends ConsumerWidget {
  const GenreScreen({super.key, required this.name});
  final String name;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final albums = ref.watch(genreAlbumsProvider(name));
    final songs = ref.watch(genreSongsProvider(name));
    final list = songs.value?.list ?? const <Song>[];
    final shown = [for (final a in albums.value?.list ?? const <Album>[]) if (!a.isLookup) a];
    // how many there are in all: only the first ones have been fetched
    final known = ref.watch(genresProvider).value?.where((g) => g.name == name).firstOrNull;
    final nAlbums = _total(shown.length, albums.value, known?.albumCount);
    final nSongs = _total(list.length, songs.value, known?.songCount);
    return Scaffold(
      appBar: AppBar(title: Text(name)),
      body: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n.depth == 0 && n.metrics.extentAfter < 800) ref.read(genreSongsProvider(name).notifier).more();
          return false;
        },
        child: LazyListView(
          count: list.length,
          itemBuilder: (_, i) => SongTile(list[i], list: list, index: i),
          header: [
            PlayButtons(
              source: 'genre:$name',
              // what's in it, beside the buttons (the row was empty on the left)
              leading: [
                if (_counts(nAlbums, nSongs) case final c?)
                  Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Text(
                      c,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
              onPlay: () async => audioHandler.playSongs(
                await ref.read(repoProvider).randomSongs(size: 200, genre: name),
                source: 'genre:$name',
              ),
              onShuffle: () async => audioHandler.playSongs(
                await ref.read(repoProvider).randomSongs(size: 200, genre: name),
                shuffle: true,
                source: 'genre:$name',
              ),
            ),
            albums.when(
              data: (_) => Shelf(
                title: 'Albums',
                onEnd: () => ref.read(genreAlbumsProvider(name).notifier).more(),
                children: [for (final a in shown) AlbumCard(a)],
              ),
              loading: () => const SizedBox(height: 40),
              error: (_, _) => const SizedBox.shrink(),
            ),
            ...switch (songs) {
              AsyncData() => [SectionTitle('Songs (${nSongs!.$1}${nSongs.$2 ? '+' : ''})')],
              AsyncError(:final error) => [Padding(padding: const EdgeInsets.all(16), child: Text('$error'))],
              _ => [
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: CircularProgressIndicator()),
                ),
              ],
            },
          ],
          footer: [
            if (songs.value case GenrePart(whole: false, :final error))
              error == null
                  ? const Padding(
                      padding: EdgeInsets.all(24),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : ListTile(
                      title: Text('$error'),
                      trailing: TextButton(
                        onPressed: () => ref.read(genreSongsProvider(name).notifier).more(again: true),
                        child: const Text('Try again'),
                      ),
                    ),
          ],
        ),
      ),
    );
  }
}

/// How many there are, and whether there are more than that (the server doesn't say how many).
(int, bool)? _total(int have, GenrePart<Object?>? part, int? known) => part == null
    ? null
    : part.whole
    ? (have, false)
    : known != null && known >= have
    ? (known, false)
    : (have, true);

String? _counts((int, bool)? albums, (int, bool)? songs) {
  String? n((int, bool)? c, String one) =>
      c == null || c.$1 == 0 ? null : '${c.$1}${c.$2 ? '+' : ''} $one${c.$1 == 1 ? '' : 's'}';
  final parts = [?n(albums, 'album'), ?n(songs, 'song')];
  return parts.isEmpty ? null : parts.join(' · ');
}

// ── Folders (browse the music folders as they are on the server) ──
class FoldersScreen extends ConsumerStatefulWidget {
  const FoldersScreen({super.key, this.id, this.title});
  final String? id, title;
  @override
  ConsumerState<FoldersScreen> createState() => _FoldersScreenState();
}

class _FoldersScreenState extends ConsumerState<FoldersScreen> {
  late Future<List<DirEntry>> _future;

  @override
  void initState() {
    super.initState();
    final c = ref.read(clientProvider);
    final id = widget.id;
    _future = c == null
        ? Future.error('Not signed in')
        : id == null
        // your real folders when the server can show them; else Navidrome's (artist / album) view
        ? c.realFolder('').then((r) => r ?? c.indexes())
        : id.startsWith('path:')
        ? c.realFolder(id.substring(5)).then((r) => r ?? (throw Exception("Couldn't open this folder")))
        : c.directory(id);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title ?? 'Folders')),
      body: FutureBuilder<List<DirEntry>>(
        future: _future,
        builder: (ctx, snap) {
          if (snap.hasError) return Center(child: Text('${snap.error}'));
          if (!snap.hasData) return const Center(child: CircularProgressIndicator());
          final entries = snap.data!;
          final songs = entries.where((e) => !e.isDir && e.song != null).map((e) => e.song!).toList();
          final dirs = entries.where((e) => e.isDir).toList();
          void open(DirEntry e) => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => FoldersScreen(id: e.id, title: e.name)),
          );
          if (isDesktop) {
            if (entries.isEmpty) return const EmptyState(Icons.folder_open_rounded, 'This folder is empty');
            // the folders side by side (one a row left most of a wide window bare, and a long way to scroll),
            // the songs in it under them
            return CustomScrollView(
              slivers: [
                if (dirs.isNotEmpty)
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                    sliver: SliverGrid(
                      gridDelegate: rowCardGrid(56),
                      delegate: SliverChildBuilderDelegate(childCount: dirs.length, (context, i) {
                        final e = dirs[i];
                        return RowCard(
                          leading: e.coverArt.isNotEmpty
                              ? Cover(e.coverArt, size: double.infinity, radius: 0)
                              : const Icon(Icons.folder_rounded),
                          title: e.name,
                          onTap: () => open(e),
                        );
                      }),
                    ),
                  ),
                if (songs.isNotEmpty)
                  SliverToBoxAdapter(
                    child: PlayButtons(
                      source: 'folder:${widget.id}',
                      onPlay: () => audioHandler.playSongs(songs, source: 'folder:${widget.id}'),
                      onShuffle: () => audioHandler.playSongs(songs, shuffle: true, source: 'folder:${widget.id}'),
                    ),
                  ),
                SliverList.builder(
                  itemCount: songs.length,
                  itemBuilder: (_, i) => SongTile(songs[i], list: songs, index: i),
                ),
                const SliverToBoxAdapter(child: SizedBox(height: 24)),
              ],
            );
          }
          return LazyListView(
            header: [
              if (songs.isNotEmpty)
                PlayButtons(
                  source: 'folder:${widget.id}',
                  onPlay: () => audioHandler.playSongs(songs, source: 'folder:${widget.id}'),
                  onShuffle: () => audioHandler.playSongs(songs, shuffle: true, source: 'folder:${widget.id}'),
                ),
            ],
            count: dirs.length + songs.length,
            itemBuilder: (_, i) {
              if (i >= dirs.length) return SongTile(songs[i - dirs.length], list: songs, index: i - dirs.length);
              final e = dirs[i];
              return ListTile(
                leading: e.coverArt.isNotEmpty ? Cover(e.coverArt, size: 44) : const Icon(Icons.folder_outlined),
                title: Text(e.name),
                onTap: () => open(e),
              );
            },
          );
        },
      ),
    );
  }
}

// ── Internet radio (stations saved in Navidrome) ──
class RadioScreen extends ConsumerWidget {
  const RadioScreen({super.key});

  static Widget art(String streamUrl, {double size = 48, double radius = 8}) {
    final pic = stationArt(streamUrl);
    // no picture: the same tile as a song or podcast without one (a bare icon didn't line up with them)
    final fallback = Cover('', size: size, radius: radius, icon: Icons.cell_tower_rounded);
    if (pic == null) return fallback;
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: Image.network(pic, width: size, height: size, fit: BoxFit.cover, errorBuilder: (_, _, _) => fallback),
    );
  }

  static void _play(InternetRadio r) {
    final pic = stationArt(r.streamUrl);
    audioHandler.playRadio(r, art: pic == null ? null : Uri.tryParse(pic));
  }

  Future<void> _menu(BuildContext context, WidgetRef ref, InternetRadio r) async {
    final v = await showAppSheet<String>(
      menu: true, // the desktop: a menu where the mouse is
      useRootNavigator: true,
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(title: Text(r.name, style: Theme.of(ctx).textTheme.titleMedium)),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Edit'),
              onTap: () => Navigator.pop(ctx, 'edit'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Delete'),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (!context.mounted || v == null) return;
    final c = ref.read(clientProvider);
    if (c == null) return;
    try {
      if (v == 'delete') {
        if (!await confirm(context, 'Delete "${r.name}"?', 'It is removed from your server for every app.')) return;
        await c.deleteRadio(r.id);
      } else {
        final edited = await showStationForm(context, initial: r);
        if (edited == null) return;
        await c.updateRadio(r.id, edited.name, edited.streamUrl, homePageUrl: edited.homePageUrl);
      }
      ref.invalidate(radiosProvider);
    } catch (e) {
      if (context.mounted) toast(context, "Couldn't change the station: $e");
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final online = ref.watch(repoProvider).online;
    final playing = ref.watch(mediaItemProvider).value?.id;
    final cs = Theme.of(context).colorScheme;
    Future<void> add() async {
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AddStationScreen()));
      ref.invalidate(radiosProvider);
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('Radio stations'),
        actions: [if (online && isDesktop) AddButton('Add station', onPressed: add)],
      ),
      floatingActionButton: online && !isDesktop
          ? FloatingActionButton.extended(
              icon: const Icon(Icons.add),
              label: const Text('Add station'),
              onPressed: add,
            )
          : null,
      body: AsyncView(ref.watch(radiosProvider), (List<InternetRadio> list) {
        if (list.isEmpty) {
          // (the phone's Add station is the button at the bottom of the page)
          return EmptyState(
            Icons.cell_tower_rounded,
            'No radio stations yet',
            hint: !online
                ? "Can't reach your server. Your stations are kept there."
                : isDesktop
                ? 'Find a station by name, or paste its address.'
                : 'Tap Add station to find one by name, or paste its address.',
            action: online && isDesktop
                ? FilledButton.tonalIcon(
                    icon: const Icon(Icons.add_rounded, size: 20),
                    label: const Text('Add station'),
                    onPressed: add,
                  )
                : null,
            scrolls: true,
          );
        }
        if (isDesktop) {
          // the stations side by side as cards: one a row put the name at one edge of a wide window and its
          // menu at the other
          return GridView.builder(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
            gridDelegate: rowCardGrid(72),
            itemCount: list.length,
            itemBuilder: (context, i) {
              final r = list[i];
              final on = playing == 'radio-${r.id}';
              return RowCard(
                leading: art(r.streamUrl, size: 72, radius: 0),
                title: r.name,
                subtitle: tidyAddress(r.homePageUrl.isNotEmpty ? r.homePageUrl : r.streamUrl),
                active: on,
                onTap: () => _play(r),
                onMenu: () => _menu(context, ref, r),
              );
            },
          );
        }
        return RefreshIndicator(
          onRefresh: () async => ref.invalidate(radiosProvider),
          child: ListView(
            padding: const EdgeInsets.only(bottom: 96),
            children: [
              for (final r in list)
                GestureDetector(onSecondaryTap: () => _menu(context, ref, r), child: ListTile(
                  leading: art(r.streamUrl),
                  title: Text(
                    r.name,
                    style: playing == 'radio-${r.id}'
                        ? TextStyle(color: cs.primary, fontWeight: FontWeight.w600)
                        : null,
                  ),
                  subtitle: Text(
                    tidyAddress(r.homePageUrl.isNotEmpty ? r.homePageUrl : r.streamUrl),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: IconButton(tooltip: 'More', icon: const Icon(Icons.more_horiz_rounded), onPressed: () => _menu(context, ref, r)),
                  onLongPress: () => _menu(context, ref, r),
                  onTap: () => _play(r),
                )),
            ],
          ),
        );
      }),
    );
  }
}

/// A web address as a short line under a name: without "https://", "www." or a bare slash at the end.
String tidyAddress(String url) {
  var s = url.trim().replaceFirst(RegExp(r'^[a-z][a-z0-9+.-]*://', caseSensitive: false), '');
  if (s.toLowerCase().startsWith('www.')) s = s.substring(4);
  if (s.endsWith('/')) s = s.substring(0, s.length - 1);
  return s;
}

/// Desktop: the grid for [RowCard]s, each [height] tall: as many across as fit at [RowCardGrid.minWidth] or
/// wider (so a narrow window gets one a row with room for the name, not two with the name cut to a few letters).
SliverGridDelegate rowCardGrid(double height) => RowCardGrid(height);

class RowCardGrid extends SliverGridDelegate {
  const RowCardGrid(this.height);
  final double height;
  static const minWidth = 300.0, gap = 8.0;

  /// How many cards go across a page [width] wide.
  static int across(double width) => math.max(1, (width + gap) ~/ (minWidth + gap));

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) {
    final n = across(constraints.crossAxisExtent);
    final w = math.max(0.0, (constraints.crossAxisExtent - gap * (n - 1)) / n);
    return SliverGridRegularTileLayout(
      crossAxisCount: n,
      mainAxisStride: height + gap,
      crossAxisStride: w + gap,
      childMainAxisExtent: height,
      childCrossAxisExtent: w,
      reverseCrossAxis: axisDirectionIsReversed(constraints.crossAxisDirection),
    );
  }

  @override
  bool shouldRelayout(RowCardGrid oldDelegate) => oldDelegate.height != height;
}

/// Desktop: one thing in a grid of short wide cards (a radio station, a folder): its picture filling the card's
/// left end, a name and a line under it, and "More" when it has a menu (a right click opens it too).
/// [active]: it's what is playing.
class RowCard extends StatelessWidget {
  const RowCard({
    super.key,
    required this.leading,
    required this.title,
    this.subtitle = '',
    this.active = false,
    this.onTap,
    this.onMenu,
  });
  final Widget leading;
  final String title, subtitle;
  final bool active;
  final VoidCallback? onTap, onMenu;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(AppLook.of(context).r(10)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onSecondaryTap: onMenu,
        onLongPress: onMenu,
        child: Row(
          children: [
            AspectRatio(
              aspectRatio: 1,
              child: IconTheme.merge(
                data: IconThemeData(color: cs.onSurfaceVariant),
                child: ColoredBox(color: cs.onSurface.withValues(alpha: 0.06), child: leading),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (active)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Icon(Icons.graphic_eq_rounded, size: 16, color: cs.primary, semanticLabel: 'Playing'),
                        ),
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: t.titleSmall?.copyWith(color: active ? cs.primary : null),
                        ),
                      ),
                    ],
                  ),
                  if (subtitle.isNotEmpty)
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                    ),
                ],
              ),
            ),
            if (onMenu != null)
              IconButton(tooltip: 'More', icon: const Icon(Icons.more_horiz_rounded), onPressed: onMenu)
            else
              const SizedBox(width: 12),
          ],
        ),
      ),
    );
  }
}

/// Name / stream address / homepage form for a station. Returns null when cancelled.
Future<InternetRadio?> showStationForm(BuildContext context, {InternetRadio? initial}) {
  final name = TextEditingController(text: initial?.name ?? '');
  final url = TextEditingController(text: initial?.streamUrl ?? '');
  final home = TextEditingController(text: initial?.homePageUrl ?? '');
  return showDialog<InternetRadio>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(initial == null ? 'Add a station' : 'Edit station'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: name,
              decoration: const InputDecoration(labelText: 'Name'),
              textInputAction: TextInputAction.next,
            ),
            TextField(
              controller: url,
              decoration: const InputDecoration(labelText: 'Stream address', hintText: 'https://…'),
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.next,
            ),
            TextField(
              controller: home,
              decoration: const InputDecoration(labelText: 'Website (optional)'),
              keyboardType: TextInputType.url,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(
          onPressed: () {
            final u = url.text.trim();
            if (name.text.trim().isEmpty || !(u.startsWith('http://') || u.startsWith('https://'))) {
              toast(ctx, 'Give it a name and an http(s) stream address');
              return;
            }
            Navigator.pop(ctx, InternetRadio(initial?.id ?? '', name.text.trim(), u, home.text.trim()));
          },
          child: const Text('Save'),
        ),
      ],
    ),
  );
}

/// Find stations in the Radio Browser directory (or paste an address) and save them to your server.
class AddStationScreen extends ConsumerStatefulWidget {
  const AddStationScreen({super.key});
  @override
  ConsumerState<AddStationScreen> createState() => _AddStationScreenState();
}

class _AddStationScreenState extends ConsumerState<AddStationScreen> {
  final _ctl = TextEditingController();
  late Future<List<RadioBrowserStation>> _results = searchStations('');
  final _added = <String>{};
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    _ctl.dispose();
    super.dispose();
  }

  void _search(String q) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 450), () {
      if (mounted) setState(() => _results = searchStations(q));
    });
  }

  Future<void> _add(String name, String url, String homepage, String favicon) async {
    final c = ref.read(clientProvider);
    if (c == null) return;
    try {
      await c.createRadio(name, url, homePageUrl: homepage);
      rememberStationArt(url, favicon);
      if (mounted) setState(() => _added.add(url));
      if (mounted) toast(context, 'Added $name');
    } catch (e) {
      if (mounted) toast(context, "Couldn't add it (your account must be a Navidrome admin): $e");
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Add station'),
        actions: [
          TextButton.icon(
            icon: const Icon(Icons.link),
            label: const Text('By address'),
            onPressed: () async {
              final r = await showStationForm(context);
              if (r != null) await _add(r.name, r.streamUrl, r.homePageUrl, '');
            },
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: SearchBar(
              controller: _ctl,
              hintText: 'Search stations (name, city, genre…)',
              leading: const Icon(Icons.search),
              elevation: const WidgetStatePropertyAll(0),
              onChanged: _search,
            ),
          ),
          Expanded(
            child: FutureBuilder<List<RadioBrowserStation>>(
              future: _results,
              builder: (_, snap) {
                if (snap.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snap.hasError) return Center(child: Text('${snap.error}'));
                final list = snap.data ?? const <RadioBrowserStation>[];
                if (list.isEmpty) {
                  return const EmptyState(Icons.search_off_rounded, 'No stations found', hint: 'Try other words.', scrolls: true);
                }
                return ListView(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                      child: Text(
                        _ctl.text.trim().isEmpty ? 'Most listened' : 'Results from Radio Browser',
                        style: t.labelLarge?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ),
                    for (final st in list)
                      ListTile(
                        leading: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: st.favicon.startsWith('http')
                              ? Image.network(
                                  st.favicon,
                                  width: 48,
                                  height: 48,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, _, _) =>
                                      const SizedBox(width: 48, height: 48, child: Icon(Icons.cell_tower_rounded)),
                                )
                              : const SizedBox(width: 48, height: 48, child: Icon(Icons.cell_tower_rounded)),
                        ),
                        title: Text(st.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(st.details, maxLines: 1, overflow: TextOverflow.ellipsis),
                        onTap: () => audioHandler.playRadio(
                          InternetRadio('preview', st.name, st.url, st.homepage),
                          art: Uri.tryParse(st.favicon),
                        ),
                        trailing: _added.contains(st.url)
                            ? Icon(Icons.check_circle, color: cs.primary)
                            : IconButton(
                                tooltip: 'Add to my stations',
                                icon: const Icon(Icons.add_circle_outline),
                                onPressed: () => _add(st.name, st.url, st.homepage, st.favicon),
                              ),
                      ),
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        '$tapWord a station to listen first. Stations come from radio-browser.info.',
                        style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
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
