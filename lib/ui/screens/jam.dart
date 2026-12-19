import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr/qr.dart';
import 'package:share_plus/share_plus.dart';

import '../../data/jam.dart';
import '../../data/library.dart';
import '../../data/models.dart' show formatDuration;
import '../actions.dart';
import '../sheets.dart';

/// Start / show / end a Jam: friends scan the code or open the link to add songs to the queue, and (your choice)
/// hear the music on their own devices in time with you.
Future<void> showJamSheet(BuildContext context) => showAppSheet(
  useRootNavigator: true,
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (_) => const _JamSheet(),
);

class _JamSheet extends ConsumerWidget {
  const _JamSheet();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jam = ref.watch(jamProvider);
    final online = ref.watch(repoProvider).online;
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.groups_rounded, color: cs.primary),
                const SizedBox(width: 10),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Ensemble', style: t.headlineSmall?.copyWith(fontWeight: FontWeight.w700)),
                    Text('Listen together', style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
                  ],
                ),
                const Spacer(),
                if (jam.active)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.person_rounded, size: 16, color: cs.onSurfaceVariant),
                      const SizedBox(width: 6),
                      Text(
                        jam.guests == 1 ? '1 guest' : '${jam.guests} guests',
                        style: t.labelLarge?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (!jam.active) ...[
              Text(
                'Friends open a link (or scan a code), search your library and add songs to what\'s playing. '
                'They can also reorder, remove and skip. Songs you don\'t have download first.',
                style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              _ListenSwitch(jam),
              if (jam.error != null) ...[
                const SizedBox(height: 12),
                Text(jam.error!, style: t.bodyMedium?.copyWith(color: cs.error)),
              ],
              const SizedBox(height: 20),
              FilledButton.icon(
                icon: jam.busy
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.play_arrow_rounded),
                label: const Text('Start an Ensemble'),
                onPressed: !online || jam.busy ? null : () => ref.read(jamProvider.notifier).start(),
              ),
              if (!online)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('Needs your server', style: t.bodySmall, textAlign: TextAlign.center),
                ),
            ] else ...[
              Text(
                jam.shared
                    ? 'Anyone with this link can listen along, add songs, reorder, remove and skip until you end '
                          'the Ensemble.'
                    : 'Anyone with this link can add songs, reorder, remove and skip until you end the Ensemble.',
                style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              _ListenSwitch(jam),
              if (jam.people.isNotEmpty) _People(jam.people),
              const SizedBox(height: 20),
              Center(
                child: Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(20)),
                  child: SizedBox(width: 220, height: 220, child: QrView(jam.url!)),
                ),
              ),
              const SizedBox(height: 16),
              SelectableText(
                jam.url!,
                textAlign: TextAlign.center,
                style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      icon: const Icon(Icons.share_rounded),
                      label: const Text('Share link'),
                      onPressed: () => SharePlus.instance.share(
                        ShareParams(text: 'Join my Ensemble and add songs to what we listen to: ${jam.url}', subject: 'Ensemble'),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filledTonal(
                    tooltip: 'Copy link',
                    icon: const Icon(Icons.copy_rounded),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: jam.url!));
                      toast(context, 'Link copied');
                    },
                  ),
                ],
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.stop_rounded),
                label: const Text('End the Ensemble'),
                onPressed: () async {
                  if (await confirm(context, 'End the Ensemble?', 'The link stops working for everyone.', ok: 'End')) {
                    await ref.read(jamProvider.notifier).end();
                  }
                },
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// "Friends can listen on their own devices": your choice, before and during an Ensemble.
class _ListenSwitch extends ConsumerWidget {
  const _ListenSwitch(this.jam);
  final JamState jam;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // (an Ensemble on a server from before this: the choice is kept, and can't take effect there)
    final cant = jam.active && !jam.canListen;
    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('Friends can listen on their own devices'),
      subtitle: Text(
        cant
            ? 'Your server needs Conductor 1.14 or newer for this'
            : jam.listen
            ? 'They hear the music in time with you, wherever they are. Songs change without a crossfade meanwhile.'
            : 'They add to the queue; the music plays here only',
      ),
      value: jam.listen && !cant,
      onChanged: cant ? null : (v) => ref.read(jamProvider.notifier).setListen(v),
    );
  }
}

/// What a friend's line says: whether they listen, and how close to you they are.
String jamPersonStatus(JamPerson p, {required int serverNow, required String? playingId}) {
  if (!p.listening) return 'Not listening';
  final at = formatDuration(p.positionAt(serverNow) ~/ 1000);
  if (playingId != null && playingId.isNotEmpty && p.songId != playingId) return 'On another song';
  return switch (p.state) {
    'buffering' => 'Buffering · $at',
    'paused' => 'Paused · $at',
    _ => p.inSync ? 'In sync · $at' : 'Catching up · $at',
  };
}

/// Who is here, and where each friend who listens is in the song (moving on by itself between their words).
class _People extends ConsumerStatefulWidget {
  const _People(this.people);
  final List<JamPerson> people;
  @override
  ConsumerState<_People> createState() => _PeopleState();
}

class _PeopleState extends ConsumerState<_People> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.people.any((p) => p.state == 'playing')) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final jam = ref.read(jamProvider.notifier);
    final now = jam.clock.now();
    final playing = jam.playingId;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 4),
          child: Text('Here now', style: t.labelLarge?.copyWith(color: cs.onSurfaceVariant)),
        ),
        for (final p in widget.people)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              children: [
                Icon(
                  p.listening ? Icons.headphones_rounded : Icons.person_outline_rounded,
                  size: 18,
                  color: p.inSync ? cs.primary : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 10),
                Expanded(child: Text(p.name, style: t.bodyLarge, maxLines: 1, overflow: TextOverflow.ellipsis)),
                const SizedBox(width: 10),
                Text(
                  jamPersonStatus(p, serverNow: now, playingId: playing),
                  style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// A QR code for [data], drawn directly (black on the white card around it).
class QrView extends StatelessWidget {
  const QrView(this.data, {super.key});
  final String data;
  @override
  Widget build(BuildContext context) {
    final img = QrImage(QrCode(payload: QrPayload.fromString(data), errorCorrectLevel: QrErrorCorrectLevel.medium));
    return CustomPaint(painter: _QrPainter(img), size: Size.infinite);
  }
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.img);
  final QrImage img;
  @override
  void paint(Canvas canvas, Size size) {
    final n = img.moduleCount;
    final cell = size.shortestSide / n;
    final paint = Paint()
      ..color = const Color(0xFF000000)
      ..isAntiAlias = false;
    for (var r = 0; r < n; r++) {
      for (var c = 0; c < n; c++) {
        if (img.isDark(r, c)) canvas.drawRect(Rect.fromLTWH(c * cell, r * cell, cell + 0.5, cell + 0.5), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter old) => old.img != img;
}
