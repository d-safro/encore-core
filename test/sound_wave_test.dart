// The desktop's full-screen player draws the song's sound as it plays: bars for the last few seconds, read
// from the app's own players (EncoreHost.sound.level). Where nothing measures the sound (the phone) there is
// no wave at all. Its backdrop is the cover as a smudge of colours, with no blur over the whole window.
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:encore_core/core/host.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/db.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:encore_core/playback/sound.dart';
import 'package:encore_core/ui/sound_wave.dart';
import 'package:encore_core/ui/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _NoDownloads extends DownloadsNotifier {
  @override
  DownloadsState build() => const DownloadsState();
}

/// A sound that says how loud it is: every reading is counted.
class _Measured extends NoDesktopSound {
  const _Measured();
  static int asked = 0;
  @override
  bool get measuresLevel => true;
  @override
  Future<(double, double)?> level() async {
    asked++;
    return (-3.0, -14.0);
  }
}

class _Host extends EncoreHost {
  const _Host();
  @override
  DesktopSound get sound => const _Measured();
}

Future<void> _pump(WidgetTester t, Widget child, {bool still = false}) async {
  t.view.physicalSize = const Size(1000, 800);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final container = ProviderContainer(
    overrides: [
      clientProvider.overrideWithValue(null),
      offlineProvider.overrideWithValue(false),
      downloadsProvider.overrideWith(_NoDownloads.new),
    ],
  );
  addTearDown(container.dispose);
  audioHandler = EncoreAudioHandler(container);
  await t.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: still),
              child: Center(child: SizedBox(width: 400, child: child)),
            ),
          ),
        ),
      ),
    ),
  );
  await t.pump();
  addTearDown(() async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 5));
  });
}

void _say({required bool playing}) =>
    audioHandler.playbackState.add(PlaybackState(processingState: AudioProcessingState.ready, playing: playing));

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath((await Directory.systemTemp.createTemp('sound_wave')).path);
    libraryDb = await LibraryDb.open();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    _Measured.asked = 0;
  });
  tearDown(() => encoreHost = const EncoreHost());

  group('a bar\'s height', () {
    test('is nothing at the floor and below, everything at the ceiling and above', () {
      expect(waveHeight(-60, floor: -42, ceiling: -6), 0);
      expect(waveHeight(-42, floor: -42, ceiling: -6), 0);
      expect(waveHeight(-6, floor: -42, ceiling: -6), 1);
      expect(waveHeight(0, floor: -42, ceiling: -6), 1);
    });
    test('grows with the loudness, and faster near the top (a beat stands out)', () {
      double h(double db) => waveHeight(db, floor: -42, ceiling: -6);
      expect(h(-30), lessThan(h(-20)));
      expect(h(-20), lessThan(h(-10)));
      expect(h(-10) - h(-20), greaterThan(h(-20) - h(-30)));
    });
  });

  group('the wave\'s memory', () {
    test('keeps one bar for each stretch of time: its highest peak, its mean loudness', () {
      final h = WaveHistory(slotMs: 50);
      h.add(100, -12, -30);
      h.add(120, -3, -10); // the same bar: the higher peak wins, the loudness is the mean
      final bar = h.bars(100, 1).single;
      expect(bar.$1, waveHeight(-3, floor: -36, ceiling: 0));
      expect(
        bar.$2,
        closeTo((waveHeight(-30, floor: -42, ceiling: -6) + waveHeight(-10, floor: -42, ceiling: -6)) / 2, 1e-9),
      );
    });
    test('gives the bars oldest first, ending with the one asked for', () {
      final h = WaveHistory(slotMs: 50);
      h.add(0, -30, -30);
      h.add(50, -20, -20);
      h.add(100, -10, -10);
      final bars = h.bars(100, 3);
      expect(bars, hasLength(3));
      expect(bars[0].$2, lessThan(bars[1].$2));
      expect(bars[1].$2, lessThan(bars[2].$2));
      expect(h.bars(50, 2).last, bars[1]);
    });
    test('a bar a reading missed repeats the one before it; a long gap is silence', () {
      final h = WaveHistory(slotMs: 50);
      h.add(0, -6, -12);
      final first = h.bars(0, 1).single;
      expect(h.bars(100, 1).single, first, reason: 'two bars later: still the last reading');
      expect(h.bars(200, 1).single, first, reason: 'four bars later');
      expect(h.bars(300, 1).single, (0.0, 0.0), reason: 'six bars later: nothing was heard');
      expect(h.bars(-200, 1).single, (0.0, 0.0), reason: 'before anything was measured');
    });
    test('forgets what has long left the picture', () {
      final h = WaveHistory(slotMs: 50, keepSlots: 100);
      for (var ms = 0; ms < 60000; ms += 50) {
        h.add(ms, -6, -12);
      }
      expect(h.bars(0, 1).single, (0.0, 0.0));
      expect(h.bars(59950, 1).single.$1, greaterThan(0));
    });
  });

  group('the sound wave', () {
    testWidgets('takes no room where nothing measures the sound (the phone)', (t) async {
      await _pump(t, const SoundWave());
      _say(playing: true);
      await t.pump(const Duration(milliseconds: 500));
      expect(t.getSize(find.byType(SoundWave)).height, 0);
      expect(find.descendant(of: find.byType(SoundWave), matching: find.byType(CustomPaint)), findsNothing);
    });

    testWidgets('while a song plays it keeps asking how loud it is; paused, it stands still', (t) async {
      encoreHost = const _Host();
      await _pump(t, const SoundWave(height: 64));
      expect(t.getSize(find.byType(SoundWave)), const Size(400, 64));
      await t.pump(const Duration(milliseconds: 500));
      expect(_Measured.asked, 0, reason: 'nothing plays yet');

      _say(playing: true);
      await t.pump();
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(_Measured.asked, greaterThan(15), reason: 'about thirty readings a second');

      _say(playing: false);
      await t.pump();
      final then = _Measured.asked;
      await t.pump(const Duration(seconds: 2));
      expect(_Measured.asked, then);
    });

    testWidgets('with animations off it still draws, a reading at a time', (t) async {
      encoreHost = const _Host();
      await _pump(t, const SoundWave(), still: true);
      _say(playing: true);
      await t.pump();
      for (var i = 0; i < 4; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(_Measured.asked, greaterThan(5));
      expect(t.takeException(), isNull);
    });
  });

  group('the cover as a smudge of colours', () {
    late File picture;
    setUpAll(() async {
      // a real picture: 64 dots square
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 64, 64), Paint()..color = const Color(0xFF3366CC));
      final image = await recorder.endRecording().toImage(64, 64);
      final ByteData? png = await image.toByteData(format: ui.ImageByteFormat.png);
      picture = File('${(await Directory.systemTemp.createTemp('smudge')).path}/cover.png')
        ..writeAsBytesSync(png!.buffer.asUint8List());
    });

    testWidgets('is read a few dots wide and smoothed as it is stretched', (t) async {
      await _pump(t, SizedBox(height: 300, child: Cover('file:${picture.path}', size: double.infinity, smudge: true)));
      final image = t.widget<Image>(find.byType(Image));
      expect((image.image as ResizeImage).width, smudgeDots);
      expect(image.filterQuality, FilterQuality.high);
    });

    testWidgets('a cover that is not a smudge is read as big as it is shown', (t) async {
      await _pump(t, Cover('file:${picture.path}', size: 120));
      final image = t.widget<Image>(find.byType(Image));
      expect((image.image as ResizeImage).width, 120);
      expect(image.filterQuality, FilterQuality.medium);
    });

    testWidgets('the soft backdrop has no blur; the usual one keeps it', (t) async {
      await _pump(t, SizedBox(height: 300, child: ArtBackdrop(cover: 'file:${picture.path}', soft: true)));
      expect(find.byType(ImageFiltered), findsNothing);
      expect(t.widget<Cover>(find.byType(Cover)).smudge, isTrue);

      await _pump(t, SizedBox(height: 300, child: ArtBackdrop(cover: 'file:${picture.path}')));
      expect(find.byType(ImageFiltered), findsOneWidget);
      expect(t.widget<Cover>(find.byType(Cover)).smudge, isFalse);
    });
  });
}
