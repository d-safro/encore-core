import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/appearance.dart';
import '../../core/platform.dart';
import '../../data/audiobooks.dart';
import '../../data/book_downloads.dart';
import '../../data/library.dart' show offlineProvider;
import '../../data/safe_store.dart';
import '../../playback/handler.dart';
import '../actions.dart' show toast;
import '../widgets.dart';

Future<void> _listen(BuildContext context, WidgetRef ref, Book b, {double? at}) async {
  final a = ref.read(absAccountProvider);
  final kept = ref.read(bookDownloadsProvider).kept[b.id];
  if (a == null && kept == null) return;
  try {
    await listen(
      ref.read(offlineProvider) ? null : a,
      b,
      at: at,
      local: kept?.tracks,
      play: (songs, index, pos) async {
        await audioHandler.playSongs(songs, index: index);
        if (pos > Duration.zero) await audioHandler.seek(pos);
      },
    );
  } catch (e) {
    if (context.mounted) toast(context, 'Couldn\'t play it: $e');
  }
}

/// Audiobooks (the title of Home's Audiobooks row): what you're listening to, then every book.
class AudiobooksScreen extends ConsumerStatefulWidget {
  const AudiobooksScreen({super.key});
  @override
  ConsumerState<AudiobooksScreen> createState() => _AudiobooksScreenState();
}

class _AudiobooksScreenState extends ConsumerState<AudiobooksScreen> {
  String _filter = '';

  @override
  Widget build(BuildContext context) {
    final a = ref.watch(absAccountProvider);
    final t = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Audiobooks')),
      body: a == null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.headphones_rounded, size: 48),
                    const SizedBox(height: 12),
                    Text('Your audiobooks, from Audiobookshelf', style: t.titleMedium, textAlign: TextAlign.center),
                    const SizedBox(height: 16),
                    FilledButton(onPressed: () => showAbsSignIn(context, ref), child: const Text('Sign in')),
                  ],
                ),
              ),
            )
          : RefreshIndicator(
              onRefresh: () async => ref.invalidate(booksProvider),
              child: AsyncView(
                ref.watch(booksProvider),
                (List<Book> all) {
                  final f = _filter.toLowerCase();
                  final shown = f.isEmpty
                      ? all
                      : all
                            .where((b) => b.title.toLowerCase().contains(f) || b.author.toLowerCase().contains(f))
                            .toList();
                  final going = all.where((b) => b.started).toList()..sort((x, y) => y.progress.compareTo(x.progress));
                  return ListView(
                    padding: const EdgeInsets.only(bottom: 32),
                    children: [
                      if (ref.watch(bookDownloadsProvider).kept.isNotEmpty && f.isEmpty)
                        Shelf(
                          title: 'On this device',
                          textHeight: BookCard.textHeight(context),
                          children: [for (final k in ref.watch(bookDownloadsProvider).kept.values) BookCard(k.book)],
                        ),
                      if (going.isNotEmpty && f.isEmpty)
                        Shelf(
                          title: 'Continue listening',
                          textHeight: BookCard.textHeight(context),
                          children: [for (final b in going) BookCard(b)],
                        ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                        child: TextField(
                          decoration: const InputDecoration(
                            prefixIcon: Icon(Icons.search_rounded),
                            hintText: 'Title or author',
                          ),
                          onChanged: (v) => setState(() => _filter = v.trim()),
                        ),
                      ),
                      if (shown.isEmpty)
                        const EmptyState(
                          Icons.headphones_rounded,
                          'No audiobooks here yet',
                          hint: 'Add some to your Audiobookshelf library.',
                        ),
                      for (final b in shown)
                        ListTile(
                          leading: Cover(b.cover, size: 52, radius: 8, icon: Icons.headphones_rounded),
                          title: Text(b.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                            [
                              b.author,
                              bookLength(b.duration),
                              if (b.finished) 'finished' else if (b.started) '${(b.progress * 100).round()}%',
                            ].where((x) => x.isNotEmpty).join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () => context.push('/audiobook/${b.id}'),
                        ),
                    ],
                  );
                },
                onRetry: () => ref.invalidate(booksProvider),
                error: (e) => _OfflineBooks(e),
              ),
            ),
    );
  }
}

/// Audiobookshelf doesn't take the sign-in any more: says so, and signs in again.
class _SignInAgain extends ConsumerWidget {
  const _SignInAgain();
  @override
  Widget build(BuildContext context, WidgetRef ref) => ListTile(
    leading: const Icon(Icons.lock_outline_rounded),
    title: const Text('Sign in to Audiobookshelf again'),
    subtitle: const Text(absEnded),
    trailing: FilledButton(onPressed: () => showAbsSignIn(context, ref), child: const Text('Sign in')),
  );
}

/// Why the sign-in to Audiobookshelf has to be done again.
const absEnded = 'Audiobookshelf ended your sign-in. It does so once after its update to version 3, and when you '
    "change your password or don't use it for a month. Your books and your places in them are still there.";

/// No server (offline, or Audiobookshelf away): the books on this device.
class _OfflineBooks extends ConsumerWidget {
  const _OfflineBooks(this.why);
  final Object why;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final kept = ref.watch(bookDownloadsProvider).kept.values.toList();
    return ListView(
      children: [
        if (why is AbsSignedOut)
          const _SignInAgain()
        else ListTile(
          leading: const Icon(Icons.cloud_off_rounded),
          title: Text(kept.isEmpty ? '$why' : 'Audiobookshelf isn\'t answering: your downloaded books'),
        ),
        for (final k in kept)
          ListTile(
            leading: Cover(k.book.cover, size: 52, radius: 8, icon: Icons.headphones_rounded),
            title: Text(k.book.title),
            subtitle: Text(k.book.author),
            onTap: () => _listen(context, ref, k.book),
          ),
      ],
    );
  }
}

/// Home's Audiobooks row, beside the podcasts' New episodes: the books you're listening to first, then the rest;
/// its title opens every book. Not there without Audiobookshelf, or with nothing in it (like New episodes).
/// Audiobookshelf away: the books kept on this device, if any.
class AudiobooksShelf extends ConsumerWidget {
  const AudiobooksShelf({super.key});

  /// How many books the row shows before "See all".
  static const shown = 12;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(absAccountProvider) == null) return const SizedBox.shrink();
    final kept = ref.watch(bookDownloadsProvider).kept.values.map((k) => k.book).toList();
    final all = ref.watch(booksProvider);
    final List<Book> books;
    if (all.hasValue && !all.hasError) {
      final l = all.value!;
      final going = l.where((b) => b.started).toList()..sort((x, y) => y.progress.compareTo(x.progress));
      books = [...going, ...l.where((b) => !b.started && !b.finished), ...l.where((b) => b.finished)];
    } else if (all.hasError || ref.watch(offlineProvider)) {
      books = kept; // Audiobookshelf isn't answering: what's on this device
    } else {
      return const SizedBox.shrink(); // still loading
    }
    if (all.error is AbsSignedOut) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [books.isEmpty ? const SectionTitle('Audiobooks') : _shelf(context, books), const _SignInAgain()],
      );
    }
    if (books.isEmpty) return const SizedBox.shrink();
    return _shelf(context, books);
  }

  Widget _shelf(BuildContext context, List<Book> books) {
    return Shelf(
      title: 'Audiobooks',
      subtitle: books.first.started ? 'Continue listening' : null,
      onMore: () => context.push('/audiobooks'),
      textHeight: BookCard.textHeight(context),
      children: [for (final b in books.take(shown)) BookCard(b)],
    );
  }
}

/// A book in a row (a [Shelf], its height from [BookCard.textHeight]): its cover, how far you are, its title and
/// what's left.
class BookCard extends ConsumerWidget {
  const BookCard(this.b, {super.key});
  final Book b;

  /// What a card needs under its cover: the progress bar and a line each of title and time, measured in the
  /// typeface and text size in use (large text, or another font, needs more), for [Shelf.textHeight].
  static double textHeight(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final scaler = MediaQuery.textScalerOf(context);
    double line(TextStyle? style) {
      final tp = TextPainter(
        text: TextSpan(text: 'Ag', style: style),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      final h = tp.height;
      tp.dispose();
      return h;
    }

    return 6 + 3 + 6 + line(t.titleSmall) + line(t.bodySmall) + 2; // 2: rounding, so the last line is never cut
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      width: AppLook.of(context).cardWidth,
      child: Tappable(
        onTap: () => context.push('/audiobook/${b.id}'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // should the row still be short of room, the cover gives way rather than the words spilling out
            Flexible(
              child: AspectRatio(
                aspectRatio: 1,
                child: Cover(b.cover, size: double.infinity, radius: 14, icon: Icons.headphones_rounded),
              ),
            ),
            const SizedBox(height: 6),
            LinearProgressIndicator(value: b.progress, minHeight: 3, borderRadius: BorderRadius.circular(2)),
            const SizedBox(height: 6),
            Text(b.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.titleSmall),
            Text(
              b.finished
                  ? 'Finished'
                  : b.progress > 0
                  ? '${bookLength(b.duration * (1 - b.progress))} left'
                  : bookLength(b.duration),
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

/// A book: play or carry on, its chapters.
class AudiobookScreen extends ConsumerWidget {
  const AudiobookScreen({super.key, required this.id});
  final String id;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      appBar: AppBar(),
      body: AsyncView(
        ref.watch(bookProvider(id)),
        error: (e) {
          // offline: the copy kept on this device, if any
          final k = ref.watch(bookDownloadsProvider).kept[id];
          return k != null ? _BookPage(k.book) : Center(child: e is AbsSignedOut ? const _SignInAgain() : Text('$e'));
        },
        (Book b) => _BookPage(b),
        onRetry: () => ref.invalidate(bookProvider(id)),
      ),
    );
  }
}

class _BookPage extends ConsumerWidget {
  const _BookPage(this.b);
  final Book b;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final dl = ref.watch(bookDownloadsProvider);
    final kept = dl.kept.containsKey(b.id), going = dl.progress[b.id];
    final waits = going != null && ref.watch(booksWaitForWifiProvider);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
      children: [
        Center(child: Cover(b.cover, size: 220, radius: 16, icon: Icons.headphones_rounded)),
        const SizedBox(height: 16),
        Text(b.title, style: t.headlineSmall, textAlign: TextAlign.center),
        Text(
          [
            if (b.author.isNotEmpty) b.author,
            if (b.narrator.isNotEmpty) 'read by ${b.narrator}',
            bookLength(b.duration),
          ].join(' · '),
          style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 16),
        if (b.started) ...[
          LinearProgressIndicator(value: b.progress, borderRadius: BorderRadius.circular(2)),
          const SizedBox(height: 4),
          Text('${bookLength(b.duration - b.position)} left', style: t.bodySmall, textAlign: TextAlign.center),
          const SizedBox(height: 12),
        ],
        FilledButton.icon(
          icon: const Icon(Icons.play_arrow_rounded),
          label: Text(b.started ? 'Carry on' : (b.finished ? 'Listen again' : 'Listen')),
          onPressed: () => _listen(context, ref, b, at: b.finished ? 0 : null),
        ),
        const SizedBox(height: 8),
        // keep it on this device for listening offline
        if (!can.downloads)
          const SizedBox.shrink()
        else if (going != null)
          OutlinedButton.icon(
            icon: waits
                ? const Icon(Icons.wifi_rounded)
                : SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2, value: going > 0 ? going : null),
                  ),
            label: Text(waits ? 'Waiting for Wi-Fi · Stop' : 'Downloading ${(going * 100).round()}% · Stop'),
            onPressed: () => ref.read(bookDownloadsProvider.notifier).cancel(b.id),
          )
        else if (kept)
          OutlinedButton.icon(
            icon: const Icon(Icons.download_done_rounded),
            label: const Text('On this device · Remove'),
            onPressed: () => ref.read(bookDownloadsProvider.notifier).remove(b.id),
          )
        else
          OutlinedButton.icon(
            icon: const Icon(Icons.download_rounded),
            label: Text(dl.failed[b.id] != null ? 'Download again (it stopped)' : 'Download for offline'),
            onPressed: () {
              final a = ref.read(absAccountProvider);
              if (a != null) ref.read(bookDownloadsProvider.notifier).download(a, b);
            },
          ),
        if (b.description.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text(
            b.description.replaceAll(RegExp(r'<[^>]+>'), ''),
            maxLines: 6,
            overflow: TextOverflow.ellipsis,
            style: t.bodyMedium,
          ),
        ],
        if (b.chapters.isNotEmpty) ...[
          const SectionTitle('Chapters'),
          for (final c in b.chapters)
            ListTile(
              dense: true,
              leading: Icon(
                b.position >= c.end
                    ? Icons.check_rounded
                    : (b.position >= c.start ? Icons.graphic_eq_rounded : Icons.circle_outlined),
                size: 18,
                color: b.position >= c.start ? cs.primary : cs.onSurfaceVariant,
              ),
              title: Text(c.title),
              trailing: Text(bookLength(c.end - c.start), style: t.bodySmall),
              onTap: () => _listen(context, ref, b, at: c.start),
            ),
        ],
      ],
    );
  }
}

/// Settings › Audiobooks (and the Audiobooks page signed out): sign in to Audiobookshelf.
Future<void> showAbsSignIn(BuildContext context, WidgetRef ref) async {
  final was = ref.read(absAccountProvider); // signed in before: only the password again
  final addr = TextEditingController(text: was?.base), user = TextEditingController(text: was?.user);
  final pass = TextEditingController();
  String? problem;
  var busy = false;
  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, set) => AlertDialog(
        title: const Text('Audiobookshelf'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: addr,
              decoration: const InputDecoration(labelText: 'Address', hintText: 'https://audiobooks.your-server'),
            ),
            TextField(
              controller: user,
              decoration: const InputDecoration(labelText: 'Username'),
              autocorrect: false,
            ),
            TextField(
              controller: pass,
              decoration: const InputDecoration(labelText: 'Password'),
              obscureText: true,
            ),
            if (!SafeStore.keeps)
              const Padding(padding: EdgeInsets.only(top: 12), child: Text(SafeStore.notKept)),
            if (problem != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(problem!)),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: busy
                ? null
                : () async {
                    set(() => busy = true);
                    try {
                      final a = await absSignIn(addr.text, user.text.trim(), pass.text);
                      await ref.read(absAccountProvider.notifier).signIn(a);
                      if (ctx.mounted) Navigator.pop(ctx);
                    } catch (e) {
                      set(() {
                        busy = false;
                        problem = '$e';
                      });
                    }
                  },
            child: const Text('Sign in'),
          ),
        ],
      ),
    ),
  );
}
