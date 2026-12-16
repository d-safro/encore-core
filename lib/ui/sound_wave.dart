import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/scheduler.dart' show Ticker;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../core/host.dart';
import 'state.dart';

// The full-screen player's sound wave on the desktop: how loud the song is, as it plays. The desktop's
// players measure their own sound (EncoreHost.sound.level); this draws the last few seconds of it as bars
// that run from right to left, the newest at the right. On the phone nothing measures, and nothing is drawn.

/// How tall a bar is (0..1) for a loudness in dB below full scale: nothing at [floor] and below, full height
/// at [ceiling]. Curved, so a beat stands well clear of what's around it.
double waveHeight(double db, {required double floor, required double ceiling}) {
  final v = ((db - floor) / (ceiling - floor)).clamp(0.0, 1.0);
  return math.pow(v, 1.5).toDouble();
}

/// The wave's memory: readings as they arrive, kept as one bar for each [slotMs] of playing time.
class WaveHistory {
  WaveHistory({this.slotMs = 50, this.keepSlots = 600});
  final int slotMs, keepSlots;
  final _peak = <int, double>{}, _sum = <int, double>{};
  final _count = <int, int>{};

  /// A reading (dB) taken at [ms] of playing time: the bar keeps its highest peak and its mean loudness.
  void add(int ms, double peakDb, double rmsDb) {
    final slot = ms ~/ slotMs;
    final peak = waveHeight(peakDb, floor: -36, ceiling: 0);
    final rms = waveHeight(rmsDb, floor: -42, ceiling: -6);
    _peak[slot] = math.max(_peak[slot] ?? 0, peak);
    _sum[slot] = (_sum[slot] ?? 0) + rms;
    _count[slot] = (_count[slot] ?? 0) + 1;
    if (_peak.length > keepSlots + 50) {
      for (final old in _peak.keys.where((k) => k < slot - keepSlots).toList()) {
        _peak.remove(old);
        _sum.remove(old);
        _count.remove(old);
      }
    }
  }

  /// The [count] bars that end with the one at [ms], oldest first: (peak, loudness), each 0..1. A bar no
  /// reading reached repeats the one before it (a reading that came a moment late), for up to four bars;
  /// after that it's silence.
  List<(double, double)> bars(int ms, int count) {
    final last = ms ~/ slotMs;
    final out = <(double, double)>[];
    var carry = (0.0, 0.0);
    var gap = 99;
    for (var slot = last - count + 1 - 4; slot <= last; slot++) {
      final n = _count[slot];
      if (n != null) {
        carry = (_peak[slot]!, _sum[slot]! / n);
        gap = 0;
      } else if (++gap > 4) {
        carry = (0.0, 0.0);
      }
      if (slot > last - count) out.add(carry);
    }
    return out;
  }

  void clear() {
    _peak.clear();
    _sum.clear();
    _count.clear();
  }
}

/// The sound wave of what's playing. Takes no room when this app can't measure its sound.
class SoundWave extends ConsumerStatefulWidget {
  const SoundWave({super.key, this.height = 64});
  final double height;

  /// How far behind the measuring the drawing runs: the sound is measured on its way to the speakers, a
  /// little before it's heard.
  static const delayMs = 160;

  @override
  ConsumerState<SoundWave> createState() => _SoundWaveState();
}

class _SoundWaveState extends ConsumerState<SoundWave> with SingleTickerProviderStateMixin {
  final _history = WaveHistory();
  // playing time, counted frame by frame: it stops while the song is paused, and the wave stands still
  late final Ticker _ticker = createTicker(_onFrame);
  Duration _lastFrame = Duration.zero;
  int _playedUs = 0;
  final _frame = ValueNotifier(0); // redraws: every frame, or (with animations off) when a reading arrives
  Timer? _poll;
  bool _asking = false, _running = false, _smooth = true;

  int get _playedMs => _playedUs ~/ 1000;

  void _onFrame(Duration elapsed) {
    _playedUs += (elapsed - _lastFrame).inMicroseconds;
    _lastFrame = elapsed;
    if (_smooth) _frame.value++; // a frame at a time, so the bars glide
  }

  void _run(bool playing) {
    if (playing == _running) return;
    _running = playing;
    _poll?.cancel();
    _poll = null;
    if (_ticker.isActive) _ticker.stop();
    if (!playing) return;
    _lastFrame = Duration.zero;
    _ticker.start();
    _poll = Timer.periodic(const Duration(milliseconds: 33), (_) => _ask());
  }

  Future<void> _ask() async {
    if (_asking) return;
    _asking = true;
    try {
      final l = await encoreHost.sound.level();
      if (!mounted || l == null) return;
      _history.add(_playedMs, l.$1, l.$2);
      if (!_smooth) _frame.value++;
    } catch (_) {
      // no reading this time
    } finally {
      _asking = false;
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _ticker.dispose();
    _frame.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!encoreHost.sound.measuresLevel) return const SizedBox.shrink();
    final playing = ref.watch(playbackStateProvider.select((s) => s.value?.playing ?? false));
    _smooth = !MediaQuery.disableAnimationsOf(context);
    _run(playing);
    final cs = Theme.of(context).colorScheme;
    return ExcludeSemantics(
      // a picture of the sound: nothing a screen reader can say
      child: RepaintBoundary(
        child: SizedBox(
          height: widget.height,
          width: double.infinity,
          child: CustomPaint(
            painter: _WavePainter(
              history: _history,
              now: () => _playedMs - SoundWave.delayMs,
              color: cs.primary,
              resting: cs.onSurfaceVariant,
              playing: playing,
              repaint: _frame,
            ),
          ),
        ),
      ),
    );
  }
}

class _WavePainter extends CustomPainter {
  _WavePainter({
    required this.history,
    required this.now,
    required this.color,
    required this.resting,
    required this.playing,
    super.repaint,
  });
  final WaveHistory history;
  final int Function() now;
  final Color color, resting;
  final bool playing;

  static const _pitch = 5.0, _bar = 3.0;

  @override
  void paint(Canvas canvas, Size size) {
    final ms = now();
    final count = (size.width / _pitch).ceil() + 1;
    final bars = history.bars(ms, count);
    // how far into the newest bar's time we are: everything has moved that much of a step to the left
    final into = (ms % history.slotMs) / history.slotMs;
    final mid = size.height / 2;
    final paint = Paint();
    final ink = playing ? color : resting;
    for (var i = 0; i < count; i++) {
      final fromRight = count - 1 - i;
      final x = size.width - (fromRight + into) * _pitch - _bar;
      if (x + _bar < 0) continue;
      final (peak, rms) = bars[i];
      // older bars fade out towards the left edge, and the newest one fades in
      final age = (fromRight + into) / count;
      final fade = (1 - age).clamp(0.0, 1.0) * (fromRight == 0 ? into : 1.0);
      void bar(double v, double alpha) {
        final h = math.max(2.0, v * size.height);
        paint.color = ink.withValues(alpha: alpha * fade);
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(x, mid - h / 2, _bar, h), const Radius.circular(_bar / 2)),
          paint,
        );
      }

      if (peak > rms) bar(peak, 0.28);
      bar(rms, playing ? 0.95 : 0.5);
    }
  }

  @override
  bool shouldRepaint(_WavePainter old) =>
      old.color != color || old.resting != resting || old.playing != playing || old.history != history;
}
