import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/appearance.dart';
import '../../core/settings.dart';
import '../../data/library.dart';
import '../../data/models.dart';
import '../../data/podcast_search.dart';
import '../../playback/handler.dart';
import '../actions.dart';
import '../../data/song_id.dart' show canIdentify;
import '../whats_playing.dart';
import '../../core/platform.dart' show isDesktop;
import '../../core/anonymous.dart';
import '../../data/local_files.dart' show localLibraryProvider;
import '../../data/search_text.dart';
import '../../data/playlist_covers.dart' show playlistCoversProvider, shownPlaylistCover;
import '../state.dart' show genresProvider, mediaItemProvider, playlistsProvider;
import '../sheets.dart';
import '../widgets.dart';
import 'podcasts.dart' show EpisodeTile, PodcastCard, playEpisodeAgain, podcastNamesProvider;

/// One entry in "Recent searches": a song, album, artist, podcast or episode you opened from search, or a
/// search you typed.
class RecentItem {
  RecentItem(this.kind, this.id, this.title, {this.subtitle = '', this.cover = '', this.song});
  final String kind; // song, album, artist, podcast, episode, query
  final String id, title, subtitle, cover;
  final Song? song;

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'id': id,
    'title': title,
    'subtitle': subtitle,
    'cover': cover,
    if (song != null) 'song': song!.toJson(),
  };

  static RecentItem? fromJson(Object? j) {
    if (j is! Map) return null;
    final kind = '${j['kind'] ?? ''}', id = '${j['id'] ?? ''}';
    if (kind.isEmpty || id.isEmpty) return null;
    final sj = j['song'];
    return RecentItem(
      kind,
      id,
      '${j['title'] ?? ''}',
      subtitle: '${j['subtitle'] ?? ''}',
      cover: '${j['cover'] ?? ''}',
      song: sj is Map ? Song.fromJson(sj.cast<String, dynamic>()) : null,
    );
  }
}

/// Recent searches, newest first (at most 30), kept on the phone. Older apps saved only typed text.
List<RecentItem> recentSearches() {
  final out = <RecentItem>[];
  try {
    for (final e in jsonDecode(prefs.getString('recentSearch') ?? '[]') as List) {
      final r = RecentItem.fromJson(e);
      if (r != null) out.add(r);
    }
  } catch (_) {}
  if (out.isEmpty) {
    for (final q in prefs.getStringList('searchHistory') ?? const <String>[]) {
      out.add(RecentItem('query', q, q));
    }
  }
  return out;
}

void _saveRecents(List<RecentItem> l) =>
    keptPrefs.setString('recentSearch', jsonEncode(l.take(30).map((e) => e.toJson()).toList()));

/// (Not in anonymous mode. Taking searches out of the list works in it too, and lasts.)
void addRecent(RecentItem r) {
  if (anonymous) return;
  _saveRecents([r, ...recentSearches().where((x) => !(x.kind == r.kind && x.id == r.id))]);
}

void removeRecent(RecentItem r) =>
    _saveRecents(recentSearches().where((x) => !(x.kind == r.kind && x.id == r.id)).toList());

/// The desktop window's own search box (null on the phone). When it's there, the Search page shows no box of
/// its own and searches as you type in that one.
ValueNotifier<String>? searchBoxText;

class SearchScreen extends ConsumerStatefulWidget {
  const SearchScreen({super.key, this.initialQuery = ''});
  final String initialQuery; // the desktop's search box: search for this at once
  @override
  ConsumerState<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends ConsumerState<SearchScreen> {
  void _safeSetState(VoidCallback f) {
    if (mounted) setState(f);
  }

  final _ctl = TextEditingController();
  Timer? _debounce, _quick;
  String _serverShown = ''; // the query whose server answer is on screen
  SearchResult? _result;
  List<LyricFind<Song>> _lyrics = const []; // the songs that have the words in their lyrics, with the line
  String _lyricsFor = ''; // what was typed when they were asked for (they're shown for that only)
  String _query = '';
  String _episodesOpen = ''; // the search whose episodes are all listed (a few are, at first)
  bool _loading = false;
  String? _error;
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    final q = widget.initialQuery.trim();
    if (q.isNotEmpty) {
      _ctl.text = q;
      Future.microtask(() => _run(q));
    }
    searchBoxText?.addListener(_fromBox);
  }

  void _fromBox() {
    final q = searchBoxText!.value;
    if (q == _ctl.text) return;
    _ctl.text = q;
    _changed(q);
  }

  @override
  void dispose() {
    searchBoxText?.removeListener(_fromBox);
    _debounce?.cancel();
    _quick?.cancel();
    _ctl.dispose();
    super.dispose();
  }

  void _changed(String q) {
    _debounce?.cancel();
    _quick?.cancel();
    _quick = Timer(const Duration(milliseconds: 120), () => _runQuick(q));
    _debounce = Timer(const Duration(milliseconds: 450), () => _run(q));
  }

  /// Matches from the phone's copy of the library, shown at once while the server's answer comes.
  Future<void> _runQuick(String q) async {
    q = q.trim();
    if (q.isEmpty || ref.read(offlineProvider)) return;
    try {
      final r = await ref.read(dbProvider).search(q);
      if (!mounted || q != _ctl.text.trim() || _serverShown == q || r.isEmpty) return;
      _safeSetState(() {
        _query = q;
        _result = r;
      });
    } catch (_) {}
  }

  Future<void> _run(String q) async {
    q = q.trim();
    _safeSetState(() {
      _query = q;
      _error = null;
    });
    if (q.isEmpty) {
      _seq++;
      _safeSetState(() {
        _result = null;
        _lyrics = const [];
        _loading = false;
      });
      return;
    }
    final seq = ++_seq;
    _safeSetState(() => _loading = true);
    final repo = ref.read(repoProvider);
    final query = SearchQuery.parse(q);
    // `lyrics:` alone asks for songs by their words only; with names too, the server narrows the songs down
    final onlyLyrics = query.lyrics != null && !query.hasNames;
    final words = query.lyrics ?? (query.hasFilters ? null : q);
    // the songs that have the words in their lyrics come on their own (the names don't wait for them)
    final lyrics = words == null || (query.lyrics != null && !onlyLyrics)
        ? Future<void>.value()
        : repo
              .searchLyrics(words, count: onlyLyrics ? 30 : 12)
              .then<void>((l) {
                if (seq != _seq) return;
                _safeSetState(() {
                  _lyrics = l;
                  _lyricsFor = q;
                });
              })
              .catchError((_) {
                if (seq == _seq) _safeSetState(() => _lyrics = const []);
              });
    try {
      final r = onlyLyrics ? const SearchResult() : await repo.search(q, lyrics: false);
      if (seq != _seq) return;
      _serverShown = q;
      _safeSetState(() {
        _result = r;
        if (words == null || (query.lyrics != null && !onlyLyrics)) _lyrics = const [];
      });
      await lyrics;
    } catch (e) {
      if (seq == _seq) _safeSetState(() => _error = '$e');
    } finally {
      if (seq == _seq && mounted) _safeSetState(() => _loading = false);
    }
  }

  /// Only words were typed: the filters (artist:, lyrics:, …) are about music.
  bool get _plainWords {
    final q = SearchQuery.parse(_query);
    return q.terms.isNotEmpty && !q.hasFilters;
  }

  void _remember(String q) {
    if (q.isEmpty) return;
    addRecent(RecentItem('query', q, q));
  }

  void _rememberSong(Song x) =>
      addRecent(RecentItem('song', x.id, x.title, subtitle: 'Song · ${x.artist}', cover: x.coverArt, song: x));

  @override
  Widget build(BuildContext context) {
    final r = _result;
    final showLookup = ref.watch(settingsProvider.select((s) => s.showLookup));
    final offline = ref.watch(offlineProvider);
    return Scaffold(
      // the desktop: no box here, the window's own search box drives this page
      appBar: searchBoxText != null ? null : _bar(offline),
      body: Column(
        children: [
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          Expanded(child: _body(r, showLookup)),
        ],
      ),
    );
  }

  AppBar _bar(bool offline) => AppBar(
    titleSpacing: 8,
    title: SearchBar(
      controller: _ctl,
      hintText: offline ? 'Search your downloads' : 'Music, podcasts, lyrics',
      leading: const Icon(Icons.search),
      trailing: [
        if (_ctl.text.isEmpty && !offline && canIdentify)
          IconButton(
            tooltip: 'Pitch · What\'s playing?',
            icon: const Icon(Icons.hearing_rounded),
            onPressed: () => showWhatsPlaying(context),
          ),
        if (_ctl.text.isNotEmpty)
          IconButton(
            tooltip: 'Clear',
            icon: const Icon(Icons.close),
            onPressed: () {
              _ctl.clear();
              _run('');
            },
          ),
      ],
      elevation: const WidgetStatePropertyAll(0),
      onChanged: _changed,
      onSubmitted: (q) {
        _remember(q.trim());
        _run(q);
      },
    ),
  );

  Widget _body(SearchResult? r, bool showLookup) {
    if (_error != null) return Center(child: Text(_error!));
    if (r == null) {
      final recents = recentSearches();
      final cs = Theme.of(context).colorScheme;
      if (recents.isEmpty) {
        return const EmptyState(
          Icons.search_rounded,
          'Search your library',
          hint:
              'Songs, albums, artists, playlists and podcasts, or a line you remember from a song. The spelling '
              'doesn\'t have to be right. To narrow it down: artist:queen, genre:jazz, year:1975 or year:80s.',
          scrolls: true,
        );
      }
      return ListView(
        children: [
          if (recents.isNotEmpty)
            SectionTitle(
              'Recent searches',
              trailing: TextButton(
                onPressed: () => _safeSetState(() {
                  keptPrefs.remove('recentSearch');
                  keptPrefs.remove('searchHistory');
                }),
                child: const Text('Clear all'),
              ),
            ),
          for (final h in recents)
            // (the desktop: a right click on a song you looked up, its menu)
            MenuArea(onMenu: h.song == null ? null : () => showSongMenu(context, ref, h.song!), child: ListTile(
              leading: switch (h.kind) {
                'query' => const SizedBox(width: 48, height: 48, child: Icon(Icons.history)),
                'artist' => Cover(h.cover, size: 48, circle: true, icon: Icons.person),
                'podcast' || 'episode' => Cover(h.cover, size: 48, radius: 6, icon: Icons.podcasts_rounded),
                _ => Cover(h.cover, size: 48, radius: 6, icon: Icons.music_note_outlined),
              },
              title: Text(h.title, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: h.subtitle.isEmpty
                  ? null
                  : Text(
                      h.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
              trailing: IconButton(
                icon: const Icon(Icons.close, size: 20),
                tooltip: 'Remove',
                onPressed: () => _safeSetState(() => removeRecent(h)),
              ),
              onTap: () {
                addRecent(h); // back to the top
                switch (h.kind) {
                  case 'query':
                    _ctl.text = h.title;
                    _run(h.title);
                  case 'artist':
                    context.push('/artist/${h.id}');
                  case 'album':
                    context.push('/album/${h.id}');
                  case 'podcast':
                    context.push('/podcast/${h.id}');
                  case 'episode':
                    if (h.song != null) playEpisodeAgain(ref, h.song!);
                  case 'song':
                    final x = h.song;
                    if (x == null) return;
                    if (x.isLookup && !audioHandler.autoGet) {
                      showSongMenu(context, ref, x);
                    } else {
                      audioHandler.playSongs([x]);
                    }
                }
                _safeSetState(() {});
              },
            )),
        ],
      );
    }
    // files on this device that match (local_files.dart): searched here, never sent to the server
    final local = ref.watch(localLibraryProvider).search(_query);
    final songs = r.songs.where((s) => !s.isLookup).toList();
    final firstOther = songs.indexWhere((s) => !s.inLibrary);
    final lookupSongs = showLookup ? r.songs.where((s) => s.isLookup).toList() : const <Song>[];
    final albums = r.albums.where((a) => !a.isLookup).toList();
    final lookupAlbums = showLookup ? r.albums.where((a) => a.isLookup).toList() : const <Album>[];
    final artists = r.artists.where((a) => showLookup || !a.isLookup).toList();
    // (a song listed for its name isn't listed again for its words)
    final listed = {for (final s in songs.take(30)) s.id};
    final lyrics = [
      for (final l in _lyricsFor == _query ? _lyrics : const <LyricFind<Song>>[])
        if (!listed.contains(l.item.id)) l,
    ];
    final lyricSongs = [for (final l in lyrics) l.item];
    final lyricWords = fold(SearchQuery.parse(_query).lyrics ?? _query).split(' ');
    // playlists and genres by name: short lists the app has anyway, searched here
    final allPlaylists = ref.watch(playlistsProvider).value ?? const <Playlist>[];
    final playlists = [
      for (final i in matchNames(_query, [for (final p in allPlaylists) p.name]).take(6)) allPlaylists[i],
    ];
    final allGenres = ref.watch(genresProvider).value ?? const <Genre>[];
    final genres = [
      for (final i in matchNames(_query, [for (final g in allGenres) g.name]).take(4)) allGenres[i],
    ];
    // the podcasts you follow, and their episodes: searched here too (podcast_search.dart)
    final names = ref.watch(podcastNamesProvider).value;
    final podcasts = names?.find(_query) ?? PodcastNames.none;
    // shows you don't follow are looked for only when asked: that search goes to Apple's directory
    final morePodcasts = names != null && names.supported && !ref.watch(offlineProvider) && _plainWords
        ? '/podcasts/add?q=${Uri.encodeQueryComponent(_query)}'
        : null;
    if (r.isEmpty && local.isEmpty && lyrics.isEmpty && playlists.isEmpty && genres.isEmpty && podcasts.isEmpty) {
      if (_loading) return const SizedBox.shrink();
      if (names == null || !names.complete) {
        return const Align(alignment: Alignment.topCenter, child: LinearProgressIndicator(minHeight: 2));
      }
      return EmptyState(
        Icons.search_off_rounded,
        'Nothing found for "$_query"',
        hint: 'Try fewer words, or a line you remember from the song.',
        action: morePodcasts == null
            ? null
            : TextButton.icon(
                icon: const Icon(Icons.podcasts_rounded),
                label: const Text('Find new podcasts'),
                onPressed: () {
                  _remember(_query);
                  context.push(morePodcasts);
                },
              ),
        scrolls: true,
      );
    }
    void remember() => _remember(_query);
    void rememberSong(Song x) {
      remember();
      _rememberSong(x);
    }

    final shows = podcasts.shows.isEmpty
        ? null
        : Shelf(
            title: 'Podcasts',
            children: [
              for (final p in podcasts.shows)
                PodcastCard(
                  p,
                  width: AppLook.of(context).cardWidth,
                  onOpen: () {
                    remember();
                    addRecent(
                      RecentItem(
                        'podcast',
                        p.id,
                        p.title,
                        subtitle: ['Podcast', if (p.author.isNotEmpty) p.author].join(' · '),
                        cover: p.coverArt,
                      ),
                    );
                  },
                ),
            ],
          );
    final allEpisodes = _episodesOpen == _query;

    return NotificationListener<ScrollStartNotification>(
      onNotification: (_) {
        FocusScope.of(context).unfocus();
        return false;
      },
      child: ListView(
        children: [
          if (artists.isNotEmpty)
            Shelf(
              title: 'Artists',
              height: 102 + underCard(context, 58, names: 0, small: 2),
              children: [
                for (final a in artists)
                  ArtistCircleCard(
                    name: a.name,
                    cover: a.coverArt,
                    badge: a.isLookup ? LookupBadge(a.lookup) : (a.inLibrary ? null : const NotMineBadge()),
                    onTap: () {
                      remember();
                      addRecent(RecentItem('artist', a.id, a.name, subtitle: 'Artist', cover: a.coverArt));
                      context.push('/artist/${a.id}');
                    },
                  ),
              ],
            ),
          // a show by its name is above the songs; a guess at a misspelt one is below them
          if (podcasts.exact) ?shows,
          if (songs.isNotEmpty) ...[
            // an account with its own library: its songs first, then what else the server has (each can be added)
            if (firstOther != 0) const SectionTitle('Songs'),
            for (var i = 0; i < songs.length && i < 30; i++) ...[
              if (i == firstOther) const SectionTitle('On the server, not in your library'),
              SongTile(songs[i], list: songs, index: i, onOpen: () => rememberSong(songs[i])),
            ],
          ],
          if (local.isNotEmpty) ...[
            SectionTitle(isDesktop ? 'On this computer' : 'On this device'),
            for (var i = 0; i < local.length && i < 20; i++) SongTile(local[i], list: local, index: i),
          ],
          if (lyrics.isNotEmpty) ...[
            const SectionTitle('In the lyrics'),
            for (var i = 0; i < lyrics.length; i++)
              LyricFindTile(
                lyrics[i],
                words: lyricWords,
                list: lyricSongs,
                index: i,
                onOpen: () => rememberSong(lyrics[i].item),
              ),
          ],
          if (albums.isNotEmpty)
            Shelf(
              title: 'Albums',
              children: [
                for (final a in albums)
                  AlbumCard(
                    a,
                    onOpen: () {
                      remember();
                      addRecent(RecentItem('album', a.id, a.name, subtitle: 'Album · ${a.artist}', cover: a.coverArt));
                    },
                  ),
              ],
            ),
          if (!podcasts.exact) ?shows,
          if (podcasts.episodes.isNotEmpty) ...[
            const SectionTitle('Episodes'),
            for (final e in podcasts.episodes.take(allEpisodes ? podcasts.episodes.length : 5))
              EpisodeTile(
                e,
                showCover: true,
                onOpen: () {
                  remember();
                  addRecent(
                    RecentItem(
                      'episode',
                      e.id,
                      e.title,
                      subtitle: ['Episode', if (e.show.isNotEmpty) e.show].join(' · '),
                      cover: e.coverArt,
                      song: e.toSong(),
                    ),
                  );
                },
              ),
            if (!allEpisodes && podcasts.episodes.length > 5)
              Center(
                child: TextButton(
                  onPressed: () => _safeSetState(() => _episodesOpen = _query),
                  child: Text('Show more (${podcasts.episodes.length - 5})'),
                ),
              ),
          ],
          if (morePodcasts != null)
            ListTile(
              leading: const SizedBox(width: 46, height: 46, child: Icon(Icons.podcasts_rounded)),
              title: const Text('Find new podcasts'),
              subtitle: Text(
                'Look for "$_query" in shows you don\'t follow',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () {
                remember();
                context.push(morePodcasts);
              },
            ),
          if (playlists.isNotEmpty) ...[
            const SectionTitle('Playlists'),
            for (final p in playlists)
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                leading: Cover(
                  shownPlaylistCover(ref.watch(playlistCoversProvider)[p.id], p.coverArt),
                  size: 46,
                  radius: 8,
                  icon: Icons.queue_music_rounded,
                ),
                title: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: p.songCount == null ? null : Text(nSongs(p.songCount!)),
                onTap: () {
                  remember();
                  context.push('/playlist/${p.id}');
                },
              ),
          ],
          if (genres.isNotEmpty) ...[
            const SectionTitle('Genres'),
            for (final g in genres)
              ListTile(
                leading: const Cover('', size: 46, radius: 8, icon: Icons.label_outline),
                title: Text(g.name),
                subtitle: g.albumCount > 0 || g.songCount > 0
                    ? Text(
                        [
                          if (g.albumCount > 0) plural(g.albumCount, 'album'),
                          if (g.songCount > 0) nSongs(g.songCount),
                        ].join(' · '),
                      )
                    : null,
                onTap: () {
                  remember();
                  context.push('/genre/${Uri.encodeComponent(g.name)}');
                },
              ),
          ],
          if (lookupSongs.isNotEmpty || lookupAlbums.isNotEmpty) ...[
            const Divider(height: 32),
            const SectionTitle('Not in your library'),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                audioHandler.autoGet
                    ? 'Tap to play: Audition gets it to try. Heart it to keep it.'
                    : 'Tap to download through your server, or play a preview.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            for (final x in lookupSongs.take(30))
              SongTile(x, onOpen: () => rememberSong(x)),
            if (lookupAlbums.isNotEmpty)
              Shelf(title: 'Albums to get', children: [for (final a in lookupAlbums) AlbumCard(a)]),
          ],
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

/// A song found by its lyrics: the song, and under it the line that has the words (those words stand out).
class LyricFindTile extends ConsumerWidget {
  const LyricFindTile(this.find, {super.key, this.words = const [], this.list, this.index, this.onOpen});
  final LyricFind<Song> find;
  final List<String> words; // what was typed, as search compares it (search_text.dart: fold)
  final List<Song>? list;
  final int? index;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final song = find.item;
    final cs = Theme.of(context).colorScheme, t = Theme.of(context).textTheme;
    final current = ref.watch(mediaItemProvider.select((m) => m.value?.id == song.id));
    void menu() => showSongMenu(context, ref, song);
    final quiet = t.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    final loud = quiet?.copyWith(color: cs.onSurface, fontWeight: FontWeight.w700);
    bool typed(String word) {
      final f = fold(word);
      if (f.isEmpty) return false;
      for (var i = 0; i < words.length; i++) {
        if (words[i].isEmpty) continue;
        if (f == words[i] || (i == words.length - 1 && f.startsWith(words[i]))) return true;
      }
      return false;
    }

    final parts = find.line.split(' ');
    // (the desktop's rows: the hover highlight is a rounded row set in from the edges, as a song's is)
    final edge = isDesktop ? 8.0 : 0.0;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: edge),
      child: InkWell(
        borderRadius: isDesktop ? BorderRadius.circular(8) : null,
        onTap: () {
          onOpen?.call();
          final l = list != null && list!.contains(song) ? list! : [song];
          audioHandler.playSongs(l, index: index != null && l.length > 1 ? index! : l.indexOf(song));
        },
        onLongPress: menu,
        onSecondaryTap: menu,
        child: Padding(
          padding: EdgeInsets.fromLTRB(16 - edge, 6, isDesktop ? 0 : 4, 6),
          child: Row(
            children: [
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Cover(
                  song.coverArt,
                  size: 46,
                  radius: 8,
                  icon: Icons.music_note_outlined,
                  artist: song.artist,
                  album: song.album,
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      song.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.bodyLarge?.copyWith(
                        fontWeight: FontWeight.w500,
                        color: current ? cs.primary : cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(song.artist, maxLines: 1, overflow: TextOverflow.ellipsis, style: quiet),
                    if (find.line.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(right: 4, top: 2),
                            child: Icon(Icons.lyrics_outlined, size: 13, color: cs.onSurfaceVariant),
                          ),
                          Expanded(
                            child: Text.rich(
                              TextSpan(
                                children: [
                                  for (var i = 0; i < parts.length; i++)
                                    TextSpan(
                                      text: i == 0 ? parts[i] : ' ${parts[i]}',
                                      style: typed(parts[i]) ? loud : null,
                                    ),
                                ],
                              ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: quiet?.copyWith(fontStyle: FontStyle.italic),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              IconButton(
                tooltip: 'More',
                icon: Icon(Icons.more_horiz_rounded, color: cs.onSurfaceVariant),
                onPressed: menu,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
