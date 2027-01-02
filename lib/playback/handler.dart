import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';

import 'automix.dart';
import 'autoplay.dart';
import 'cast.dart';
import 'dj.dart';
import 'episode_places.dart';
import 'upnp.dart';
import 'skip.dart';
import 'sound.dart';
import 'fetching.dart';
import 'levelling.dart';
import 'not_for_me.dart';
import 'transitions.dart';
import 'private_session.dart';
import '../core/anonymous.dart';
import '../core/platform.dart';
import '../core/settings.dart';
import '../data/account.dart';
import '../data/ai.dart';
import '../data/audiobooks.dart';
import '../data/book_downloads.dart';
import '../data/library.dart';
import '../data/local_files.dart';
import '../data/models.dart';
import '../data/saved_covers.dart';
import '../data/search_text.dart' show fold;
import '../data/subsonic.dart';

/// Extra state the UI shows next to the standard playback state.
class PlayerExtras {
  final DateTime? sleepAt; // pause at this time
  final bool sleepAfterTrack;
  final double speed;
  const PlayerExtras({this.sleepAt, this.sleepAfterTrack = false, this.speed = 1.0});
}

/// Off, normal shuffle, or smart shuffle (shuffle plus songs that fit, about one every three songs).
enum ShuffleKind { off, on, smart }

/// Where the queue came from, so a smart-shuffle pick can be saved into it.
class PlayContext {
  const PlayContext(this.kind, {this.id = '', this.name = ''});
  const PlayContext.playlist(String id, String name) : this('playlist', id: id, name: name);
  const PlayContext.album(String id, String name) : this('album', id: id, name: name);
  const PlayContext.liked() : this('starred', name: 'Liked songs');

  final String kind; // playlist, album, starred
  final String id, name;
  String get key => '$kind:$id';

  Map<String, dynamic> toJson() => {'kind': kind, 'id': id, 'name': name};
  static PlayContext? fromJson(Object? j) =>
      j is Map ? PlayContext('${j['kind'] ?? ''}', id: '${j['id'] ?? ''}', name: '${j['name'] ?? ''}') : null;
}

/// The one playback engine: a just_audio player behind audio_service, so playback keeps going in the
/// background with the media notification, lock-screen and Bluetooth controls and Android Auto. On the
/// desktop the player is mpv and audio_service speaks MPRIS (Plasma's media controls, media keys).
class EncoreAudioHandler extends BaseAudioHandler with QueueHandler, SeekHandler {
  EncoreAudioHandler(this.container) {
    _init();
  }

  final ProviderContainer container;
  final equalizer = AndroidEqualizer();
  final loudness = AndroidLoudnessEnhancer();
  late final AudioPlayer player = _hostSound
      ? AudioPlayer() // the equalizer and loudness are mpv filters there (desktop_audio.dart)
      : AudioPlayer(audioPipeline: AudioPipeline(androidAudioEffects: [equalizer, loudness]));

  /// The equalizer, extra loudness and skip silence are the app's own (EncoreHost.sound), not Android's audio
  /// effects: mpv's filters on the desktop. A browser has neither, and its player fails when asked for
  /// Android's, so it goes the same way with whatever sound its host brings.
  static final bool _hostSound = isDesktop || isWeb;

  final List<Song> _songs = []; // same order as the player's sequence
  List<Song> get songs => List.unmodifiable(_songs);
  final extras = StreamController<PlayerExtras>.broadcast();
  PlayerExtras _extras = const PlayerExtras();
  PlayerExtras get currentExtras => _extras;

  Timer? _sleepTimer, _saveTimer, _periodicSave;
  String? _lastSongId;
  String? _scrobbledNow, _submitted;
  Duration _listened = Duration.zero;
  DateTime? _lastTick;
  Song? radioSeed; // set while a song radio is playing: the queue keeps growing with songs like it

  // ── Autoplay (see autoplay.dart): when what you chose runs out, songs like it keep coming ──
  final Set<String> _autoplay = {}; // queue songs autoplay added (not what you chose)
  bool isAutoplay(String id) => _autoplay.contains(id);

  // ── Next in queue: the songs you put in the queue yourself (Play next, Add to queue), like Spotify's ──
  // They wait right after the playing song, ahead of the rest of the album or playlist, in the order you
  // added them (Play next puts one at the top of them). One leaves this list when it starts playing.
  final Set<String> _queued = {};
  bool isQueued(String id) => _queued.contains(id);

  /// Where the songs you added stop: the place after the last of them (right after the playing song when
  /// there are none). Add to queue puts songs here.
  int get _queuedEnd => _queuedEndAfter(_at ?? -1);

  int _queuedEndAfter(int at) {
    var k = at + 1;
    while (k < _songs.length && _queued.contains(_songs[k].id)) {
      k++;
    }
    return k;
  }
  Song? autoplaySeed; // the song the latest autoplay songs are like, for "Songs like …"
  bool _autoFilling = false;
  int _queueGen = 0; // goes up when a new queue replaces the old one (a slow fetch for the old one is dropped)
  final Set<String> _autoUsed = {}; // suggested already this session
  final List<Song> _history = []; // the last songs played, oldest first
  final List<Song> _queueHistory = []; // the songs played since this queue started (autoplay follows these)
  Song? _nowSong; // the song playing (for skip counting when it changes)
  DateTime? _userMoveAt; // when you last skipped (next, previous, a queue tap)
  bool _movedForward = false;
  int _nowGen = 0;
  String? _playCounted;
  SkipStats? _skipStats;
  SkipStats get _skips =>
      _skipStats ??= SkipStats.fromJson(_tryJson(prefs.getString('skipStats')));
  (DateTime, List<Song>)? _favCache, _freqCache;

  // ── Shuffle (done by reordering the queue, so the queue always shows the real play order) ──
  ShuffleKind _shuffleKind = ShuffleKind.off;
  ShuffleKind get shuffleKind => _shuffleKind;
  List<Song>? _original; // the order to go back to when shuffle is switched off
  final Set<String> _suggested = {}; // songs smart shuffle added
  final Set<String> _usedPicks = {}; // picked already this session (not suggested twice)
  final List<Song> _pickPool = []; // fetched picks not placed yet
  PlayContext? playContext;
  String? playSource; // which page's songs are playing (album:<id>, playlist:<id>, …), for its play button
  bool _rearranging = false, _filling = false, _smartNoticeShown = false;
  InternetRadio? radioStation; // set while an internet radio station plays
  Timer? _reportTimer;
  DateTime? _podSavedAt; // last time a podcast position was saved
  String? _podDone; // the episode last marked played
  String? _podActive; // the episode (or book) actually played this session (a restored queue mustn't overwrite newer progress)
  DateTime? _podSince; // when it began to be played
  String? _placeKnown; // the one whose newest place is the one here (see _knowPlace)
  bool _reportsWork = true; // the server understands playback reports
  String? _reportedId, _reportedState;
  bool isSuggested(String id) => _suggested.contains(id);

  static Object? _tryJson(String? raw) {
    try {
      return raw == null ? null : jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  Settings get _settings => container.read(settingsProvider);

  /// A private session or anonymous mode is on: nothing is scrobbled, reported or learned from (see
  /// private_session.dart and core/anonymous.dart).
  bool get _private => anonymous || container.read(privateSessionProvider.notifier).on;

  Future<void> _init() async {
    if (!isDesktop) {
      // Android's audio focus (calls and other apps pause the music); the desktop has no such thing
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
    }

    player.playbackEventStream.listen(_broadcast);
    // a song that can't be played (server gone, file missing): skip it instead of stopping. Every platform says
    // so here (just_audio passes no errors on through the events)
    player.errorStream.listen((_) {
      if (_loading || _held) return; // _load tries the next song itself
      _skipToPlayable();
    });
    // the downloader asks before deleting a file the queue may be playing from
    DownloadsNotifier.fileInUse = (id) => _onPhone.contains(id) && _songs.any((s) => s.id == id);
    player.currentIndexStream.listen(_onIndex);
    player.processingStateStream.listen((st) {
      if (st == ProcessingState.loading || st == ProcessingState.buffering) {
        _waitsSince ??= clock.now();
      } else {
        final since = _waitsSince;
        _waited = since == null ? Duration.zero : clock.now().difference(since);
        _waitsSince = null;
      }
      final s = currentSong;
      if (st == ProcessingState.ready && s != null && !_onPhone.contains(s.id) && player.playing) {
        serverTrouble.value = null; // streaming works again
      }
    });
    player.sequenceStream.listen((_) => _onIndex(player.currentIndex)); // same index, different song
    // (said in the middle of the player's own event, when it can't be told anything: acted on right after it)
    player.positionDiscontinuityStream.listen((d) => scheduleMicrotask(() => _onAgain(d)));
    player.positionStream.listen(_onPosition);
    player.icyMetadataStream.listen((m) {
      // stations that send song titles: show "Artist - Song" under the station's name
      final t = m?.info?.title?.trim() ?? '';
      final item = mediaItem.value;
      if (radioStation != null && t.isNotEmpty && item != null && item.id.startsWith('radio-')) {
        mediaItem.add(item.copyWith(artist: t));
      }
    });
    player.playingStream.distinct().listen((playing) {
      if (playing) _asleep = false;
      if (!playing) {
        _pausedAt = clock.now();
      } else if (_pausedAt != null && clock.now().difference(_pausedAt!) > const Duration(minutes: 1)) {
        _unknowPlace(); // you may have gone on with it on another device
      }
      // a song you don't have that's still on its way: nothing plays until it's there (only silence would)
      if (playing && _waitingFor != null && currentSong?.id == _waitingFor) {
        player.pause();
        return;
      }
      // paused mid-blend, or with the blend's player still going: the rest plays plainly, never two at once
      if (!playing && (_fadeFrom != null || (_fadePlayer?.playing ?? false))) _cancelFade();
      // paused any way (a call, headphones out, the sleep timer, not only the pause button): the DJ stops too,
      // its player ignores audio focus
      if (!playing) _stopDj();
      final c = _cast;
      if (c != null && c.isOpen) {
        _castCommandAt = DateTime.now();
        // (while it's loading a song, Play would be for the one before; that song then starts if it's to play)
        if (!playing) {
          c.pause();
        } else if (!_castLoading) {
          _castState == 'IDLE' ? _castCurrent() : c.play(); // (idle: the song was over, or stopped, there)
        }
      }
      _periodicSave?.cancel();
      _periodicSave = playing
          ? Timer.periodic(const Duration(seconds: 30), (_) {
              _saveQueue();
              _reportSoon(); // keeps the server's position honest
            })
          : null;
      if (!playing) {
        _scheduleSave(); // remember where it was paused
        _savePodcast();
      }
      _reportSoon();
    });
    player.processingStateStream.listen((s) {
      if (s == ProcessingState.completed) _extras.sleepAfterTrack ? _sleepNow() : _continueAfterEnd();
      if (s == ProcessingState.completed || s == ProcessingState.idle) _reportSoon();
    });
    container.listen(settingsProvider, (prev, next) => _applySettings(prev, next), fireImmediately: true);
    // the skip buttons' amounts (their labels) or which songs get them: the notification's buttons change
    container.listen(settingsProvider.select((s) => (s.skipBack, s.skipForward, s.skipButtons)), (_, _) => _rebroadcast());
    // going offline, or a song finishing its download: queued copies switch to the phone's file
    container.listen(privateSessionProvider, (_, _) => _reportSoon()); // clears "now playing" when it starts
    container.listen(offlineProvider, (prev, next) {
      if (next == true) useDownloadedFiles();
    });
    container.listen(downloadsProvider.select((d) => d.files.length), (prev, next) {
      if (next > (prev ?? 0)) useDownloadedFiles();
    });
    // an audiobook's files are at a new address on Audiobookshelf (it may have been left for music meanwhile)
    onBookAddresses = () async {
      if (_songs.any((s) => isAudiobookId(s.id))) await refreshStreams();
    };
    // a USB cable to the server's computer plugged in or out: queued songs stream the new way
    container.listen(clientProvider.select((c) => c?.base), (prev, next) {
      if (prev != null && next != null && prev != next) refreshStreams();
    });
    // whether the server plays songs you don't have at once, known before the first one is played: else that one
    // is held (paused) until the server's first answer says so
    container.listen(clientProvider.select((c) => c?.base), (_, next) {
      if (next != null && _settings.autoGetSongs) fetcher.loadRules();
    }, fireImmediately: true);
    await _restoreQueue();
  }

  // ── Settings that act on the player ──
  Future<void> _applySettings(Settings? prev, Settings s) async {
    if (prev != null && prev.autoGetSongs && !s.autoGetSongs) {
      fetcher.reset(); // back to asking first; what the server is already getting carries on there
      _silent.clear();
      _stopWaiting();
    }
    if (prev != null && prev.autoplay != s.autoplay) s.autoplay ? _keepGoing() : await _dropAutoplay();
    if (_hostSound) {
      if (prev == null) await _quiet(restoreDesktopSound);
      if (prev?.skipSilence != s.skipSilence || prev?.eqEnabled != s.eqEnabled || prev?.eqGains != s.eqGains) {
        await _quiet(() => applyDesktopSound(s));
      }
      if (prev?.speed != s.speed) await _quiet(() => setSpeed(s.speed));
      if (prev?.pitch != s.pitch) await _quiet(() => player.setPitch(s.pitch));
      if (prev?.replayGain != s.replayGain || prev?.replayGainPreamp != s.replayGainPreamp) _applyReplayGain();
      return;
    }
    if (prev?.skipSilence != s.skipSilence) await _quiet(() => player.setSkipSilenceEnabled(s.skipSilence));
    if (prev?.speed != s.speed) await _quiet(() => setSpeed(s.speed));
    if (prev?.pitch != s.pitch) await _quiet(() => player.setPitch(s.pitch));
    if (prev?.eqEnabled != s.eqEnabled) await _quiet(() => equalizer.setEnabled(s.eqEnabled));
    if (prev?.eqGains != s.eqGains && s.eqGains.isNotEmpty) {
      try {
        final params = await equalizer.parameters;
        for (var i = 0; i < params.bands.length && i < s.eqGains.length; i++) {
          await params.bands[i].setGain(s.eqGains[i].clamp(params.minDecibels, params.maxDecibels));
        }
      } catch (_) {}
    }
    if (prev?.replayGain != s.replayGain || prev?.replayGainPreamp != s.replayGainPreamp) _applyReplayGain();
  }

  Future<void> _quiet(Future<void> Function() f) async {
    try {
      await f();
    } catch (_) {} // audio effects can fail before the first song is loaded; they're set again later
  }

  /// Extra loudness above full volume: Android's loudness enhancer, or a gain filter in mpv. 0 switches it off.
  void _boost(double db) {
    if (_hostSound) {
      _quiet(() => setDesktopBoost(db));
    } else if (db <= 0) {
      _quiet(() => loudness.setEnabled(false));
    } else {
      _quiet(() => loudness.setTargetGain(db));
      _quiet(() => loudness.setEnabled(true));
    }
  }

  /// Volume from ReplayGain (the file's tags, or what the server measured: levelling.dart). Quieter-than-reference
  /// songs use the player volume; louder needs the loudness enhancer (Android can't amplify through volume alone).
  void _applyReplayGain() {
    final i = player.currentIndex;
    final db = i == null ? null : replayGainDb(_songs, i, _settings.replayGain, _settings.replayGainPreamp);
    if (db == null) {
      _setMainVolume(1);
      _boost(0);
    } else if (db <= 0) {
      _boost(0);
      _setMainVolume(dbToVolume(db));
    } else {
      _setMainVolume(1);
      _boost(db);
    }
  }

  /// The ReplayGain volume of the playing song; during a crossfade the player plays a falling share of it.
  double _mainVolume = 1, _fadeShare = 1;
  void _setMainVolume(double v) {
    _mainVolume = v;
    // casting: the phone plays along silently; the DJ talking: the music dips under the voice
    _quiet(() => player.setVolume(_cast != null ? 0 : v * _fadeShare * _duck));
  }

  // ── The DJ (dj.dart): a line before every few songs, spoken over the start of the song ──
  AudioPlayer? _djPlayer;
  double _duck = 1;
  int _sinceDj = 0; // songs played through since the DJ last spoke
  String? _djFor; // the song the line being fetched / ready is for
  DjLine? _djLine;
  bool _djAsking = false;
  Timer? _duckTimer;

  void _djTick(int i, Duration left) {
    final c = container.read(clientProvider);
    if (!_settings.dj || c == null || _cast != null || container.read(offlineProvider) || i + 1 >= _songs.length) return;
    if (left > const Duration(seconds: 50) || _djAsking || _sinceDj + 1 < _settings.djEvery) return;
    final a = _songs[i], b = _songs[i + 1];
    if (_djFor == b.id || isPodcastId(a.id) || isPodcastId(b.id) || b.isLookup || isLocalFileId(b.id)) return;
    _djFor = b.id;
    _djLine = null;
    _djAsking = true;
    c.djLine(prev: a.id, next: b.id, lang: djLanguage(_settings.djLanguage)).then((l) {
      if (_djFor == b.id) _djLine = l;
    }).catchError((_) {}).whenComplete(() => _djAsking = false);
  }

  void _setDuck(double to, {Duration over = Duration.zero}) {
    _duckTimer?.cancel();
    if (over == Duration.zero) {
      _duck = to;
      _setMainVolume(_mainVolume);
      return;
    }
    final from = _duck, start = DateTime.now();
    _duckTimer = Timer.periodic(const Duration(milliseconds: 60), (t) {
      final x = (DateTime.now().difference(start).inMilliseconds / over.inMilliseconds).clamp(0.0, 1.0);
      _duck = from + (to - from) * x;
      _setMainVolume(_mainVolume);
      if (x >= 1) t.cancel();
    });
  }

  Future<void> _speak(DjLine l) async {
    final c = container.read(clientProvider);
    if (c == null) return;
    final p = _djPlayer ??= AudioPlayer(handleInterruptions: false, handleAudioSessionActivation: false);
    try {
      await p.setUrl(c.djAudioUrl(l.id).toString());
      _sinceDj = 0;
      _setDuck(0.3, over: const Duration(milliseconds: 400));
      await p.play(); // ends when the line has been said (or it's stopped)
    } catch (_) {
    } finally {
      _setDuck(1, over: const Duration(milliseconds: 1200));
    }
  }

  void _stopDj() {
    _quiet(() async => _djPlayer?.stop());
    if (_duck != 1) _setDuck(1);
  }

  /// The ReplayGain volume for a song (only the quieter-than-reference part; for the crossfade player).
  double _rgVolume(int i) {
    final db = replayGainDb(_songs, i, _settings.replayGain, _settings.replayGainPreamp);
    return db == null || db > 0 ? 1 : dbToVolume(db);
  }

  // ── Crossfade ──
  // Near the end of a song the next one starts on a second player and the two cross over. When the main
  // player reaches that song itself, it picks up where the second player is and the second one stops.
  // (Its times are the clock package's, the device's time as ever: its tests run on pretend time.)
  AudioPlayer? _fadePlayer;
  int? _fadeFrom; // the index fading out
  String? _fadeNext; // the song the second player was given (the one after it when the blend was set up)
  bool _fadeReady = false; // the next song is loaded on the second player
  Timer? _fadeTimer;
  // goes up whenever a blend is set up, handed over or ended: what an older one still has under way (a load
  // that answers late, a hand-over waiting for the main player) then leaves the newer one alone
  int _fadeRun = 0;

  /// The playlist playing, for its hand-picked transitions (transitions.dart).
  String? get _transitionList => playContext?.kind == 'playlist' ? playContext!.id : null;

  TransitionKind? _chosen(int i) =>
      i + 1 < _songs.length ? transitionFor(_transitionList, _songs[i].id, _songs[i + 1].id) : null;

  bool _fadeAllowed(int i) {
    final cf = _settings.crossfade;
    final chosen = _chosen(i);
    if (chosen == TransitionKind.cut || friendsListening) return false;
    if ((cf <= 0 && !_settings.automix && chosen == null) || _cast != null || radioStation != null || i + 1 >= _songs.length || player.loopMode == LoopMode.one) return false;
    final a = _songs[i], b = _songs[i + 1];
    if (isPodcastId(a.id) || isPodcastId(b.id) || a.isLookup || b.isLookup) return false;
    if (!canPlay(b)) return false;
    // an album played in order stays seamless (live records, DJ mixes, concept albums), unless chosen by hand
    if (chosen == null && !_settings.crossfadeAlbums && a.albumId.isNotEmpty && a.albumId == b.albumId && (b.track ?? 0) == (a.track ?? 0) + 1) {
      return false;
    }
    return true;
  }

  // Automix (automix.dart): what the server measured of each song, for where and how long the blend is
  final _mixInfo = <String, MixInfo>{};
  final _mixAsked = <String, DateTime>{};

  Future<void> _fetchMixInfo(int i) async {
    if ((!_settings.automix && !wantsSmart(_transitionList)) || container.read(offlineProvider)) return;
    final c = container.read(clientProvider);
    if (c == null) return;
    final now = DateTime.now();
    final ids = [
      for (var k = i; k < min(i + 4, _songs.length); k++)
        if (!_mixInfo.containsKey(_songs[k].id) && !isPodcastId(_songs[k].id) && !_songs[k].isLookup &&
            !isLocalFileId(_songs[k].id) &&
            now.difference(_mixAsked[_songs[k].id] ?? DateTime(0)) > const Duration(seconds: 20))
          _songs[k].id,
    ];
    if (ids.isEmpty) return;
    for (final id in ids) {
      _mixAsked[id] = now; // songs not measured yet are measured first on the server: ask again in a while
    }
    try {
      _mixInfo.addAll(await c.mixInfo(ids));
    } catch (_) {}
  }

  /// The tempo the server measured for a song (Automix), for the queue.
  double? bpmOf(String id) => _mixInfo[id]?.bpm;

  Transition? _plan(int i, Duration dur) {
    if (i + 1 >= _songs.length) return null;
    final chosen = _chosen(i);
    if (chosen == TransitionKind.cut) return null;
    if (isPodcastId(_songs[i + 1].id)) return null; // it goes on at your place, not from its start
    return planTransition(
      length: dur,
      a: _mixInfo[_songs[i].id],
      b: _mixInfo[_songs[i + 1].id],
      automix: chosen == null ? _settings.automix : chosen == TransitionKind.smart,
      // Fade chosen with the crossfade off: 6 s
      crossfade: chosen == TransitionKind.fade && _settings.crossfade == 0 ? 6 : _settings.crossfade,
    );
  }

  void _fadeTick(Duration pos) {
    // the blend's player is playing outside a blend (an ending that was missed): stop it
    if (blendPlayerIsStray(
      playing: _fadePlayer?.playing ?? false,
      blending: _fadeFrom != null,
      handingOffSince: _handOffAt,
      now: clock.now(),
    )) {
      _cancelFade();
    }
    if (!player.playing) return;
    final i = player.currentIndex, dur = player.duration;
    if (i == null || dur == null || dur <= Duration.zero) return;
    final left = dur - pos;
    _djTick(i, left);
    if (_fadeFrom != null && _fadeFrom != i) _cancelFade(); // moved somewhere else
    // what comes next is no longer the song the second player was given (taken out of the queue, another one
    // put before it): the blend is off
    if (_fadeFrom == i && _fadeNext != null && (i + 1 >= _songs.length || _songs[i + 1].id != _fadeNext)) {
      _cancelFade();
    }
    // not measured yet (just asked, the server measures it first): ask again before it's time
    if ((_settings.automix || _chosen(i) == TransitionKind.smart) && left < const Duration(seconds: 60) && i + 1 < _songs.length &&
        (!_mixInfo.containsKey(_songs[i].id) || !_mixInfo.containsKey(_songs[i + 1].id))) {
      _fetchMixInfo(i);
    }
    // no blend is set up or started while the queue is being rebuilt (its places shift meanwhile, and song
    // changes go unnoticed), or while the main player is still taking over from the last one
    if (_rearranging || _handOffAt != null) return;
    final plan = _plan(i, dur);
    if (plan == null) return;
    final from = dur - plan.fadeAt; // how long before the end the blend starts
    if (_fadeFrom == null && left <= from + const Duration(seconds: 6) && left > from && _fadeAllowed(i)) {
      _prepareFade(i, plan.nextStart, plan.nextSpeed); // load the next song early so the fade starts on time
    }
    void go() {
      final now = player.duration == null ? left : player.duration! - player.position;
      final length = plan.length < now ? plan.length : now;
      // the blend is over before this song ends (its outro, trailing silence): move on to the next one then
      _runFade(i, length, moveOn: now - length > const Duration(seconds: 1), speedFrom: plan.nextSpeed);
    }
    // to the millisecond (beats line up): a timer for the last stretch, not the next position update
    if (_fadeFrom == i && _fadeReady && _fadeTimer == null && _fadeStart == null && left > from &&
        left - from < const Duration(milliseconds: 1500)) {
      _fadeStart = Timer(left - from, () {
        _fadeStart = null;
        if (_fadeFrom == i && _fadeTimer == null && player.playing && player.currentIndex == i) go();
      });
    }
    if (_fadeFrom == i && _fadeReady && _fadeTimer == null && _fadeStart == null && left <= from &&
        left > const Duration(milliseconds: 500)) {
      go();
    }
  }

  Timer? _fadeStart; // starts the blend exactly on time

  Future<void> _prepareFade(int i, [Duration nextStart = Duration.zero, double speed = 1]) async {
    final run = ++_fadeRun;
    final next = _songs[i + 1];
    _fadeFrom = i;
    _fadeNext = next.id;
    _fadeReady = false;
    // shares the main player's audio focus: it must not pause the main player when it starts
    final fp = _fadePlayer ??= AudioPlayer(handleInterruptions: false, handleAudioSessionActivation: false);
    // (only while this is still the blend being set up: an earlier load of the same song that answers late,
    // ended meanwhile or cut off by this one, mustn't mark this one ready or call it off)
    try {
      // the second player may still be being stopped after the last blend (seconds, when it doesn't answer):
      // this one waits, so that stop's last steps don't land on it
      await _fadeStopping;
      if (run != _fadeRun) return;
      await fp.setVolume(0);
      await fp.setAudioSource(_source(next), preload: true, initialPosition: nextStart);
      await fp.setSpeed(player.speed * speed); // beat-matched: at the playing song's tempo (pitch kept)
      if (run == _fadeRun) _fadeReady = true;
    } catch (_) {
      if (run == _fadeRun) _fadeFrom = null; // can't load it: no fade this time, plain gapless change
    }
  }

  void _runFade(int i, Duration left, {bool moveOn = false, double speedFrom = 1}) {
    final fp = _fadePlayer!;
    final start = clock.now();
    final target = _rgVolume(i + 1);
    final base = player.speed;
    fp.play();
    _fadeTimer = Timer.periodic(const Duration(milliseconds: 50), (t) {
      final x = (clock.now().difference(start).inMilliseconds / left.inMilliseconds).clamp(0.0, 1.0);
      // beat-matched: the next song eases from the playing one's tempo back to its own as it takes over
      if (speedFrom != 1 && (t.tick % 4 == 0 || x >= 1)) _quiet(() => fp.setSpeed(base * (speedFrom + (1 - speedFrom) * x)));
      // equal-power curves: the overall loudness stays even through the blend
      _fadeShare = cos(x * pi / 2);
      _quiet(() => player.setVolume(_mainVolume * _fadeShare * _duck));
      _quiet(() => fp.setVolume(target * sin(x * pi / 2)));
      if (x >= 1) {
        t.cancel();
        // Automix: the rest of this song is its faded-out tail: the next one takes over now (not a skip)
        if (moveOn && _fadeFrom == i && player.currentIndex == i) player.seekToNext();
      }
    });
  }

  DateTime? _handOffAt; // while the main player takes over from the blend's (see blendPlayerIsStray)

  /// The main player has reached the song the second player is playing: continue it from there.
  /// Each step has a time limit, and the second player is stopped however it goes: a seek that never returns
  /// (a stream at an address that no longer answers) mustn't leave two songs playing.
  /// Ended meanwhile ([_cancelFade]: a pause, the song changing again, a new queue), it does nothing more:
  /// that has stopped the second player and put the volume back, and the main player is on something else.
  Future<void> _handOff() async {
    final fp = _fadePlayer;
    final run = ++_fadeRun;
    _fadeTimer?.cancel();
    _fadeTimer = null;
    _fadeFrom = null;
    if (fp == null || !fp.playing) {
      _fadeShare = 1;
      _setMainVolume(_mainVolume);
      return;
    }
    _handOffAt = clock.now();
    final to = player.currentIndex;
    bool on() => run == _fadeRun && player.currentIndex == to; // still this hand-over, into this song
    try {
      _fadeShare = 0;
      await player.setVolume(0).timeout(const Duration(seconds: 2));
      if (!on()) return;
      await player.seek(fp.position + const Duration(milliseconds: 120)).timeout(const Duration(seconds: 4));
      if (!on()) return;
      await player.processingStateStream
          .firstWhere((s) => s == ProcessingState.ready)
          .timeout(const Duration(seconds: 4));
    } catch (_) {
    } finally {
      if (run == _fadeRun) {
        _handOffAt = null;
        _fadeShare = 1;
        _setMainVolume(_mainVolume);
        await _stopBlendPlayer(fp);
      }
    }
  }

  Future<void>? _fadeStopping; // the second player being stopped: the next blend is set up after it

  /// Silence the blend's player first (quick, and it can't fail half-way), then stop it.
  Future<void> _stopBlendPlayer(AudioPlayer fp) {
    const limit = Duration(seconds: 2); // one step that hangs mustn't keep the next from running
    final earlier = _fadeStopping;
    return _fadeStopping = () async {
      await _quiet(() => fp.setVolume(0).timeout(limit));
      await _quiet(() => fp.pause().timeout(limit));
      await _quiet(() => fp.stop().timeout(limit));
      await earlier; // (one started before this one: done only when that is too)
    }();
  }

  void _cancelFade() {
    _fadeRun++;
    _fadeStart?.cancel();
    _fadeStart = null;
    _fadeTimer?.cancel();
    _fadeTimer = null;
    _fadeFrom = null;
    _fadeNext = null;
    _fadeReady = false;
    _handOffAt = null;
    final fp = _fadePlayer;
    if (fp != null) unawaited(_stopBlendPlayer(fp));
    if (_fadeShare != 1) {
      _fadeShare = 1;
      _setMainVolume(_mainVolume);
    }
  }

  // ── Casting (Chromecast / Google Cast) ──
  // The phone keeps playing silently and stays in charge (queue, scrobbles, lock screen); the speaker plays
  // the same song at the same place, fetched through the relay.
  RemoteSpeaker? _cast; // Google Cast or UPnP / DLNA
  CastRelay? _relay;
  StreamSubscription<CastMediaStatus>? _castSub;
  Timer? _castSync;
  DateTime _castCommandAt = DateTime(0);
  (Duration, DateTime)? _castPos; // the speaker's position, and when it said so
  String _castState = 'IDLE';

  bool get casting => _cast != null;
  int _castRun = 0; // goes up when casting starts or is stopped: a connection still being made is then dropped

  Future<void> startCasting(CastDevice d) async {
    if (anonymous) {
      playerNotices.add('Anonymous mode is on: a speaker or TV would show what you play');
      return;
    }
    if (castInfo.value != null) await stopCasting();
    final run = ++_castRun;
    castInfo.value = CastInfo(d.name, connecting: true);
    RemoteSpeaker? s;
    var failed = false;
    try {
      // (this device may have another address than the last time)
      final here = await CastRelay.addressFor(d.host);
      if (here == null) throw Exception('connect the $deviceWord to the same network as the speaker');
      (_relay ??= await CastRelay.start(host: here))?.host = here;
      s = d.isUpnp ? await UpnpSession.connect(d) : await CastSession.connect(d);
      if (run != _castRun) return await s.close(stopApp: !d.isUpnp); // stopped meanwhile (a TV wasn't told anything yet)
      _cast = s;
      _castErrors = 0;
      _cancelFade();
      _setMainVolume(_mainVolume); // silences the phone
      _castSub = s.status.stream.listen(_onCastStatus);
      final it = s;
      s.closed.future.then((_) => failed ? null : _castEnded(it));
      _castAtSpeed(_extras.speed);
      await _castCurrent(first: true);
      if (_cast != s) return;
      castInfo.value = CastInfo(d.name, volume: s.volume);
      _castSync = Timer.periodic(const Duration(seconds: 5), (_) => _castDrift());
    } catch (e) {
      failed = true;
      if (s != null) await _quiet(s.close); // (it may play after all: silent there before this device is heard again)
      if (run != _castRun && (s == null || _cast != s)) return; // stopped meanwhile
      _castOver();
      castInfo.value = null;
      if (run == _castRun) playerNotices.add("Couldn't cast to ${d.name}: ${'$e'.replaceFirst('Exception: ', '')}");
    }
  }

  Future<void> stopCasting() async {
    _castRun++;
    final s = _cast;
    if (s == null) {
      castInfo.value = null; // still connecting: startCasting drops the connection when it's there
      return;
    }
    await s.close();
  }

  void setCastVolume(double v) {
    _cast?.setVolume(v);
    final i = castInfo.value;
    if (i != null) castInfo.value = CastInfo(i.name, volume: v);
  }

  void _castEnded(RemoteSpeaker s) {
    if (_cast != s) return;
    player.pause(); // like Spotify: the music doesn't suddenly come out of the phone
    _castOver();
    castInfo.value = null;
    playerNotices.add('Stopped casting to ${s.device.name}');
  }

  /// The music comes out of this device again.
  void _castOver() {
    _cast = null;
    _castSub?.cancel();
    _castSync?.cancel();
    _setMainVolume(_mainVolume);
    if (player.speed != _extras.speed) _quiet(() => player.setSpeed(_extras.speed));
  }

  bool _castSpeedSaid = false;

  /// The speaker plays at [speed], if it can. This device plays along at the speed the speaker really has: at another
  /// one it'd run away from it, and parts of the song would be left out there.
  void _castAtSpeed(double speed) {
    _castSpeedSaid = false;
    _cast?.setSpeed(speed);
    _castFollowSpeed();
  }

  void _castFollowSpeed() {
    final s = _cast;
    if (s != null && player.speed != s.speed) _quiet(() => player.setSpeed(s.speed));
  }

  int _castLoadRun = 0; // goes up with each song sent to the speaker
  bool _castLoading = false; // the speaker is being given a song: what it's told meanwhile is about the one before
  bool _castMoved = false; // you went to another place in the song meanwhile
  int _castFailed = 0; // the last [_castLoadRun] that it couldn't play (it can say so more than once)
  int _castErrors = 0; // songs it couldn't play, one after the other
  final Set<String> _castConvert = {}; // songs it couldn't play as they are: sent as MP3

  /// Send the song that's playing to the speaker. One it can't play is sent once more as MP3; if that doesn't play
  /// either, it's said ([first], when casting starts: thrown, there's no casting then).
  Future<void> _castCurrent({bool first = false}) async {
    final s = _cast;
    if (s == null) return;
    final run = ++_castLoadRun;
    _castLoading = true;
    _castMoved = false;
    _castCommandAt = DateTime.now();
    final play = player.playing;
    try {
      await _castSend(s, play);
    } catch (_) {
      if (_cast != s || run != _castLoadRun) return; // stopped, or on to another song
      _castLoading = false;
      _castFailed = run;
      if (_castAsMp3()) return _castCurrent(first: first);
      if (first) rethrow;
      return _castRefused(s);
    }
    if (_cast != s || run != _castLoadRun) return;
    _castLoading = false;
    _castCommandAt = DateTime.now();
    if (_castState == 'IDLE') _castState = 'BUFFERING'; // (as it was before this song)
    // paused or played while it was busy with the song
    if (player.playing != play) player.playing ? s.play() : s.pause();
    if (_castMoved) _castSeek(player.position);
  }

  /// The speaker couldn't play the song: true when it's to be tried once more, converted by the server.
  bool _castAsMp3() {
    final song = radioStation == null ? currentSong : null;
    if (song == null || isAudiobookId(song.id) || isLocalFileId(song.id)) return false;
    if (container.read(clientProvider) == null || container.read(offlineProvider)) return false;
    return !_castMp3 && _castConvert.add(song.id);
  }

  bool _castMp3 = false; // the song was sent as MP3

  /// The speaker can't play the song: said, and on to the next one. After a few in a row it isn't the songs: it stops.
  void _castRefused(RemoteSpeaker s) {
    final song = radioStation == null ? currentSong : null;
    _castConvert.remove(song?.id); // (it wasn't the format)
    final next = (player.currentIndex ?? 0) + 1;
    final what = '${s.device.name} couldn\'t play "${song?.title ?? radioStation?.name ?? ''}"';
    // (a book doesn't go on without one of its parts)
    if (song != null && !isAudiobookId(song.id) && next < _songs.length && ++_castErrors < 3) {
      playerNotices.add('$what, skipped it');
      player.seek(Duration.zero, index: next);
      return;
    }
    _castErrors = 0;
    player.pause();
    playerNotices.add(isDesktop
        ? "$what. If it plays nothing at all, this computer's firewall may be keeping it out (port $castRelayPort)"
        : what);
  }

  Future<void> _castSend(RemoteSpeaker s, bool play) async {
    final relay = _relay, c = container.read(clientProvider);
    final song = currentSong;
    if (relay == null) return;
    _castMp3 = false;
    final station = radioStation;
    if (station != null) {
      await s.load(station.streamUrl, contentType: 'audio/mpeg', title: station.name, artist: 'Radio station', play: play);
      return;
    }
    if (song == null) return;
    final file = container.read(downloadsProvider).files[song.id];
    final suffix = (file?.split('.').last ?? song.suffix).toLowerCase(); // a download may be a smaller Opus copy
    // m4a over ~600 kbps is Apple Lossless, which speakers can't play: converted like any other format
    bool plays(String suffix) =>
        castNative[suffix] != null && !(suffix == 'm4a' && (song.bitRate ?? 0) > 600) && !_castConvert.contains(song.id);
    String src, type;
    if (isAudiobookId(song.id)) {
      // a file of an audiobook: from Audiobookshelf, or the copy downloaded here (not your music server)
      final u = audiobookUrl(song.id);
      if (u == null) throw Exception("This book can't be cast right now");
      final uri = Uri.parse(u);
      (src, type) = (uri.scheme == 'file' ? uri.toFilePath() : u, audiobookMime(song.id) ?? 'audio/mpeg');
    } else if (isLocalFileId(song.id)) {
      // a file on this device: the relay serves the file itself (Android's content:// files can't be cast)
      final path = localUriFor(song.id) ?? song.path;
      final t = castNative[song.suffix.toLowerCase()];
      if (path.contains('://') || t == null) throw Exception("This file on your device can't be cast");
      (src, type) = (path, t);
    } else if (file != null && (plays(suffix) || (castNative[suffix] != null && container.read(offlineProvider)))) {
      (src, type) = (file, castNative[suffix]!); // (offline nothing converts it: some speakers play it anyway)
    } else if (c != null && plays(song.suffix.toLowerCase())) {
      (src, type) = (c.streamUrl(song.id).toString(), castNative[song.suffix.toLowerCase()]!);
    } else if (c != null) {
      _castMp3 = true;
      (src, type) = (c.streamUrl(song.id, format: 'mp3', maxBitRate: 320).toString(), 'audio/mpeg');
    } else {
      throw Exception("This song can't be cast without your server");
    }
    final art = song.coverArt.startsWith('http')
        ? relay.artUrl('book-${bookIdOf(song.id) ?? song.id}', song.coverArt) // an audiobook's, on Audiobookshelf
        : c != null && song.coverArt.isNotEmpty && !song.coverArt.startsWith('file:') // a local file's: not the server's
        ? relay.artUrl(song.coverArt, c.coverUrl(song.coverArt, size: 600).toString())
        : null;
    await s.load(
      relay.songUrl(song.id, src, type),
      contentType: type,
      title: song.title,
      artist: song.artist,
      album: song.album,
      image: art,
      position: player.position,
      play: play,
    );
  }

  void _onCastStatus(CastMediaStatus st) {
    _castState = st.state;
    _castPos = (st.position, DateTime.now());
    _castFollowSpeed();
    final s = _cast;
    if (s != null && st.idleReason == 'ERROR') {
      if (_castLoading || _castFailed == _castLoadRun) return; // (about the song before, or known already)
      _castFailed = _castLoadRun;
      _castAsMp3() ? _castCurrent() : _castRefused(s);
      return;
    }
    // paused or played from the TV remote / Google Home: follow it (not our own commands echoing back)
    if (_castLoading || DateTime.now().difference(_castCommandAt) < const Duration(seconds: 3)) return;
    if (st.state == 'PAUSED' && player.playing) player.pause();
    if (st.state == 'PLAYING' && !player.playing) player.play();
  }

  /// Keep this device within a couple of seconds of the speaker. The speaker isn't the one moved: it may just take a
  /// while to start, and what's heard isn't to jump for that. This device is silent.
  void _castDrift() {
    final s = _cast, p = _castPos;
    if (s == null || p == null || !player.playing || _castLoading || _castState != 'PLAYING') return;
    _castErrors = 0;
    if ((_extras.speed - s.speed).abs() > 0.01 && !_castSpeedSaid) {
      _castSpeedSaid = true;
      String x(double speed) => '${'$speed'.replaceFirst(RegExp(r'\.0$'), '')}x';
      playerNotices.add("${s.device.name} can't play at ${x(_extras.speed)}, so it plays at ${x(s.speed)}");
    }
    final now = DateTime.now();
    if (radioStation != null || p.$2.isBefore(_castCommandAt) || now.difference(_castCommandAt) < const Duration(seconds: 3)) {
      return; // (just told where to go: it may not be there yet)
    }
    final there = p.$1 + now.difference(p.$2) * s.speed;
    if ((there - player.position).inMilliseconds.abs() <= 2500) return;
    if (there < (player.duration ?? there * 2)) player.seek(there); // (else the song is about to end)
  }

  /// You went to another place in the song: the speaker goes there too.
  void _castSeek(Duration to) {
    final s = _cast;
    if (s == null) return;
    if (_castLoading) {
      _castMoved = true;
    } else if (_castState == 'IDLE') {
      _castCurrent(); // the song is over there
    } else {
      _castCommandAt = DateTime.now();
      s.seek(to);
    }
  }

  // ── Songs you don't have (music-lookup): got "on trial" as soon as they're played or queued ──
  late final SongFetcher fetcher = SongFetcher(
    ask: (ids) async {
      final c = container.read(clientProvider);
      if (c == null) throw StateError('no server');
      // (anonymous mode: nothing is got to keep; the server still plays what it can at once)
      return c.lookupSongs(ids, fetch: !anonymous);
    },
    clock: () => clock.now(),
    getReady: (id) async {
      final c = container.read(clientProvider);
      if (c == null) return;
      await c.lookupSongs(const [], ahead: [id]);
    },
  )
    ..onChange = _fetchChanged
    ..onUnreachable = _fetchUnreachable
    ..onCantPlayAtOnce = _cantPlayAtOnce
    ..onPlaysNow = _playsNow;

  /// Playing or queueing a song you don't have gets it straight away (the setting is on and the server answers).
  bool get autoGet =>
      _settings.autoGetSongs &&
      container.read(clientProvider) != null &&
      !container.read(offlineProvider) &&
      // (a server that can't play them at once would have to download them first, which anonymous mode doesn't ask for)
      (!anonymous || (fetcher.rules?.instant ?? false));

  /// Whether a song can go in the queue: one you don't have only when it's got automatically.
  bool usable(Song s) => (!s.isLookup || autoGet) && canPlay(s);

  final Set<String> _onTrial = {}; // songs that arrived on trial this session (deleted later unless hearted)
  bool isOnTrial(String id) => _onTrial.contains(id);
  void kept(String id) => _onTrial.remove(id);

  String? _waitingFor; // the playing song you don't have, still on its way
  Timer? _waitTimer;
  bool _waitSaid = false; // whether you've been told that it's being waited for
  final Set<String> _silent = {}; // songs whose stream the server answered with silence (the player may hold it)
  String? get waitingFor => _waitingFor;

  void _fetchAll() {
    if (!autoGet) return;
    final ids = [for (final s in _songs) if (s.isLookup) s.id];
    if (ids.isNotEmpty) fetcher.want(ids);
  }

  void _fetchChanged(FetchInfo f) {
    if (f.status == FetchStatus.ready && f.songId != null) {
      _arrived(f);
      return;
    }
    // a song the server plays at once is heard whatever becomes of its download (none found, today's limit)
    final atOnce = fetcher.playsAtOnce(f.id);
    _retag(f.id, f.failed && !atOnce ? LookupState.failed : LookupState.downloading);
    final cur = currentSong;
    if (cur == null || cur.id != f.id) return;
    if (atOnce) {
      // it was waited for before the server had said that it plays such songs at once: it plays now
      // (not one whose stream was silence: that one is loaded again first, _playsNow)
      if (_waitingFor == f.id && !_silent.contains(f.id)) {
        _stopWaiting();
        player.play();
      }
    } else if (f.failed) {
      _giveUp(cur, f);
    } else if (_waitingFor == f.id && !_waitSaid) {
      _sayWaiting(cur); // the server's first answer: it doesn't play such songs at once, so this one is waited for
    }
  }

  /// The server couldn't play a song at once after all (it sent silence in its place): if it's the one playing,
  /// it's waited for as before, until its download is there.
  void _cantPlayAtOnce(String id) {
    _silent.add(id);
    final cur = currentSong, f = fetcher[id];
    if (cur == null || cur.id != id || !cur.isLookup || _waitingFor == id || !autoGet) return;
    if (f != null && f.failed) return; // (given up on, by _fetchChanged)
    if (anonymous) {
      _giveUp(cur, f); // no download is coming
      return;
    }
    _waitFor(cur);
  }

  /// The server couldn't play a song at once, and can now (its download began, and is played as it arrives): what
  /// the player holds of it is the silence it was sent, so it's loaded again, and plays if it's the one waited for.
  Future<void> _playsNow(String id) async {
    if (!_silent.remove(id)) return;
    final cur = player.currentIndex;
    var here = false;
    _rearranging = true;
    try {
      for (var i = 0; i < _songs.length; i++) {
        if (_songs[i].id != id) continue;
        await player.removeAudioSourceAt(i);
        await _put(i, [_source(_songs[i])]);
        if (i == cur) {
          here = true;
          await player.seek(Duration.zero, index: i);
        }
      }
    } catch (_) {
      // the queue changed underneath; its download is waited for as before
    } finally {
      _rearranging = false;
    }
    if (here && _waitingFor == id) {
      _stopWaiting();
      player.play();
    }
  }

  void _fetchUnreachable() {
    playerNotices.add("Your server's song finder isn't answering, so songs you don't have can't be got right now");
    final cur = currentSong;
    if (cur != null && cur.id == _waitingFor) _giveUp(cur, null);
  }

  /// Show how getting a song is going on its queue entries (⏳ on its way, ✕ couldn't be had).
  void _retag(String id, LookupState state) {
    var changed = false;
    for (var i = 0; i < _songs.length; i++) {
      if (_songs[i].id == id && _songs[i].lookup != state) {
        _songs[i] = _songs[i].copyWith(lookup: state);
        changed = true;
      }
    }
    if (changed) _broadcastQueue();
  }

  /// A song you didn't have is on your server now: its queue entries become your copy (it plays right away
  /// if it's the one waiting).
  Future<void> _arrived(FetchInfo f, {int tries = 0}) async {
    final c = container.read(clientProvider);
    if (c == null) return;
    Song real;
    try {
      real = await c.song(f.songId!);
    } catch (_) {
      if (tries < 3) Timer(const Duration(seconds: 5), () => _arrived(f, tries: tries + 1));
      return;
    }
    // a heart given while it was on its way stays (the server hearts your copy too)
    final liked = container.read(heartsProvider)[f.id];
    if (liked != null && liked != real.starred) real = real.copyWith(starred: liked);
    if (liked != null) container.read(heartsProvider.notifier).set(real.id, liked);
    if (f.temporary && !real.starred) _onTrial.add(real.id);
    // several can arrive at once: one after the other goes into the queue (each step counts places in it)
    _arriving = _arriving.then((_) => _putArrived(f, real)).catchError((_) {});
  }

  Future<void> _arriving = Future.value();

  Future<void> _putArrived(FetchInfo f, Song real) async {
    final cur = player.currentIndex;
    // it's being heard already, at once from the server: it goes on as it is (no start again from your copy
    // in the middle of the song); your copy plays from the next time
    final heard = _waitingFor != f.id && fetcher.playsAtOnce(f.id);
    var here = false;
    _rearranging = true;
    try {
      for (var i = 0; i < _songs.length; i++) {
        if (_songs[i].id != f.id) continue;
        _songs[i] = real;
        if (i == cur && heard) {
          here = true;
          continue;
        }
        await player.removeAudioSourceAt(i);
        await _put(i, [_source(real)]);
        if (i == cur) {
          here = true;
          await player.seek(Duration.zero, index: i);
        }
      }
    } catch (_) {
      // the queue changed underneath; the entry plays the server's copy anyway (same address)
    } finally {
      _rearranging = false;
    }
    final o = _original;
    if (o != null) {
      for (var i = 0; i < o.length; i++) {
        if (o[i].id == f.id) o[i] = real;
      }
    }
    if (_autoplay.remove(f.id)) _autoplay.add(real.id);
    if (_queued.remove(f.id)) _queued.add(real.id);
    if (_suggested.remove(f.id)) _suggested.add(real.id);
    _broadcastQueue();
    _scheduleSave();
    if (here) {
      final waited = _waitingFor == f.id;
      _stopWaiting();
      _onIndex(player.currentIndex); // it's that song for real now (now playing, plays counted, autoplay)
      if (waited) player.play();
    }
  }

  /// The next song is one you don't have: the server gets it ready to play at once now, so it starts with no wait
  /// when its turn comes (also when it's skipped to).
  void _readyNext() {
    if (!autoGet) return;
    final n = player.nextIndex;
    if (n == null || n >= _songs.length) return;
    final next = _songs[n];
    if (next.isLookup) fetcher.ahead(next.id);
  }

  /// The playing song isn't here yet, and the server doesn't play it at once: hold (silence, paused) until it is,
  /// for a couple of minutes at most.
  void _waitFor(Song s) {
    final f = fetcher[s.id];
    if (f != null && f.failed && !fetcher.outdated(s.id)) {
      _giveUp(s, f);
      return;
    }
    if (fetcher.unreachable) {
      _giveUp(s, null);
      return;
    }
    _waitingFor = s.id;
    player.pause();
    // until the server has answered once, it isn't known whether it plays such songs at once: nothing is said
    // for that moment (its answer either starts the song, or says that it's being got: _fetchChanged)
    _waitSaid = false;
    if (fetcher.rules != null) _sayWaiting(s);
    _waitTimer?.cancel();
    _waitTimer = Timer(const Duration(minutes: 2), () {
      final cur = currentSong;
      if (_waitingFor == s.id && cur != null && cur.id == s.id) _giveUp(cur, null);
    });
    // (the others too: whether the ones after it can be had is known then)
    fetcher.again([s.id, for (final x in _songs) if (x.isLookup) x.id]);
  }

  void _sayWaiting(Song s) {
    _waitSaid = true;
    playerNotices.add('Getting "${s.title}" from your server… it plays as soon as it\'s there');
  }

  void _stopWaiting() {
    _waitingFor = null;
    _waitTimer?.cancel();
    _waitTimer = null;
  }

  /// A song you don't have can't be had (or not soon): say why, and go on with the next one.
  Future<void> _giveUp(Song s, FetchInfo? f) async {
    _stopWaiting();
    final why = switch (f?.status) {
      _ when anonymous => "your server can't play it without downloading it, which anonymous mode doesn't ask for",
      FetchStatus.notFound => 'no copy of it was found',
      FetchStatus.limit => "today's ${fetcher.rules?.perDay ?? 40} new songs are used up",
      _ =>
        fetcher.unreachable
            ? "your server's song finder isn't answering"
            : "it's taking a while (Audition puts it in your On trial playlist if it comes)",
    };
    playerNotices.add('Skipped "${s.title}": $why');
    final i = player.currentIndex;
    if (i == null || i >= _songs.length || _songs[i].id != s.id) return;
    bool failed(Song x) => x.isLookup && (fetcher[x.id]?.failed ?? false) && !fetcher.outdated(x.id);
    final next = _songs.indexWhere((x) => x.id != s.id && !failed(x), i + 1);
    if (next < 0) {
      await player.pause();
      return;
    }
    await player.seek(Duration.zero, index: next);
    player.play();
  }

  // ── Sources ──
  /// Downloaded, or the server can be reached (offline, only downloaded songs play).
  bool canPlay(Song s) =>
      _onDevice(s) || // always, also offline
      (container.read(clientProvider) != null && !container.read(offlineProvider));

  /// Plays with no server: a file on this device (local_files.dart), or a download (a book's are its own:
  /// data/book_downloads.dart).
  bool _onDevice(Song s) =>
      isLocalFileId(s.id) ||
      container.read(downloadsProvider).files.containsKey(s.id) ||
      (isAudiobookId(s.id) && (audiobookUrl(s.id)?.startsWith('file:') ?? false));

  final Set<String> _onPhone = {}; // queue songs whose source is the downloaded file

  AudioSource _source(Song s) {
    final item = _mediaItem(s);
    if (isLocalFileId(s.id)) {
      // a file on this device: its path, or (Android) its content:// address
      final u = localUriFor(s.id) ?? s.path;
      return u.contains('://') ? AudioSource.uri(Uri.parse(u), tag: item) : AudioSource.file(u, tag: item);
    }
    if (isAudiobookId(s.id)) {
      // a file of an audiobook: from Audiobookshelf (data/audiobooks.dart)
      return AudioSource.uri(Uri.parse(audiobookUrl(s.id) ?? 'file:///missing/${s.id}'), tag: item);
    }
    final local = container.read(downloadsProvider).files[s.id];
    if (local != null) {
      _onPhone.add(s.id);
      return AudioSource.file(local, tag: item);
    }
    _onPhone.remove(s.id);
    final c = container.read(clientProvider);
    if (c == null) return AudioSource.uri(Uri.parse('file:///missing/${s.id}'), tag: item); // fails, then skipped
    // a song you don't have: the server's copy once it's there; meanwhile the song at once where the server plays
    // it while it downloads it, else silence (got automatically) or a preview
    if (s.isLookup) return AudioSource.uri(c.streamUrl(s.id, hold: autoGet, instant: autoGet), tag: item);
    final set = _settings;
    final wifi = container.read(onWifiProvider);
    var fmt = wifi ? set.wifiFormat : set.mobileFormat;
    var rate = wifi ? set.wifiBitrate : set.mobileBitrate;
    if (_converted.contains(s.id)) (fmt, rate) = ('mp3', fmt == 'raw' ? 320 : rate);
    return AudioSource.uri(
      c.streamUrl(s.id, format: fmt, maxBitRate: fmt == 'raw' ? null : rate),
      tag: item,
    );
  }

  /// A song that fails after longer than this never came: it says nothing about its format (that shows as soon as it's
  /// there), and the next one would mostly keep you waiting as long.
  static const _neverCame = Duration(seconds: 20);
  DateTime? _waitsSince; // the player has been waiting for the song's sound since then
  Duration _waited = Duration.zero; // how long it did, the last time

  final Set<String> _converted = {}; // songs that didn't play as they are, asked of the server as MP3 (see below)

  /// The server is there but [s] wouldn't start: its format may be one this device can't play (Apple Lossless or AIFF in
  /// most browsers). True: it's to be tried once more, as MP3 now.
  bool _tryConverted(Song s) {
    if (_converted.remove(s.id)) return false; // that didn't play either: it isn't the format
    if (_onDevice(s) || s.isLookup || isPodcastId(s.id)) return false;
    if ((container.read(onWifiProvider) ? _settings.wifiFormat : _settings.mobileFormat) == 'mp3') return false;
    return _converted.add(s.id);
  }

  /// Puts songs into the player's queue at [at] (null: at its end). In a browser that makes the player forget where a
  /// paused song was, and Play would start it from 0:00 (just_audio_web): it's told again.
  Future<void> _put(int? at, List<AudioSource> sources) async {
    final paused = isWeb && !player.playing && player.processingState != ProcessingState.idle ? player.position : null;
    await (at == null ? player.addAudioSources(sources) : player.insertAudioSources(at, sources));
    if (paused != null) await player.seek(paused);
  }

  /// The lock screen's, notification's and widget's picture: always one on the phone (it shows with no
  /// server too). Never the server's address for it: that carries your login (a token that works again and
  /// again), and every app that can see what's playing could read it. The playing song's is fetched onto
  /// the phone when it isn't there yet ([_fetchArt]).
  static Uri? _artUri(SubsonicClient? c, String coverArt) {
    if (coverArt.startsWith('http')) return Uri.parse(coverArt); // an audiobook's cover
    if (coverArt.startsWith('file:')) return Uri.file(coverArt.substring(5)); // a file on this device: its picture
    if (c == null || coverArt.isEmpty) return null;
    // A browser keeps no pictures, and there the address stays inside the page: the browser fetches the picture
    // itself and hands the system's media controls the picture, never the address. Always the same address for a
    // cover: each one made has a new login in it, and the browser would fetch the picture again.
    if (isWeb) {
      if (!identical(c, _webArtFrom)) _webArt.clear();
      _webArtFrom = c;
      return _webArt[coverArt] ??= c.coverUrl(coverArt, size: 512);
    }
    final kept = savedCovers?.file(c.creds.base, coverArt, SavedCovers.large);
    return kept != null ? Uri.file(kept.path) : null;
  }

  static final _webArt = <String, Uri>{};
  static SubsonicClient? _webArtFrom;

  final _artTried = <String>{}; // server|cover the server had no picture for (not asked again)

  /// Gets the playing song's picture onto the phone (with the downloads' covers), then shows it.
  Future<void> _fetchArt(Song s) async {
    if (anonymous) return;
    final c = container.read(clientProvider);
    final store = savedCovers;
    final id = s.coverArt;
    if (c == null || store == null || id.isEmpty || id.startsWith('http') || id.startsWith('file:')) return;
    final server = c.creds.base;
    final key = '$server|$id';
    if (store.file(server, id, SavedCovers.large) != null || !_artTried.add(key)) return;
    try {
      final r = await http.get(c.coverUrl(id, size: SavedCovers.large)).timeout(const Duration(seconds: 20));
      if (r.statusCode != 200) return;
      await store.save(server, id, SavedCovers.large, r.bodyBytes);
    } catch (_) {
      _artTried.remove(key); // no server right now: tried again next time
      return;
    }
    if (store.file(server, id, SavedCovers.large) == null) return; // it has none
    _artTried.remove(key);
    final cur = currentSong;
    if (cur != null && cur.coverArt == id && mediaItem.value?.id == cur.id) mediaItem.add(_mediaItem(cur));
  }

  /// The same for the car's lists, which can't open Encore's own files: shared through CoverArtProvider.
  static Uri? _carArtUri(SubsonicClient? c, String coverArt) {
    if (coverArt.startsWith('http')) return Uri.parse(coverArt);
    if (coverArt.startsWith('file:')) return null; // the car can't open Encore's own files
    if (c == null || coverArt.isEmpty) return null;
    final kept = savedCovers?.best(c.creds.base, coverArt, 300);
    return kept != null ? sharedCoverUri(kept.$1) : c.coverUrl(coverArt, size: 300);
  }

  MediaItem _mediaItem(Song s, {bool picture = true}) {
    final c = container.read(clientProvider);
    return MediaItem(
      id: s.id,
      title: s.title,
      album: s.album,
      artist: s.artist,
      genre: s.genre,
      duration: s.duration != null ? Duration(seconds: s.duration!) : null,
      artUri: picture ? _artUri(c, s.coverArt) : null,
      rating: Rating.newHeartRating(s.starred),
      extras: {'albumId': s.albumId, 'artistId': s.artistId},
    );
  }

  /// [s] with the heart it has now: the list it came from may have been loaded before you liked (or un-liked) it.
  Song _hearted(Song s) {
    final liked = container.read(heartsProvider)[s.id];
    return liked == null || liked == s.starred ? s : s.copyWith(starred: liked);
  }

  // ── Queue operations (used by the app's menus) ──
  Future<void> playSongs(
    List<Song> songs, {
    int index = 0,
    bool shuffle = false,
    bool allowLookup = false,
    Song? radio,
    PlayContext? context,
    String? source,
    bool keepQueued = true,
    Duration? position, // where the song at [index] starts
  }) async {
    final kept = [
      for (var k = 0; k < songs.length; k++)
        if ((allowLookup || !songs[k].isLookup || autoGet) && canPlay(songs[k])) k,
    ];
    var list = [for (final k in kept) _hearted(songs[k])];
    if (list.isEmpty) {
      // nothing new plays: the queue stays as it was, and whose it is
      if (songs.isNotEmpty) {
        playerNotices.add(
          !container.read(offlineProvider)
              ? 'Nothing here can be played'
              : "You're offline and none of these songs are downloaded",
        );
      }
      return;
    }
    // Next in queue (the songs you added yourself) carries over to what you play now, after its first song,
    // like Spotify's. [keepQueued] false: a whole queue taken over from another device, which has its own.
    final carried = _songs.isEmpty || !keepQueued ? const <Song>[] : _songs.sublist((_at ?? -1) + 1, _queuedEnd);
    radioSeed = radio;
    radioStation = null;
    _newQueue();
    playContext = context;
    playSource = source ?? context?.key;
    if (index >= 0 && index < songs.length) {
      // the copy tapped (a song in the list twice plays from where you tapped it)
      final want = songs[index];
      final at = kept.indexOf(index);
      index = at >= 0 ? at : max(0, list.indexWhere((s) => s.id == want.id));
      if (list[index].id != want.id) position = null; // that one can't be played
    } else {
      index = 0;
    }
    _suggested.clear();
    _pickPool.clear();
    if (shuffle) {
      _original = list;
      list = [...list]..shuffle();
      index = 0;
      position = null;
      _shuffleKind = radio == null && smartShufflePreferred ? ShuffleKind.smart : ShuffleKind.on;
    } else {
      _original = null;
      _shuffleKind = ShuffleKind.off;
    }
    final start = index.clamp(0, list.length - 1);
    final keep = carried.where((s) => s.id != list[start].id).toList();
    if (keep.isNotEmpty) {
      list = [...list]..insertAll(start + 1, keep);
      _original?.insertAll(_original!.indexWhere((s) => s.id == list[start].id) + 1, keep);
      _queued.addAll(keep.map((s) => s.id));
    }
    _songs
      ..clear()
      ..addAll(list);
    _placeKnown = _placeKey(list[start].id); // where it starts is what you chose
    _podActive = null;
    await player.setShuffleModeEnabled(false);
    if (list[start].id == _lastSongId) _lastSongId = null; // played again: a new play
    final ok = await _load(list, start, position: position);
    _broadcastQueue();
    _rebroadcast();
    if (ok) _start();
    _scheduleSave();
    if (_shuffleKind == ShuffleKind.smart) _smartFill();
    _keepGoing(); // a single song: autoplay lines up what comes after it
  }

  /// A new queue replaces the old one: autoplay songs go with it.
  void _newQueue() {
    _queueGen++;
    _unknowPlace();
    _pausedAt = null;
    _queueHistory.clear(); // what you played before isn't what this is about
    _autoplay.clear();
    _queued.clear();
    autoplaySeed = null;
  }

  /// Load a new queue. If the first song can't be loaded (server down, file gone, unreadable file), start
  /// from the next one that loads. False when none would (nothing should then claim to be playing).
  bool _loading = false; // a queue is being loaded (its errors are handled there)
  int _loadRun = 0; // goes up with each queue being loaded: an older one leaves the newer alone

  Future<bool> _load(List<Song> list, int index, {Duration? position, bool quiet = false}) async {
    _cancelFade(); // a blend into the old queue's next song can't carry on into this one
    _loading = true;
    final run = ++_loadRun;
    var ok = false;
    try {
      return ok = await _loadNow(list, index, position: position, quiet: quiet);
    } finally {
      if (run == _loadRun) {
        _loading = false;
        if (ok) {
          _keepGoing(); // (not while it was loading)
          _smartFill();
        }
      }
    }
  }

  Future<bool> _loadNow(List<Song> list, int index, {Duration? position, bool quiet = false}) async {
    var offline = container.read(offlineProvider);
    final edits = _heldEdits, run = _loadRun;
    // changed while it was being loaded: the player is given the queue as it is now
    Future<bool> again() => _loadNow(List.of(_songs), _restoredIndex, position: _restoredPosition, quiet: quiet);
    for (var i = index, tries = 0; i < list.length && tries < 6; i++) {
      if (offline && !_onDevice(list[i])) continue; // can't stream it: don't even try
      tries++;
      _restoredIndex = i; // where it is until it's loaded: the player still says song 1, 0:00 (or the old queue's)
      _restoredPosition = i == index ? position ?? Duration.zero : Duration.zero;
      final began = clock.now();
      try {
        final loading = player.setAudioSources(
          list.map(_source).toList(),
          initialIndex: i,
          initialPosition: i == index ? position : null,
        );
        if (offline || _onDevice(list[i]) || isAudiobookId(list[i].id)) {
          await loading;
        } else if (!await _loadedOrGone(loading)) {
          if (run != _loadRun || _songs.isEmpty) return false; // replaced by a newer request
          if (edits != _heldEdits) return await again();
          offline = true;
          continue;
        }
        if (edits != _heldEdits && _songs.isNotEmpty) return await again();
        if (i != index && !quiet) {
          playerNotices.add("Couldn't play \"${list[index].title}\", skipped it");
          if (!offline) _diagnose(list[index]);
        }
        _loaded = true;
        return true;
      } on PlayerException catch (_) {
        // a file on this device that won't open says nothing about the server
        if (!isLocalFileId(list[i].id)) container.read(serverReachableProvider.notifier).suspect();
        final late = clock.now().difference(began) > _neverCame;
        if (late) tries += 2; // (not six times as long)
        if (!offline && !_onDevice(list[i]) && !isAudiobookId(list[i].id)) {
          // the server gone, or only this song? The next one would take as long to fail (half a minute on the phone)
          offline = container.read(offlineProvider) || !await _serverAnswers();
          if (run != _loadRun || _songs.isEmpty) return false; // replaced by a newer request
          if (!offline && !late && edits == _heldEdits && _tryConverted(list[i])) {
            i--; // the same song once more
            tries--;
            continue;
          }
        }
        if (edits != _heldEdits && _songs.isNotEmpty) return await again();
      } on PlayerInterruptedException catch (_) {
        return false; // replaced by a newer request
      }
    }
    _loaded = false;
    player.pause(); // (something else was playing when this queue was picked)
    _restoredIndex = index; // pressing play tries again from here
    _restoredPosition = position ?? Duration.zero;
    if (!offline && index < list.length) _diagnose(list[index]);
    if (!quiet) {
      playerNotices.add(
        offline ? "Can't reach your server, and none of these songs are downloaded" : "Couldn't play these songs right now",
      );
    }
    return false;
  }

  /// Waits for a song being loaded from the server ([loading]). When that takes long, the server is asked whether it's
  /// there, and once the app knows that it isn't, the song is given up: false.
  Future<bool> _loadedOrGone(Future<void> loading) async {
    final run = _loadRun;
    final gone = Completer<bool>();
    final slow = Timer(const Duration(seconds: 5), () => container.read(serverReachableProvider.notifier).suspect());
    final watch = container.listen(offlineProvider, (_, away) {
      if (away && !gone.isCompleted) gone.complete(false);
    });
    try {
      final loaded = await Future.any([loading.then((_) => true), gone.future]);
      if (!loaded && run == _loadRun && _songs.isNotEmpty) {
        // (else it would go on trying, and could start by itself later)
        await _quiet(() => player.stop().timeout(const Duration(seconds: 2)));
      }
      return loaded;
    } finally {
      slow.cancel();
      watch.close();
    }
  }

  /// Whether the player holds the queue. A restored queue that couldn't load (server away at start-up)
  /// is loaded again when you press play.
  bool _loaded = false;
  int _restoredIndex = 0;

  /// The queue is there but didn't load (server away at start-up): it's held at [_restoredIndex].
  bool get _held => !_loaded && _songs.isNotEmpty;
  Duration _restoredPosition = Duration.zero;

  /// The song you're on: the player's, or the held one ([_held]).
  int? get _at => _held ? _restoredIndex : player.currentIndex;

  int _heldEdits = 0; // goes up with each change to a held queue (one being loaded is then loaded again)

  /// A held queue was changed: the player holds none of it (it's loaded from [_songs] on play), so only
  /// the place and what's shown change.
  void _heldChanged() {
    _heldEdits++;
    _broadcastQueue();
    _rebroadcast();
    final cur = currentSong;
    if (cur != null && mediaItem.value != null && mediaItem.value!.id != cur.id) mediaItem.add(_mediaItem(cur));
    _scheduleSave();
  }

  /// Right after the playing song: the top of Next in queue.
  Future<void> playNext(List<Song> songs) => insertSongs((_at ?? -1) + 1, songs, queued: true);

  /// Put songs into the queue at [at] (clamped to after the playing song and the end). [queued]: you added
  /// them yourself (Play next, Add to queue), so they go under Next in queue.
  Future<void> insertSongs(int at, List<Song> songs, {bool queued = false}) async {
    final add = songs.where(usable).map(_hearted).toList();
    if (add.isEmpty) return;
    if (_songs.isEmpty || radioStation != null) return playSongs(add);
    final held = _held;
    at = at.clamp((_at ?? -1) + 1, _songs.length);
    // you chose it now: autoplay's own copy of it (still to come) goes, so it isn't there twice; and a song
    // already waiting in Next in queue moves to where you put it now
    final ids = add.map((s) => s.id).toSet();
    final cur = _at ?? -1;
    _rearranging = true;
    try {
      for (var k = _songs.length - 1; k > cur; k--) {
        if (ids.contains(_songs[k].id) && (_autoplay.contains(_songs[k].id) || (queued && _queued.contains(_songs[k].id)))) {
          final gone = _songs.removeAt(k);
          final o = _original?.indexWhere((s) => s.id == gone.id) ?? -1;
          if (o >= 0) _original!.removeAt(o);
          if (!held) await player.removeAudioSourceAt(k);
          if (k < at) at--;
        }
      }
    } finally {
      _rearranging = false;
    }
    _autoplay.removeAll(ids);
    if (queued) _queued.addAll(ids);
    _addToOriginal(at, add);
    _songs.insertAll(at, add);
    if (held) return _heldChanged(); // after the held song: its place stays
    await _put(at, add.map(_source).toList());
    _broadcastQueue();
    _scheduleSave();
  }

  /// Shuffled: songs put into the queue at [at] go into the order to go back to after the same song as there, not at
  /// its end (shuffle switched off while one of them plays: the album goes on after it).
  void _addToOriginal(int at, List<Song> add) {
    final o = _original;
    if (o == null) return;
    for (var k = at - 1; k >= 0; k--) {
      final i = o.indexWhere((s) => s.id == _songs[k].id);
      if (i >= 0) return o.insertAll(i + 1, add);
    }
    o.addAll(add);
  }

  /// Add to queue: at the end of Next in queue, so after the songs you added before but ahead of the rest of
  /// the album or playlist (and of autoplay's songs), like Spotify's queue.
  Future<void> addLast(List<Song> songs) async {
    final add = songs.where(usable).toList();
    if (add.isEmpty) return;
    if (_songs.isEmpty) return playSongs(add);
    return insertSongs(_queuedEnd, add, queued: true); // one already there moves to the end (insertSongs)
  }

  /// Empty Next in queue (the songs you added yourself); what you were playing goes on.
  Future<void> clearQueued() async {
    final cur = _at ?? -1;
    final held = _held;
    final gone = <String>{};
    _rearranging = true;
    try {
      for (var k = _songs.length - 1; k > cur; k--) {
        if (_queued.contains(_songs[k].id)) {
          gone.add(_songs.removeAt(k).id);
          if (!held) await player.removeAudioSourceAt(k);
        }
      }
    } finally {
      _rearranging = false;
    }
    _queued.clear();
    _original?.removeWhere((s) => gone.contains(s.id));
    if (held) return _heldChanged();
    _broadcastQueue();
    _scheduleSave();
    _keepGoing();
  }

  @override
  Future<void> removeQueueItemAt(int index) async {
    if (index < 0 || index >= _songs.length) return;
    final held = _held;
    final at = _at ?? -1;
    final gone = _songs.removeAt(index);
    _suggested.remove(gone.id);
    if (!_songs.any((s) => s.id == gone.id)) _queued.remove(gone.id);
    if (_autoplay.remove(gone.id) && index > at) _countSkip(gone.id); // not for you
    final o = _original?.indexWhere((s) => s.id == gone.id) ?? -1;
    if (o >= 0) _original!.removeAt(o);
    if (held) {
      if (index == at) _restoredPosition = Duration.zero; // the next one takes its place, from its start
      _restoredIndex = placeAfterRemove(at, index, _songs.length);
      if (_songs.isEmpty) return clearQueue();
      return _heldChanged();
    }
    await player.removeAudioSourceAt(index);
    _broadcastQueue();
    _scheduleSave();
    _keepGoing();
  }

  Future<void> moveQueueItem(int from, int to) async {
    if (from == to || from < 0 || to < 0 || from >= _songs.length || to >= _songs.length) return;
    final s = _songs.removeAt(from);
    _songs.insert(to, s);
    _queuedAfterMove(to);
    if (!_loaded) {
      _restoredIndex = placeAfterMove(_restoredIndex, from, to);
      return _heldChanged();
    }
    await player.moveAudioSource(from, to);
    _broadcastQueue();
    _scheduleSave();
  }

  /// A song dragged to [to]: dropped among the songs you added, it's one of them; dragged out of them into
  /// the rest of the queue (or back before the playing song), it isn't any more.
  void _queuedAfterMove(int to) {
    final id = _songs[to].id;
    final cur = _at ?? -1;
    final wasQueued = _queued.contains(id);
    bool q(int k) => k > cur && k < _songs.length && _queued.contains(_songs[k].id);
    final now = to > cur && (q(to - 1) || (to - 1 == cur && (wasQueued || q(to + 1))));
    now ? _queued.add(id) : _queued.remove(id);
  }

  Future<void> clearQueue() async {
    _newQueue();
    _songs.clear();
    _lastSongId = null; // the same song played next is a new one
    radioStation = null;
    _resetShuffle();
    await player.stop();
    await player.clearAudioSources();
    mediaItem.add(null);
    _broadcastQueue();
    _scheduleSave();
  }

  /// Replace a song's details everywhere in the queue (after a heart or rating change). Its heart is the one known
  /// now: [s] can come from a page loaded before the like (rated there).
  void updateSong(Song s) {
    s = _hearted(s);
    for (var i = 0; i < _songs.length; i++) {
      if (_songs[i].id == s.id) _songs[i] = s;
    }
    if (mediaItem.value?.id == s.id) mediaItem.add(_mediaItem(s));
    _broadcastQueue();
    _rebroadcast(); // the notification's heart is one of its buttons
  }

  Song? get currentSong {
    // a restored queue that couldn't load yet is held at its saved place, not at the empty player's song 1
    final i = _held ? _restoredIndex : player.currentIndex;
    return i != null && i < _songs.length ? _songs[i] : null;
  }

  /// Play an internet radio station (a live stream; the queue is cleared).
  Future<void> playRadio(InternetRadio r, {Uri? art}) async {
    await clearQueue();
    radioStation = r;
    final item = MediaItem(id: 'radio-${r.id}', title: r.name, artist: 'Radio station', artUri: art);
    try {
      await player.setAudioSource(AudioSource.uri(Uri.parse(r.streamUrl), tag: item));
    } on PlayerException catch (_) {
      radioStation = null;
      playerNotices.add("${r.name} isn't answering right now");
      return;
    } on PlayerInterruptedException catch (_) {
      return;
    } on FormatException catch (_) {
      radioStation = null;
      playerNotices.add("That station's address isn't valid");
      return;
    }
    mediaItem.add(item);
    player.play();
    if (_cast != null) _castCurrent();
  }

  /// Queue entries that are downloaded but were set up to stream (queued before the download finished, or
  /// restored before the download list was read) switch to the phone's file. The playing one is left alone
  /// unless [includeCurrent] (it just failed).
  Future<void> useDownloadedFiles({bool includeCurrent = false}) async {
    final files = container.read(downloadsProvider).files;
    final cur = player.currentIndex;
    _rearranging = true;
    try {
      for (final i in _entries(cur)) {
        final s = _songs[i];
        if (!files.containsKey(s.id) || _onPhone.contains(s.id) || (i == cur && !includeCurrent)) continue;
        final wasPlaying = i == cur && player.playing;
        await player.removeAudioSourceAt(i);
        await _put(i, [_source(s)]);
        if (i == cur) {
          if (_fadeFrom != null) _cancelFade(); // started again in the middle of its blend: it plays on by itself
          await player.seek(Duration.zero, index: i);
        }
        if (wasPlaying) player.play();
      }
    } catch (_) {
      // the queue changed underneath; the next failure tries again
    } finally {
      _rearranging = false;
    }
  }

  /// The queue's entries in the order to set them up again. After a song failed as it played, that one ([cur]) is the last:
  /// the player loads the queue as it is as soon as that one is there, and changes to it meanwhile went wrong (the next
  /// entry was left out, and the rest then played under the wrong names).
  List<int> _entries(int? cur) {
    final last = player.playing && !_loading && player.processingState == ProcessingState.idle ? cur : null;
    return [for (var i = 0; i < _songs.length; i++) if (i != last) i, if (last != null && last < _songs.length) last];
  }

  /// The way to the server changed (a USB cable plugged in or out): songs queued to stream are set up again
  /// with the new address. The playing one carries on from where it is (unplugged, its old address is gone).
  Future<void> refreshStreams() async {
    // a blend can't carry on across it: its song changes are ignored while the queue is rebuilt (_rearranging)
    _cancelFade();
    // (while a queue is being loaded, as at start-up, the player doesn't say its place yet)
    final cur = _loading ? _restoredIndex : player.currentIndex;
    final pos = _loading ? _restoredPosition : player.position;
    // a step that never returns (the playing stream is at the old address) mustn't leave the player deaf to
    // song changes for good: they're ignored for as long as this runs. Without an answer it stops there
    const limit = Duration(seconds: 15);
    _rearranging = true;
    try {
      for (final i in _entries(cur)) {
        final s = _songs[i];
        if (_onPhone.contains(s.id)) continue; // plays from the phone either way
        final wasPlaying = i == cur && player.playing;
        await player.removeAudioSourceAt(i).timeout(limit);
        await _put(i, [_source(s)]).timeout(limit);
        if (i == cur) await player.seek(pos, index: i).timeout(limit);
        if (wasPlaying) player.play();
      }
    } catch (_) {
      // the queue changed underneath, or a step got no answer; a song that then fails is skipped as usual
    } finally {
      _rearranging = false;
      _onIndex(player.currentIndex); // a song that started meanwhile is noticed now
    }
  }

  int _errors = 0; // songs that failed one after the other, with none played in between
  int _errorRun = 0; // goes up with each failure: what an older one still has under way is dropped
  bool _recovering = false; // a song failed and what plays next is being worked out (see _broadcast)

  /// Whether the server answers right now. (A stream fails the same way for a missing file and a lost connection.)
  Future<bool> _serverAnswers() async {
    try {
      await container.read(clientProvider)?.call('ping', const {}, null, const Duration(seconds: 6));
      return container.read(clientProvider) != null;
    } on SubsonicException catch (e) {
      return e.code != 0;
    } catch (_) {
      return false;
    }
  }

  /// After a song failed: play it from the phone if it's downloaded, else the next one that can play
  /// (with the server away, only downloaded songs can: the queue isn't skipped through for that).
  Future<void> _skipToPlayable() async {
    if (!player.playing) return; // paused: it stays there, and Play tries it again
    var cur = player.currentIndex;
    if (cur == null || cur >= _songs.length) {
      if (radioStation != null) playerNotices.add("${radioStation!.name} isn't answering right now");
      return player.pause();
    }
    final s = _songs[cur], at = player.position, run = ++_errorRun;
    // paused, or on to something else meanwhile
    bool dropped() =>
        run != _errorRun || !player.playing || _loading || _held || player.processingState != ProcessingState.idle;
    _recovering = true;
    if (container.read(downloadsProvider).files.containsKey(s.id) && !_onPhone.contains(s.id)) {
      await useDownloadedFiles(includeCurrent: true);
      player.play();
      return;
    }
    if (isAudiobookId(s.id)) {
      if (await bookMoved(s.id)) {
        if (player.playing) player.play();
        return;
      }
      if (dropped()) return;
      // a book doesn't go on without one of its parts (and Audiobookshelf being away would lose your place)
      playerNotices.add("Couldn't play \"${s.title}\"");
      return player.pause();
    }
    var away = container.read(offlineProvider);
    if (!away && !_onDevice(s)) {
      container.read(serverReachableProvider.notifier).suspect();
      away = !await _serverAnswers();
      if (dropped()) return;
      if (away) {
        // often gone for a moment only (from Wi-Fi to mobile data): then the song isn't to blame, and goes on
        await Future<void>.delayed(const Duration(seconds: 3));
        if (dropped()) return;
        away = !await _serverAnswers();
        if (dropped()) return;
        if (!away && ++_errors < 6) return player.seek(at);
      }
    }
    await useDownloadedFiles();
    if (dropped()) return;
    cur = player.currentIndex ?? cur; // (the queue may have changed around it)
    if (cur < _songs.length && _songs[cur].id != s.id) return player.seek(Duration.zero, index: cur); // it was taken out
    final late = _waited > _neverCame;
    if (!away && !late && at < const Duration(seconds: 5) && _tryConverted(s)) {
      _rearranging = true;
      try {
        await player.removeAudioSourceAt(cur);
        await _put(cur, [_source(s)]);
        return await player.seek(Duration.zero, index: cur);
      } finally {
        _rearranging = false;
      }
    }
    if (!away || _onDevice(s)) {
      if ((_errors += late ? 3 : 1) >= 6) {
        // it isn't these songs (the server's music drive is gone, say): not through the whole queue
        _errors = 0;
        playerNotices.add("Couldn't play these songs right now");
        return player.pause();
      }
      playerNotices.add("Couldn't play \"${s.title}\", skipped it");
      if (!away) _diagnose(s);
    }
    for (var i = cur + 1; i < _songs.length; i++) {
      if (!away || _onDevice(_songs[i])) {
        await player.seek(Duration.zero, index: i);
        return;
      }
    }
    await player.pause();
    if (away) playerNotices.add("Can't reach your server, and nothing else in the queue is downloaded");
  }

  /// The server answers but a song won't play: ask it why, and say so plainly (a banner over the player).
  Future<void> _diagnose(Song s) async {
    if (isPodcastId(s.id) || s.isLookup || isLocalFileId(s.id)) return; // not the server's to explain
    final why = await container.read(clientProvider)?.streamProblem(s.id);
    if (why == null) return;
    final w = why.toLowerCase();
    serverTrouble.value = w.contains('input/output') || w.contains('i/o error')
        ? "Your server can't read its music drive right now (a USB drive may have disconnected). "
              'Downloaded songs still play.'
        : w.contains('no such file') || w.contains('not found')
        ? 'Some songs are missing on your server (moved or deleted). A library rescan may help.'
        : 'Your server had trouble playing a song: $why';
  }

  // ── Podcasts ──
  /// Play an episode (and [then] after it), from where you stopped last time.
  Future<void> playEpisode(PodcastEpisode e, {List<PodcastEpisode> then = const []}) async {
    if (player.playing) _savePodcast(); // it may be the one playing (paused, its place was saved then)
    var place = e;
    final mine = episodePlaces()[e.id];
    if (mine != null && mine.position != e.position) {
      // heard here since: the page it was tapped on still has the place from when it loaded
      final run = ++_episodeRun, gen = _queueGen;
      final now = await _serverPlace(e.id);
      if (run != _episodeRun || gen != _queueGen) return; // something else was picked meanwhile
      place = now != null && serverPlaceWins(mine, now.position)
          ? now
          : PodcastEpisode(id: e.id, duration: e.duration, position: mine.position, played: mine.played);
    }
    for (final x in then) {
      if (x.inProgress) episodePlaceSeen(x.id, x.position);
    }
    // (loaded at that place: its start isn't heard first, and Play goes there too when it couldn't be loaded)
    final playing = playSongs(
      [e.toSong(), ...then.where((x) => x.id != e.id).map((x) => x.toSong())],
      position: place.inProgress ? Duration(milliseconds: place.position) : null,
    );
    _placeKnown = null; // it's what the page says, which may have been open for long
    await playing;
  }

  int _episodeRun = 0;

  /// The episode as the server has it now, with your place (null: it can't say).
  Future<PodcastEpisode?> _serverPlace(String id) async {
    if (container.read(offlineProvider)) return null;
    try {
      return await container.read(clientProvider)?.podcastEpisode(id).timeout(const Duration(seconds: 3));
    } catch (_) {
      return null;
    }
  }

  // ── Your place, when you've gone on with an episode or a book on another device ──
  // A place played here goes over the server's only once that one is known: else a queue left on this device for a
  // day, or an episode that starts in the queue, would put you back everywhere.
  (String, Future<bool>)? _askingPlace;
  DateTime? _pausedAt;
  int _seeks = 0; // goes up with each place you choose yourself

  /// What a place is kept for: the episode, or the whole book when it's one of its files.
  static String _placeKey(String songId) => bookIdOf(songId) ?? songId;

  void _unknowPlace() => _placeKnown = _podActive = null;

  /// Asks the server for your place in [s] (the song you're on), and goes there when you've gone on with it on another
  /// device. False while that isn't known: then what's played here stays on this device.
  Future<bool> _knowPlace(Song s) {
    final key = _placeKey(s.id);
    if (_placeKnown == key) return Future.value(true);
    final asking = _askingPlace;
    if (asking != null && asking.$1 == key) return asking.$2;
    final answer = _askPlace(s, key);
    _askingPlace = (key, answer);
    return answer.whenComplete(() {
      if (identical(_askingPlace?.$2, answer)) _askingPlace = null;
    });
  }

  Future<bool> _askPlace(Song s, String key) async {
    final gen = _queueGen, seeks = _seeks, book = isAudiobookId(s.id);
    final at = _held ? _restoredPosition : player.position;
    final here = book ? ((bookSecond(s.id, at) ?? 0) * 1000).round() : at.inMilliseconds;
    final kept = episodePlaces(books: book)[key];
    int there;
    bool over;
    if (book) {
      final b = await bookNow(s.id);
      if (b == null) return false;
      (there, over) = ((b.position * 1000).round(), b.finished);
    } else {
      final c = container.read(clientProvider);
      if (c == null || container.read(offlineProvider)) return false;
      PodcastEpisode? e;
      try {
        e = await c.podcastEpisode(s.id).timeout(const Duration(seconds: 10));
      } catch (e) {
        if (nothingKnown(e)) return false; // (else an older server that can't say)
      }
      (there, over) = (e?.position ?? 0, e?.played ?? false);
    }
    final cur = currentSong;
    if (cur == null || _placeKey(cur.id) != key || gen != _queueGen) return false; // on to something else meanwhile
    if (_placeKnown == key) return true;
    final since = _podSince;
    final played = _podActive == key && since != null ? clock.now().difference(since) : Duration.zero;
    if (over) {
      // heard to its end on another device: it stays so until you're really listening to it again
      if (played < const Duration(minutes: 1)) return false;
    } else {
      // still where this device put it: you went to another place yourself, or heard more here. Else another one moved it
      final elsewhere = kept != null && kept.sent ? there != kept.position : there > here;
      if (elsewhere && there > 0 && (there - here).abs() > 10000) {
        // The server was away when you started: you're in the middle of listening now. Neither jumps, and yours isn't
        // told while it's behind
        if (played > const Duration(seconds: 25)) return false;
        if (seeks == _seeks) {
          keepEpisodePlace(key, EpisodePlace(there, at: DateTime.now().millisecondsSinceEpoch, sent: true), book: book);
          await _toPlace(there, book);
        }
      }
    }
    _placeKnown = key;
    return true;
  }

  /// Goes to a place (ms) in the episode or the book you're on.
  Future<void> _toPlace(int ms, bool book) async {
    var i = _at ?? 0;
    var to = Duration(milliseconds: ms);
    if (book) {
      final spot = bookSpot(ms / 1000);
      if (spot == null) return;
      i = _songs.indexWhere((x) => x.id == spot.$1);
      if (i < 0) return;
      to = spot.$2;
    }
    if (_held) {
      _restoredIndex = i;
      _restoredPosition = to;
      return _heldChanged();
    }
    if (i == player.currentIndex) {
      await player.seek(to);
      _castSeek(to);
    } else {
      _userMoved(i > (player.currentIndex ?? 0));
      await player.seek(to, index: i);
    }
    await _saveQueue();
  }

  Future<void> _savePodcast() async {
    final s = currentSong;
    if (s == null || !isPodcastId(s.id) || _podActive != _placeKey(s.id)) return; // not played here yet: leave it alone
    final now = _podSavedAt = DateTime.now();
    final known = _placeKnown == _podActive || await _knowPlace(s);
    if (currentSong?.id != s.id) return; // on to something else, or another part of the book
    if (isAudiobookId(s.id)) {
      // kept on Audiobookshelf, which doesn't need your music server (offline here means that one is away)
      return known ? saveBookPlace(s.id, player.position) : holdBookPlace(s.id, player.position);
    }
    final c = container.read(clientProvider);
    if (c == null) return;
    final pos = player.position.inMilliseconds;
    final len = (player.duration ?? Duration(seconds: s.duration ?? 0)).inMilliseconds;
    final played = len > 0 && pos >= len * 0.95;
    if (played ? _podDone == s.id : pos <= 5000) return;
    _podDone = played ? s.id : null;
    final place = EpisodePlace(played ? 0 : pos, played: played, at: now.millisecondsSinceEpoch);
    keepEpisodePlace(s.id, place);
    if (!known || anonymous || container.read(offlineProvider)) return; // told when the server is back (_sendPlaces)
    await _sendPlace(c, s.id, place);
  }

  /// Tells the server your place in an episode.
  Future<void> _sendPlace(SubsonicClient c, String id, EpisodePlace place) async {
    try {
      if (place.played) {
        await c.podcastProgress(id, played: true);
        // remembered, so the phone's copy can go after a week (see cleanPlayedEpisodes)
        final done = (jsonDecode(prefs.getString('podcastDone') ?? '{}') as Map).cast<String, dynamic>();
        done[id] = place.at;
        await prefs.setString('podcastDone', jsonEncode(done));
      } else {
        await c.podcastProgress(id, positionMs: place.position);
      }
      episodePlaceSent(id, place);
    } on SubsonicException catch (e) {
      if (e.code == 70) keepEpisodePlace(id, null); // the server doesn't have it any more
    } catch (_) {}
  }

  bool _sendingPlaces = false;

  /// Places in episodes that the server couldn't be told (it was away) are sent now. A place further on, from
  /// another device meanwhile, stays.
  Future<void> _sendPlaces() async {
    final c = container.read(clientProvider);
    if (c == null || _sendingPlaces) return;
    _sendingPlaces = true;
    try {
      for (final id in [for (final e in episodePlaces().entries) if (!e.value.sent) e.key]) {
        PodcastEpisode? there;
        try {
          there = await c.podcastEpisode(id);
        } on SubsonicException catch (e) {
          if (e.code == 0) return; // no answer: the next time. (Else an older server that can't say)
        }
        if (container.read(clientProvider) != c) return; // on to another server
        final mine = episodePlaces()[id];
        if (mine == null || mine.sent) continue; // told meanwhile
        there != null && serverPlaceWins(mine, there.position)
            ? keepEpisodePlace(id, null) // (a queue left at the place here is then behind: _knowPlace)
            : await _sendPlace(c, id, mine);
      }
    } catch (_) {
      // no answer: the next time
    } finally {
      _sendingPlaces = false;
    }
  }

  // ── Mixes ──
  /// Song radio (like Spotify's): the song, then songs that sound like it; it never runs out.
  Future<bool> songRadio(Song seed) async {
    final c = container.read(clientProvider);
    if (c == null) return false;
    final no = notForMe();
    final similar = (await c.similarSongs(seed.id, count: 60))
        .where((s) => s.id != seed.id && (!s.isLookup || autoGet) && !no.blocks(s))
        .toList();
    if (similar.isEmpty) return false;
    similar.shuffle();
    await playSongs([seed, ...similar.take(40)], radio: seed);
    return true;
  }

  // ── Keeping the music going: song radio and autoplay ──
  /// Runs whenever the song or the queue changes. A song radio keeps growing with songs like its song;
  /// otherwise, when what you chose is about to run out, autoplay lines up a few songs like the last ones.
  Future<void> _keepGoing() async {
    final i = player.currentIndex;
    // (nothing is added to a queue the player is being given: it'd hold those songs twice, or not at all)
    if (_autoFilling || _loading || i == null || i >= _songs.length || radioStation != null) return;
    if (player.loopMode != LoopMode.off) return; // repeating: the queue never runs out
    if (isPodcastId(_songs[i].id)) return;
    final radio = radioSeed;
    final ahead = _songs.length - 1 - i;
    if (radio != null) {
      if (ahead > 2) return;
    } else {
      if (!_settings.autoplay) return;
      final chosenAhead = _songs.skip(i + 1).where((s) => !_autoplay.contains(s.id)).length;
      if (chosenAhead > 1 || ahead - chosenAhead >= 3) return; // still yours to play, or enough lined up
    }
    final gen = _queueGen;
    _autoFilling = true;
    try {
      final picks = await _nextPicks(radio != null ? 15 : 5, radio: radio);
      // something else started playing meanwhile: these were for the old queue
      if (picks.isEmpty || gen != _queueGen || radioSeed != radio || _songs.isEmpty || _loading) return;
      if (radio == null && !_settings.autoplay) return;
      final have = _songs.map((s) => s.id).toSet();
      final add = picks.where((s) => have.add(s.id)).map(_hearted).toList();
      if (add.isEmpty) return;
      _autoUsed.addAll(add.map((s) => s.id));
      if (radio == null) {
        _autoplay.addAll(add.map((s) => s.id));
      } else {
        _original?.addAll(add); // a radio's songs are the radio itself
      }
      final ended = player.processingState == ProcessingState.completed && player.currentIndex == _songs.length - 1;
      final next = _songs.length;
      _songs.addAll(add);
      await _put(null, add.map(_source).toList());
      _broadcastQueue();
      _scheduleSave();
      if (ended && !_extras.sleepAfterTrack && !_asleep) {
        // the last song finished before these were ready: carry on with them
        await player.seek(Duration.zero, index: next);
        player.play();
      }
    } catch (_) {
      // a failed fetch: tried again when the song changes, or when the queue ends
    } finally {
      _autoFilling = false;
      if (gen != _queueGen) _keepGoing(); // a new queue came while fetching for the old one
    }
  }

  /// The queue ran out anyway (the songs weren't ready in time): fetch them now; they start when they come.
  /// Nothing came: it stops there (paused; else the player stays "playing" at the end, keeping the
  /// notification up and saving forever). Songs that arrive later still start by themselves.
  void _continueAfterEnd() {
    player.pause();
    if (player.currentIndex == _songs.length - 1) _keepGoing();
  }

  /// Take autoplay's songs that haven't played yet out of the queue (switched off, or shuffle changed).
  Future<void> _dropAutoplay() async {
    final held = _held;
    final cur = _at ?? -1;
    if (!_songs.skip(cur + 1).any((s) => _autoplay.contains(s.id))) return;
    _rearranging = true;
    try {
      for (var k = _songs.length - 1; k > cur; k--) {
        if (_autoplay.remove(_songs[k].id)) {
          _songs.removeAt(k);
          if (!held) await player.removeAudioSourceAt(k);
        }
      }
    } finally {
      _rearranging = false;
    }
    if (held) return _heldChanged();
    _onIndex(player.currentIndex);
    _broadcastQueue();
    _scheduleSave();
  }

  /// The next songs for autoplay (or a song radio): seeded from the last few songs played, mixed from
  /// sound-alikes, similar artists, the genre, your favourites and frequent plays, and a little discovery.
  /// Offline (or when the server isn't answering), only downloaded songs.
  Future<List<Song>> _nextPicks(int n, {Song? radio}) async {
    final c = container.read(clientProvider);
    final i = min(player.currentIndex ?? 0, _songs.length - 1);
    final played = [..._history];
    if (played.isEmpty || played.last.id != _songs[i].id) played.add(_songs[i]);
    // seeds from this queue only (a song from search follows that song, not what played before it); a queue
    // restored at start-up has no history yet, so the songs up to the playing one stand in
    final mine = _queueHistory.isNotEmpty ? [..._queueHistory] : _songs.take(i + 1).toList();
    if (mine.isEmpty || mine.last.id != _songs[i].id) mine.add(_songs[i]);
    var seeds = chooseSeeds(mine);
    if (radio != null) seeds = [radio, ...seeds.where((s) => s.id != radio.id).take(1)];
    final recent = [...played, ..._songs.skip(i + 1)];
    final exclude = {..._songs.map((s) => s.id), ..._recentIds, ..._autoUsed};
    final genres = {for (final s in seeds) if (s.genre.isNotEmpty) s.genre};
    final weights = radio != null ? radioWeights : autoplayWeights;

    // [loose]: a small library (or few downloads) may have nothing left that wasn't played lately; then only
    // the queue and the last few songs are off limits
    List<Song> pick((List<AutoCandidate>, Set<String>) from, {bool loose = false}) => pickAutoplay(
      candidates: from.$1.where((x) => canPlay(x.song)).toList(),
      allowLookup: autoGet,
      n: n,
      recent: recent,
      exclude: loose ? {..._songs.map((s) => s.id), ..._history.map((s) => s.id)} : exclude,
      excludeKeys: loose ? const {} : {..._recentKeys},
      skips: _skips,
      seedGenres: genres,
      relatedArtists: from.$2,
      weights: weights,
    ).map((x) => x.song).toList();

    // most fitting first; loosening "not played lately" only when nothing new is left anywhere
    final sets = <(List<AutoCandidate>, Set<String>)>[];
    var picks = const <Song>[];
    if (c != null && !container.read(offlineProvider)) {
      // includes some of anything from your library: when nothing like it is new any more, those come
      sets.add(await _onlineCandidates(c, seeds));
      picks = pick(sets.last);
    }
    if (picks.isEmpty) {
      sets.add(await _offlineCandidates(seeds));
      picks = pick(sets.last);
    }
    for (final set in sets) {
      if (picks.isNotEmpty) break;
      picks = pick(set, loose: true);
    }
    if (picks.isNotEmpty && radio == null && seeds.isNotEmpty) autoplaySeed = seeds.first;
    return picks;
  }

  static Future<T> _safe<T>(Future<T> f, T empty) async {
    try {
      return await f.timeout(const Duration(seconds: 20));
    } catch (_) {
      return empty;
    }
  }

  Future<(List<AutoCandidate>, Set<String>)> _onlineCandidates(SubsonicClient c, List<Song> seeds) async {
    final main = seeds.firstOrNull;
    final related = {for (final s in seeds) artistKey(s)};
    final similar = Future.wait([for (final s in seeds) _safe(c.similarSongs(s.id, count: 25), const <Song>[])]);
    final info = main == null || main.artistId.isEmpty
        ? Future.value(const ArtistInfo())
        : _safe(c.artistInfo(main.artistId), const ArtistInfo());
    final genre = main == null || main.genre.isEmpty
        ? Future.value(const <Song>[])
        : _safe(c.randomSongs(size: 40, genre: main.genre), const <Song>[]);
    final favs = _favourites(), freq = _frequent(c);
    final any = _safe(c.randomSongs(size: 40), const <Song>[]);

    final out = <AutoCandidate>[];
    for (final l in await similar) {
      for (final (k, s) in l.indexed) {
        out.add(AutoCandidate(s, AutoSource.soundAlike, k));
      }
    }
    // similar artists (Last.fm through the server; AudioMuse when that has nothing), a few of their songs
    var artists = (await info).similar.where((a) => a.name.isNotEmpty).toList();
    if (artists.isEmpty && main != null) {
      artists = await _safe(container.read(aiProvider)?.similarArtists(main.artist) ?? Future.value(const <Artist>[]),
          const <Artist>[]);
    }
    related.addAll(artists.map((a) => artistKey(Song(id: '', title: '', artist: a.name))));
    final some = (artists.take(8).toList()..shuffle()).take(3).toList();
    final theirs = await Future.wait([for (final a in some) _artistSongs(c, a)]);
    for (final l in theirs) {
      for (final (k, s) in l.indexed) {
        out.add(AutoCandidate(s, AutoSource.similarArtist, k));
      }
    }
    for (final (k, s) in (await genre).indexed) {
      // songs you've played before fit; never-played ones are the discovery part
      out.add(AutoCandidate(s, (s.playCount ?? 0) > 0 ? AutoSource.genre : AutoSource.discovery, k));
    }
    for (final (k, s) in (await favs).indexed) {
      out.add(AutoCandidate(s, AutoSource.favourite, k));
    }
    for (final (k, s) in (await freq).indexed) {
      out.add(AutoCandidate(s, AutoSource.frequent, k));
    }
    for (final (k, s) in (await any).indexed) {
      out.add(AutoCandidate(s, AutoSource.anything, k));
    }
    return (out, related);
  }

  /// A few songs by an artist: their top songs, else one of their albums.
  Future<List<Song>> _artistSongs(SubsonicClient c, Artist a) async {
    final top = await _safe(c.topSongs(a.name, count: 10), const <Song>[]);
    if (top.isNotEmpty || a.id.isEmpty) return top;
    final repo = container.read(repoProvider);
    final full = await _safe(repo.artist(a.id), null as Artist?);
    final albums = [...?full?.albums.where((x) => !x.isLookup)]..shuffle();
    if (albums.isEmpty) return const [];
    final album = await _safe(repo.album(albums.first.id), null as Album?);
    return [...?album?.songs]..shuffle();
  }

  Future<List<Song>> _favourites() async {
    final c = _favCache;
    if (c != null && DateTime.now().difference(c.$1) < const Duration(minutes: 15)) return c.$2;
    final songs = (await _safe(container.read(repoProvider).starred(), null as SearchResult?))?.songs ?? const <Song>[];
    final mixed = [...songs]..shuffle();
    _favCache = (DateTime.now(), mixed);
    return mixed;
  }

  /// What you've played most this month (this year when the month is quiet), from your listening stats.
  Future<List<Song>> _frequent(SubsonicClient c) async {
    final cached = _freqCache;
    if (cached != null && DateTime.now().difference(cached.$1) < const Duration(hours: 1)) return cached.$2;
    var songs = <Song>[];
    for (final period in ['month', 'year']) {
      final st = await _safe(c.listeningStats(period), null as ListeningStats?);
      songs = [for (final (s, _) in st?.songs ?? const <(Song, int)>[]) if (!s.isLookup) s];
      if (songs.length >= 10) break;
    }
    _freqCache = (DateTime.now(), songs);
    return songs;
  }

  /// From downloaded songs only: same artists and genre first, then favourites, most played and the rest.
  Future<(List<AutoCandidate>, Set<String>)> _offlineCandidates(List<Song> seeds) async {
    final files = container.read(downloadsProvider).files;
    final all = [
      for (final (s, _, _) in await _safe(container.read(dbProvider).downloads(), const <(Song, String, int)>[]))
        if (files.containsKey(s.id) && !isPodcastId(s.id)) s,
    ]..shuffle();
    final artists = {for (final s in seeds) artistKey(s)};
    final genres = {for (final s in seeds) if (s.genre.isNotEmpty) s.genre.toLowerCase()};
    final frequent = [...all.where((s) => (s.playCount ?? 0) > 0)]
      ..sort((a, b) => (b.playCount ?? 0).compareTo(a.playCount ?? 0));
    final out = <AutoCandidate>[];
    for (final (k, s) in all.indexed) {
      final source = artists.contains(artistKey(s))
          ? AutoSource.similarArtist
          : genres.contains(s.genre.toLowerCase())
          ? AutoSource.genre
          : s.starred
          ? AutoSource.favourite
          : AutoSource.anything;
      out.add(AutoCandidate(s, source, k));
    }
    for (final (k, s) in frequent.take(50).indexed) {
      out.add(AutoCandidate(s, AutoSource.frequent, k));
    }
    return (out, artists);
  }

  // ── Listening history and skips (for autoplay's choices) ──
  List<String>? _recentIdsCache;
  List<String> get _recentIds => _recentIdsCache ??= prefs.getStringList('recentPlayed') ?? [];
  List<String>? _recentKeysCache;
  List<String> get _recentKeys => _recentKeysCache ??= prefs.getStringList('recentPlayedKeys') ?? [];

  void _played(Song s) {
    _history.add(s);
    if (_history.length > 30) _history.removeAt(0);
    _queueHistory.add(s);
    if (_queueHistory.length > 30) _queueHistory.removeAt(0);
    if (isPodcastId(s.id) || _private) return; // private: autoplay doesn't remember it
    final ids = _recentIds
      ..remove(s.id)
      ..add(s.id);
    if (ids.length > 300) ids.removeRange(0, ids.length - 300);
    prefs.setStringList('recentPlayed', ids);
    final key = songKey(s);
    final keys = _recentKeys
      ..remove(key)
      ..add(key);
    if (keys.length > 300) keys.removeRange(0, keys.length - 300);
    prefs.setStringList('recentPlayedKeys', keys);
  }

  void _countSkip(String id) {
    if (_private) return;
    _skips.skipped(id);
    prefs.setString('skipStats', jsonEncode(_skips.toJson()));
  }

  void _countPlay(String id) {
    if (_private) return;
    _skips.played(id);
    prefs.setString('skipStats', jsonEncode(_skips.toJson()));
  }

  // ── Shuffle and smart shuffle ──
  /// What the shuffle buttons on album / playlist pages start: the last kind picked in the player.
  bool get smartShufflePreferred => prefs.getBool('smartShuffle') ?? false;

  void _resetShuffle() {
    _shuffleKind = ShuffleKind.off;
    _original = null;
    _suggested.clear();
    _pickPool.clear();
    playContext = null;
    playSource = null;
    _rebroadcast();
  }

  void _rebroadcast() => _broadcast(player.playbackEvent);

  /// Switch between off, shuffle and smart shuffle without interrupting the song that's playing.
  Future<void> setShuffleKind(ShuffleKind k) async {
    if (k != ShuffleKind.off) prefs.setBool('smartShuffle', k == ShuffleKind.smart);
    final i = _at;
    if (k == _shuffleKind || _songs.isEmpty || i == null || i >= _songs.length) {
      _shuffleKind = k;
      _rebroadcast();
      return;
    }
    await _dropAutoplay(); // autoplay's songs follow the new order; they're lined up again after it
    if (i >= _songs.length) return;
    final cur = _songs[i];
    // Next in queue (the songs you added) isn't shuffled or unshuffled: it stays right after the playing song
    final mine = _songs.sublist(i + 1, _queuedEndAfter(i));
    final mineIds = {for (final s in mine) s.id};
    if (k == ShuffleKind.off) {
      // back to the original order, continuing from the song that's playing; picks leave the queue
      final orig = (_original ?? _songs.where((s) => !_suggested.contains(s.id)).toList())
          .where((s) => !mineIds.contains(s.id))
          .toList();
      final at = orig.indexWhere((s) => s.id == cur.id);
      _suggested.removeWhere((id) => id != cur.id);
      _original = null;
      _pickPool.clear();
      _shuffleKind = k;
      await _replaceAround(
        i,
        at >= 0 ? orig.sublist(0, at) : const [],
        [...mine, ...(at >= 0 ? orig.sublist(at + 1) : orig)],
      );
    } else if (_shuffleKind == ShuffleKind.off) {
      // a fresh shuffle of everything except the song that's playing (and the songs you added)
      _original = [..._songs];
      final rest = [..._songs.sublist(0, i), ..._songs.sublist(i + 1 + mine.length)]..shuffle();
      _shuffleKind = k;
      await _replaceAround(i, const [], [...mine, ...rest]);
    } else if (k == ShuffleKind.on) {
      _shuffleKind = k;
      await _removePicks();
    } else {
      _shuffleKind = k; // shuffle → smart: same order, picks get added
    }
    _rebroadcast();
    if (_held) return; // nothing is added to a queue the player doesn't hold yet
    if (k == ShuffleKind.smart) {
      _smartNoticeShown = false;
      _smartFill();
    }
    _keepGoing();
  }

  /// Replace everything around the playing song (index [i]) with [before] and [after]; it keeps playing.
  Future<void> _replaceAround(int i, List<Song> before, List<Song> after) async {
    final cur = _songs[i];
    if (_held) {
      _songs
        ..clear()
        ..addAll(before.map(_hearted))
        ..add(cur)
        ..addAll(after.map(_hearted));
      _restoredIndex = before.length;
      return _heldChanged();
    }
    _rearranging = true;
    try {
      if (i + 1 < _songs.length) await player.removeAudioSourceRange(i + 1, _songs.length);
      if (i > 0) await player.removeAudioSourceRange(0, i);
      if (before.isNotEmpty) await _put(0, before.map(_source).toList());
      if (after.isNotEmpty) await _put(null, after.map(_source).toList());
      _songs
        ..clear()
        ..addAll(before.map(_hearted))
        ..add(cur)
        ..addAll(after.map(_hearted));
      _lastSongId = cur.id;
    } finally {
      _rearranging = false;
    }
    _onIndex(player.currentIndex); // the song may have ended while the queue was rebuilt
    _broadcastQueue();
    _rebroadcast();
    _scheduleSave();
  }

  /// Take smart-shuffle picks out of the queue (but not the one playing).
  Future<void> _removePicks() async {
    final held = _held;
    final cur = _at ?? -1;
    _rearranging = true;
    try {
      for (var k = _songs.length - 1; k >= 0; k--) {
        if (k != cur && _suggested.contains(_songs[k].id)) {
          _songs.removeAt(k);
          if (!held) await player.removeAudioSourceAt(k);
          if (held && k < cur) _restoredIndex--;
        }
      }
    } finally {
      _rearranging = false;
    }
    if (held) {
      _suggested.removeWhere((id) => id != currentSong?.id);
      _pickPool.clear();
      return _heldChanged();
    }
    _onIndex(player.currentIndex);
    final now = player.currentIndex;
    _suggested.removeWhere((id) => now == null || now >= _songs.length || _songs[now].id != id);
    _pickPool.clear();
    if (now != null && now < _songs.length) {
      _lastSongId = _songs[now].id;
    }
    _broadcastQueue();
    _scheduleSave();
  }

  /// Keeps smart-shuffle picks lined up ahead: one after every three songs of the list.
  Future<void> _smartFill() async {
    if (_shuffleKind != ShuffleKind.smart || _filling || _loading || _songs.isEmpty) return;
    final c = container.read(clientProvider);
    if (c == null || container.read(offlineProvider)) {
      if (!_smartNoticeShown) {
        _smartNoticeShown = true;
        playerNotices.add("Smart shuffle needs the server, so this is a normal shuffle for now");
      }
      return;
    }
    (int, int) where() {
      final i = min(player.currentIndex ?? 0, _songs.length - 1);
      var last = max(i, _queuedEndAfter(i) - 1); // never among the songs you added (Next in queue)
      for (var k = _songs.length - 1; k > i; k--) {
        if (_suggested.contains(_songs[k].id)) {
          last = k;
          break;
        }
      }
      return (i, last);
    }

    var (i, last) = where();
    bool plain(Song s) => !_suggested.contains(s.id) && !_autoplay.contains(s.id);
    final plainAfter = _songs.skip(last + 1).where(plain).length;
    if (plainAfter < 3 || last - i > 12) return;
    _filling = true;
    try {
      final picks = await _smartPicks(6);
      if (_shuffleKind != ShuffleKind.smart || picks.isEmpty || _loading) return;
      (i, last) = where(); // the queue may have moved on while fetching
      var pos = last + 1;
      {
        for (final p in picks) {
          var plainCount = 0;
          while (pos < _songs.length && plainCount < 3) {
            if (plain(_songs[pos])) plainCount++;
            pos++;
          }
          if (plainCount < 3) {
            _pickPool.insert(0, p); // no room yet; use it later
            continue;
          }
          _songs.insert(pos, _hearted(p));
          _suggested.add(p.id);
          _usedPicks.add(p.id);
          await _put(pos, [_source(p)]);
          pos++;
        }
      }
      _broadcastQueue();
      _scheduleSave();
    } catch (_) {
      // a failed fetch just means no picks this time
    } finally {
      _filling = false;
    }
  }

  /// Songs that sound like the list: sound-alikes of a few random songs from it, mixed, one per artist.
  Future<List<Song>> _smartPicks(int n) async {
    final c = container.read(clientProvider);
    final base = (_original ?? _songs)
        .where((s) => !_suggested.contains(s.id) && !_autoplay.contains(s.id) && !s.isLookup && !isLocalFileId(s.id))
        .toList();
    if (c == null || base.isEmpty) return const [];
    final inQueue = _songs.map((s) => s.id).toSet();
    final hidden = _hiddenPicks(playContext?.key ?? '');
    final no = notForMe();
    bool ok(Song s) =>
        !s.isLookup && !inQueue.contains(s.id) && !_usedPicks.contains(s.id) && !hidden.contains(s.id) && canPlay(s) &&
        !no.blocks(s);
    _pickPool.removeWhere((s) => !ok(s));
    if (_pickPool.length < n) {
      final seeds = ([...base]..shuffle()).take(4).toList();
      final lists = await Future.wait(
        seeds.map((s) => c.similarSongs(s.id, count: 20).catchError((_) => const <Song>[])),
      );
      final seen = {for (final s in _pickPool) s.id};
      for (var r = 0; r < 20; r++) {
        for (final l in lists) {
          if (r < l.length && ok(l[r]) && seen.add(l[r].id)) _pickPool.add(l[r]);
        }
      }
    }
    final out = <Song>[];
    final artists = <String>{};
    for (final s in [..._pickPool]) {
      if (out.length >= n) break;
      if (artists.add(s.artist.toLowerCase())) {
        out.add(s);
        _pickPool.remove(s);
      }
    }
    return out;
  }

  Set<String> _hiddenPicks(String key) {
    try {
      final m = jsonDecode(prefs.getString('smartShuffleHidden') ?? '{}') as Map<String, dynamic>;
      return {...((m[key] as List?) ?? const []).map((e) => '$e')};
    } catch (_) {
      return {};
    }
  }

  /// Keep a smart-shuffle pick: it becomes part of the list. Saved into the playlist (or liked songs) it came
  /// from; returns what happened, or null when the app should ask which playlist.
  Future<String?> keepSuggestion(Song s) async {
    final ctx = playContext;
    final c = container.read(clientProvider);
    String? done;
    if (c != null && ctx?.kind == 'playlist') {
      await c.updatePlaylist(ctx!.id, add: [s.id]);
      done = 'Added to ${ctx.name}';
    } else if (c != null && ctx?.kind == 'starred') {
      await c.star(id: s.id);
      container.read(heartsProvider.notifier).set(s.id, true);
      updateSong(s.copyWith(starred: true));
      done = 'Added to Liked songs';
    }
    markKept(s);
    return done;
  }

  /// The pick is part of the list now (no sparkle; it stays when shuffle is switched off).
  void markKept(Song s) {
    if (_suggested.remove(s.id)) _original?.add(s);
    _broadcastQueue();
    _scheduleSave();
  }

  /// Drop a pick: it leaves the queue and isn't suggested for this list again.
  Future<void> dropSuggestion(Song s) async {
    final key = playContext?.key ?? '';
    try {
      final m = jsonDecode(prefs.getString('smartShuffleHidden') ?? '{}') as Map<String, dynamic>;
      final l = [...((m[key] as List?) ?? const []).map((e) => '$e'), s.id];
      m[key] = l.length > 500 ? l.sublist(l.length - 500) : l;
      if (m.length > 200) m.remove(m.keys.first);
      prefs.setString('smartShuffleHidden', jsonEncode(m));
    } catch (_) {}
    final idx = _songs.indexWhere((x) => x.id == s.id);
    if (idx < 0) return;
    if (idx == player.currentIndex && player.hasNext) await player.seekToNext();
    await removeQueueItemAt(idx);
    _smartFill();
  }

  // ── Track change: metadata, ReplayGain, scrobbling, radio ──
  /// Runs when the playing song changes. (The player repeats the same index with every playback event,
  /// so only a real change counts.)
  void _onIndex(int? i) {
    if (_rearranging || i == null || i >= _songs.length) return;
    if (_held && i != _restoredIndex) return; // held elsewhere: the player's place is an older one
    final s = _songs[i];
    if (s.id == _lastSongId) return; // same song, maybe moved by a queue edit: not a new track
    _lastSongId = s.id;
    if (_queued.remove(s.id)) _broadcastQueue(); // a song you added is playing: it leaves Next in queue
    if (s.isLookup && autoGet && fetcher.playsAtOnce(s.id)) {
      // not here yet, but the server plays it at once while it gets it: nothing to wait for
      if (_waitingFor != null) _stopWaiting();
      fetcher.want([s.id]);
    } else if (s.isLookup && autoGet) {
      _waitFor(s); // not here yet: wait for it (or skip it if it can't be had)
    } else if (_waitingFor != null) {
      _stopWaiting();
    }
    _readyNext();
    final was = _nowSong, sameQueue = _nowGen == _queueGen;
    _nowSong = s;
    _nowGen = _queueGen;
    final moved = _userMoveAt != null && DateTime.now().difference(_userMoveAt!) < const Duration(seconds: 3);
    final forward = moved && _movedForward;
    _userMoveAt = null;
    final early = was != null && _listened < Duration(seconds: min(30, (was.duration ?? 240) * 2 ~/ 5));
    if (was != null && sameQueue && forward && early && !isPodcastId(was.id)) {
      _countSkip(was.id); // skipped early: autoplay brings it less often
    }
    _played(s);
    // the song before ended by itself (not a skip, not a new queue)
    final before = i > 0 ? i - 1 : (player.loopMode == LoopMode.all ? _songs.length - 1 : null);
    final ended = was != null && sameQueue && !moved && before != null && _songs[before].id == was.id;
    if (ended) _sinceDj++;
    if (_djFor == s.id) {
      // the DJ's line for this song: said only when the song before ended by itself (not after a skip)
      final l = _djLine;
      _djFor = null;
      _djLine = null;
      if (ended && l != null && _settings.dj && _cast == null) _speak(l);
    } else {
      _stopDj();
    }
    if (ended && _extras.sleepAfterTrack) {
      _sleepAtStart(); // the queue goes on (autoplay): stop at the start of the next one
    }
    if (_fadeFrom != null) {
      // on to the song the second player is playing: the main player takes over from it. Anywhere else
      // (another song picked, a new queue that happens to start one place on): the blend is off
      _fadeFrom == i - 1 && _fadeTimer != null && _fadeNext == s.id ? _handOff() : _cancelFade();
    } else if (_handOffAt != null) {
      _cancelFade(); // moved on again while the main player was taking over: that hand-over is off
    }
    if (was != null && sameQueue && !_loading && isPodcastId(s.id) && _placeKey(was.id) != _placeKey(s.id)) _resume(s);
    mediaItem.add(_mediaItem(s));
    _rebroadcast(); // its heart and its skip buttons
    _fetchArt(s);
    _applyReplayGain();
    if (_cast != null) _castCurrent();
    _newPlay();
    _keepGoing();
    _smartFill();
    _scheduleSave();
    _reportSoon();
    _fetchMixInfo(i);
  }

  /// An episode's (or a book's) turn in the queue, which starts at 0:00: on from where you stopped. (What the server
  /// says is asked right after: [_knowPlace].)
  Future<void> _resume(Song s) async {
    _unknowPlace();
    final at = _keptPlace(s), gen = _queueGen, seeks = _seeks;
    if (at <= Duration.zero) return;
    // (a browser loads each song at its turn, and takes no place meanwhile)
    while (player.processingState == ProcessingState.loading) {
      await player.processingStateStream.firstWhere((p) => p != ProcessingState.loading);
      if (gen != _queueGen || seeks != _seeks || currentSong?.id != s.id) return;
    }
    if (at > player.position) await player.seek(at);
  }

  /// Where you stopped in an episode, as far as it's known here.
  Duration _keptPlace(Song s) => Duration(milliseconds: episodePlaces()[s.id]?.position ?? 0);

  /// The song ended and starts again by itself: Repeat one, Repeat all with one song, or the same song twice in a row
  /// in the queue. ([_onIndex] only notices another song.)
  void _onAgain(PositionDiscontinuity d) {
    if (d.reason != PositionDiscontinuityReason.autoAdvance || _rearranging || _loading || _held) return;
    final from = d.previousEvent.currentIndex, to = d.event.currentIndex;
    if (from == null || to == null || to >= _songs.length || _songs[to].id != _lastSongId) return;
    // (with Repeat all the computer's player says 0:00 at each song's end, before it's on to the next one)
    final again = to == from
        ? player.loopMode == LoopMode.one || (player.loopMode == LoopMode.all && _songs.length == 1)
        : to == from + 1 && _songs[from].id == _songs[to].id;
    if (!again || d.event.updatePosition > const Duration(seconds: 1)) return;
    _newPlay();
    if (_extras.sleepAfterTrack) _sleepAtStart();
    if (_cast != null) _castCurrent(); // it has ended on the speaker too
  }

  /// A song starts (the same one again too): how long it's heard, and what's been said about it, begins anew.
  void _newPlay() {
    _listened = Duration.zero;
    _lastTick = null;
    _submitted = null;
    _scrobbledNow = null;
    _playCounted = null;
  }

  /// "End of this song", and the next one (or the same one again) has just started: stop there.
  void _sleepAtStart() {
    player.pause();
    player.seek(Duration.zero);
    _setExtras(PlayerExtras(speed: _extras.speed));
  }

  // ── Playback reports (exact play / pause / position for other apps, e.g. the Discord status) ──
  void _reportSoon() {
    _reportTimer?.cancel();
    _reportTimer = Timer(const Duration(milliseconds: 600), _report);
  }

  Future<void> _report() async {
    if (!_reportsWork || !_settings.scrobble) return;
    final c = container.read(clientProvider);
    if (c == null || container.read(offlineProvider)) return;
    if (_private) {
      // say "stopped" once for what was showing, then nothing until the private session ends
      final was = _reportedId;
      if (was == null || _reportedState == 'stopped') return;
      try {
        await c.reportPlayback(was, state: 'stopped', positionMs: 0);
        _reportedId = null;
        _reportedState = 'stopped';
      } catch (_) {}
      return;
    }
    final s = radioStation == null ? currentSong : null;
    final ps = player.processingState;
    final ended = s == null || ps == ProcessingState.completed || ps == ProcessingState.idle;
    final id = s?.id ?? _reportedId;
    if (id == null || (s != null && (s.isLookup || isPodcastId(s.id) || isLocalFileId(s.id)))) return; // not the server's
    if (!ended && !player.playing && _reportedId != id) {
      // only lined up, never started (e.g. the first song of a queue shuffled straight away, or one restored
      // at start-up): not reported as playing. What was reported before it has stopped.
      final was = _reportedId;
      if (was == null || _reportedState == 'stopped') return;
      try {
        await c.reportPlayback(was, state: 'stopped', positionMs: 0);
        _reportedId = null;
        _reportedState = 'stopped';
      } catch (_) {}
      return;
    }
    final state = ended
        ? 'stopped'
        : !player.playing
        ? 'paused'
        : (_reportedId != id ? 'starting' : 'playing');
    if (state == 'stopped' && _reportedState == 'stopped') return;
    try {
      await c.reportPlayback(id, state: state, positionMs: player.position.inMilliseconds, rate: player.speed);
      if (state == 'starting' && player.playing) {
        await c.reportPlayback(id, state: 'playing', positionMs: player.position.inMilliseconds, rate: player.speed);
      }
      _reportedId = ended ? null : id;
      _reportedState = state;
    } on SubsonicException catch (e) {
      // an older server without playback reports: stop trying (not for passing errors like a 502)
      if (e.code == 70 || e.message.contains(' 404')) _reportsWork = false;
    } catch (_) {}
  }

  /// Counts real listening time (not seeking) and submits the play after half the song or 4 minutes.
  void _onPosition(Duration pos) {
    _fadeTick(pos);
    final now = DateTime.now();
    if (player.playing && _lastTick != null) {
      final d = now.difference(_lastTick!);
      if (d < const Duration(seconds: 2)) _listened += d;
    }
    _lastTick = now;
    if (_errors > 0 && pos > const Duration(seconds: 1) && player.processingState == ProcessingState.ready) _errors = 0;
    final s = currentSong;
    if (s != null && isPodcastId(s.id)) {
      // podcasts: keep where you are on the server (every 15 s), and mark the episode played near its end
      // (the player may still be at the place in the song before, and can't be sent to another one: [_resume])
      if (_loading || player.processingState == ProcessingState.loading) return;
      if (player.playing && _podActive != _placeKey(s.id)) {
        _podActive = _placeKey(s.id);
        _podSince = clock.now();
        _podSavedAt = null;
      }
      if (player.playing && (_podSavedAt == null || now.difference(_podSavedAt!) > const Duration(seconds: 15))) {
        _savePodcast();
      }
      return;
    }
    if (s == null) return;
    // "now playing" once the song has really started playing (not a song only lined up, e.g. the first of a
    // queue that was shuffled straight away)
    if (_scrobbledNow != s.id && player.playing && _listened >= const Duration(milliseconds: 500) &&
        _settings.scrobble && !_private && !isLocalFileId(s.id) && !container.read(offlineProvider)) {
      _scrobbledNow = s.id;
      container.read(clientProvider)?.scrobble(s.id, submission: false).catchError((_) {});
    }
    final len = Duration(seconds: s.duration ?? 240);
    final need = Duration(milliseconds: min(len.inMilliseconds ~/ 2, 240000));
    if (_playCounted != s.id && _listened >= need) {
      _playCounted = s.id;
      _countPlay(s.id); // played through: not a song you skip
    }
    // private session, or a file on this device (never sent anywhere): not even queued for later
    if (_submitted == s.id || !_settings.scrobble || _private || isLocalFileId(s.id)) return;
    if (_listened >= need) {
      _submitted = s.id;
      final c = container.read(clientProvider);
      if (c != null && !container.read(offlineProvider)) {
        c.scrobble(s.id, submission: true, time: now).catchError((Object e) {
          // no answer (the network dropped before the app noticed): kept and sent later, like an offline play
          if (e is! SubsonicException || e.code == 0) _queueOfflineScrobble(s.id, now);
        });
      } else {
        _queueOfflineScrobble(s.id, now);
      }
    }
  }

  void _queueOfflineScrobble(String id, DateTime at) {
    final list = prefs.getStringList('pendingScrobbles') ?? [];
    list.add('$id|${at.millisecondsSinceEpoch}');
    prefs.setStringList('pendingScrobbles', list);
  }

  bool _flushing = false;

  /// Plays that happened offline are sent when the server is reachable again (and when the app starts), and so
  /// are your places in episodes.
  Future<void> flushOfflineScrobbles() async {
    if (anonymous) return; // they wait until it's over
    unawaited(_sendPlaces());
    final list = prefs.getStringList('pendingScrobbles') ?? [];
    final c = container.read(clientProvider);
    if (list.isEmpty || c == null || _flushing) return; // once at a time: twice would count plays twice
    _flushing = true;
    try {
      final left = <String>[];
      for (final e in list) {
        final p = e.split('|');
        final ms = p.length == 2 ? int.tryParse(p[1]) : null;
        if (ms == null) continue; // a broken entry: drop it
        try {
          await c.scrobble(p[0], submission: true, time: DateTime.fromMillisecondsSinceEpoch(ms));
        } catch (_) {
          left.add(e);
        }
      }
      await prefs.setStringList('pendingScrobbles', stillPending(list, left, prefs.getStringList('pendingScrobbles') ?? []));
    } finally {
      _flushing = false;
    }
  }

  // ── Saving / restoring the queue ──
  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 5), _saveQueue);
  }

  /// Remember the queue and position now (before quitting).
  Future<void> saveNow() => _saveQueue();

  /// The queue from last time isn't back yet: what's saved is still the real one. (So it is on the sign-in page of a
  /// browser that can't keep the sign-in: it comes back once you've signed in again, see SafeStore.)
  bool _restoring = false;

  Future<void> _saveQueue() async {
    if (_songs.isEmpty && (_restoring || container.read(clientProvider) == null)) return;
    // a queue that couldn't load (no server at start-up, not downloaded): its place stays as it was
    final i = _held ? _restoredIndex : player.currentIndex ?? 0;
    final pos = _held ? _restoredPosition.inMilliseconds : player.position.inMilliseconds;
    prefs.setString(
      'queue',
      jsonEncode({
        'songs': _songs.map((s) => s.toJson()).toList(),
        'index': i,
        'position': pos,
        'shuffle': _shuffleKind.name,
        'repeat': player.loopMode.name,
        if (_original != null) 'original': _original!.map((s) => s.id).toList(),
        'suggested': _suggested.toList(),
        'autoplay': _autoplay.toList(),
        'queued': _queued.toList(),
        if (playContext != null) 'context': playContext!.toJson(),
        if (playSource != null) 'source': playSource,
      }),
    );
    final c = container.read(clientProvider);
    // the server's queue only knows its own songs: an audiobook's place is kept on Audiobookshelf instead
    final serverSongs = [for (final s in _songs) if (!isAudiobookId(s.id) && !isLocalFileId(s.id)) s.id];
    final cur = _songs.isNotEmpty ? _songs[min(i, _songs.length - 1)].id : null;
    if (_settings.syncPlayQueue && !anonymous && c != null && !container.read(offlineProvider) && serverSongs.isNotEmpty &&
        serverSongs.length <= 1000 && (cur == null || (!isAudiobookId(cur) && !isLocalFileId(cur)))) {
      try {
        await c.savePlayQueue(serverSongs, current: cur, positionMs: pos);
      } catch (_) {}
    }
  }

  /// Anonymous mode is about to start: what plays is saved as it is now, for when it ends, and nobody is shown it any
  /// more.
  Future<void> beforeAnonymous() async {
    // (kept here at once; the server is told too, and not waited for long when it doesn't answer)
    await Future.wait([_savePodcast(), _saveQueue()]).timeout(const Duration(seconds: 3), onTimeout: () => const []);
    _saveTimer?.cancel();
    if (castInfo.value != null) await stopCasting();
  }

  /// What plays is no longer shown as playing on the server (anonymous mode has started).
  Future<void> stopShowing() async {
    _reportTimer?.cancel();
    await _report();
  }

  /// Anonymous mode ended (after [leaveServer]): what was played in it isn't known any more.
  void forgetAnonymous() {
    _recentIdsCache = _recentKeysCache = null;
    _skipStats = null;
    _history.clear();
    _queueHistory.clear();
    _autoUsed.clear();
    _usedPicks.clear();
    _nowSong = null;
    playContext = null;
    playSource = null;
    radioSeed = null;
    _unknowPlace();
  }

  /// Switching servers: keep this server's queue where it is (it comes back when you switch back) and stop.
  Future<void> leaveServer() async {
    fetcher.reset();
    _silent.clear();
    _stopWaiting();
    _onTrial.clear();
    _saveTimer?.cancel();
    _cancelFade();
    await _saveQueue();
    _newQueue();
    _songs.clear();
    radioStation = null;
    _resetShuffle();
    await player.stop();
    await player.clearAudioSources();
    mediaItem.add(null);
    _broadcastQueue();
    _loaded = false;
    _lastSongId = null;
  }

  /// After switching servers: that server's queue, as you left it.
  /// (Nothing to do when the queue is still here: signed in to the same server again, e.g. a new password.)
  Future<void> enterServer() async {
    if (_songs.isEmpty) await _restoreQueue();
  }

  /// Done once it's known which network this is. The songs' addresses are made for it (the streaming quality), and
  /// at start-up it isn't known yet: that counted as mobile data. Without an answer it's not waited for long.
  late final Future<void> _networkKnown = () async {
    final known = Completer<void>();
    // (stays listened to, which is also what keeps the answer up to date)
    container.listen(connectivityProvider, (_, r) {
      if ((r.hasValue || r.hasError) && !known.isCompleted) known.complete();
    }, fireImmediately: true);
    await known.future.timeout(const Duration(seconds: 2), onTimeout: () {});
  }();

  Future<void> _restoreQueue() async {
    final raw = prefs.getString('queue');
    if (raw == null || container.read(clientProvider) == null) return;
    final gen = _queueGen;
    _restoring = true;
    try {
      await _networkKnown;
      if (gen != _queueGen || _songs.isNotEmpty) return; // something else plays already
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final repeat = LoopMode.values.where((m) => m.name == j['repeat']).firstOrNull;
      if (repeat != null) _quiet(() => player.setLoopMode(repeat));
      final songs = (j['songs'] as List).map((e) => Song.fromJson((e as Map).cast<String, dynamic>())).toList();
      if (songs.isEmpty) return;
      final index = ((j['index'] as num?)?.toInt() ?? 0).clamp(0, songs.length - 1);
      // an audiobook from before: a new Audiobookshelf session gives its files' addresses again
      if (songs.any((s) => isAudiobookId(s.id))) {
        // a downloaded book plays from its files here (offline too)
        final kept = container.read(bookDownloadsProvider).kept;
        await reopenBooks([for (final s in songs) s.id], local: {for (final e in kept.entries) e.key: e.value.tracks});
        if (gen != _queueGen || _songs.isNotEmpty) return; // Audiobookshelf took long: something else plays by now
      }
      final position = Duration(milliseconds: (j['position'] as num?)?.toInt() ?? 0);
      // where it is until it loads (the 5-second save keeps this, not the empty player's 0:00 of song 1)
      _restoredIndex = index;
      _restoredPosition = position;
      _loaded = false;
      _songs.addAll(songs);
      final byId = {for (final s in songs) s.id: s};
      _shuffleKind = ShuffleKind.values.firstWhere((k) => k.name == j['shuffle'], orElse: () => ShuffleKind.off);
      final orig = j['original'];
      if (_shuffleKind != ShuffleKind.off && orig is List) {
        _original = [for (final id in orig) ?byId['$id']];
      }
      _suggested.addAll(((j['suggested'] as List?) ?? const []).map((e) => '$e').where(byId.containsKey));
      _autoplay.addAll(((j['autoplay'] as List?) ?? const []).map((e) => '$e').where(byId.containsKey));
      _queued.addAll(((j['queued'] as List?) ?? const []).map((e) => '$e').where(byId.containsKey));
      _queued.remove(songs[index].id); // it was playing: not waiting any more
      playContext = PlayContext.fromJson(j['context']);
      playSource = j['source'] as String? ?? playContext?.key;
      await _load(songs, index, position: position, quiet: true);
      _broadcastQueue();
      _rebroadcast();
      _pausedAt = clock.now(); // (asked again if you press Play much later)
      final cur = currentSong;
      if (gen == _queueGen && !player.playing && cur != null && isPodcastId(cur.id)) unawaited(_knowPlace(cur));
    } catch (_) {
      if (gen == _queueGen) _songs.clear();
    } finally {
      _restoring = false;
    }
  }

  /// Take over the queue saved on the server (from Feishin or another device).
  Future<bool> loadServerQueue() async {
    final c = container.read(clientProvider);
    if (c == null) return false;
    final (songs, current, pos) = await c.playQueue();
    if (songs.isEmpty) return false;
    final idx = max(0, songs.indexWhere((s) => s.id == current));
    radioSeed = null;
    radioStation = null;
    _newQueue();
    _resetShuffle();
    _songs
      ..clear()
      ..addAll(songs);
    if (songs[idx].id == _lastSongId) _lastSongId = null; // played again: a new play
    await _load(songs, idx, position: Duration(milliseconds: pos));
    _broadcastQueue();
    return true;
  }

  // ── Sleep timer ──
  void setSleepTimer(Duration? d, {bool afterTrack = false}) {
    _sleepTimer?.cancel();
    if (d != null) _sleepTimer = Timer(d, _sleepNow);
    _setExtras(
      PlayerExtras(
        sleepAt: d != null ? DateTime.now().add(d) : null,
        sleepAfterTrack: afterTrack,
        speed: _extras.speed,
      ),
    );
  }

  bool _asleep = false; // the sleep timer stopped the music, and it hasn't been started again

  void _sleepNow() {
    _asleep = true;
    _sleepTimer?.cancel();
    pause();
    _setExtras(PlayerExtras(speed: _extras.speed));
  }

  void _setExtras(PlayerExtras e) {
    _extras = e;
    extras.add(e);
  }

  // ── Standard controls ──
  @override
  Future<void> play() async {
    if (!_loaded && _songs.isNotEmpty && radioStation == null) {
      // the place it was held at (not the player's: it holds nothing that loaded)
      final i = _restoredIndex.clamp(0, _songs.length - 1);
      if (!await _load(List.of(_songs), i, position: _restoredPosition)) return;
    } else if (_asleep && player.processingState == ProcessingState.completed && _songs.isNotEmpty) {
      // it went to sleep at the queue's end, and a song that has ended doesn't play on: what came after it
      // meanwhile, else that song again (and autoplay is asked for more)
      await player.seek(Duration.zero, index: min((player.currentIndex ?? 0) + 1, _songs.length - 1));
      _keepGoing();
    }
    await _start();
  }

  /// The player's own play. A browser makes no sound before you've clicked in the page (music sent to it from another
  /// device): it's paused again then, and that's said. Else it'd only look as if it played, here and on your devices.
  Future<void> _start() async {
    try {
      await player.play();
    } catch (e) {
      if (!isWeb || !'$e'.contains('NotAllowedError')) rethrow;
      player.pause();
      playerNotices.add("Click Play to hear it: a browser stays silent until you've clicked in the page");
    }
  }

  /// [play], done once the music has begun. (play() itself lasts as long as the music does: one who does things in
  /// turn, like the remote's presses, would wait until it's paused.)
  Future<void> startPlaying() => Future.any([play(), player.playingStream.firstWhere((on) => on)]);

  @override
  Future<void> pause() {
    _stopDj();
    return player.pause();
  }
  @override
  Future<void> stop() async {
    await _saveQueue();
    await player.stop();
    await super.stop();
  }

  @override
  Future<void> seek(Duration position) async {
    if (_fadeFrom != null) _cancelFade();
    _seeks++;
    await player.seek(position);
    _castSeek(position);
    _reportSoon();
  }

  // skip back / forward by the seconds in Settings › Playback: the player's buttons, the notification, the car,
  // headphones and a watch (see skip.dart)
  @override
  Future<void> rewind() => skipBy(Duration(seconds: -_settings.skipBack));
  @override
  Future<void> fastForward() => skipBy(Duration(seconds: _settings.skipForward));

  Future<void> skipBy(Duration by) async {
    final i = playbackState.value.queueIndex;
    final step = skipStep(
      playbackState.value.position,
      by,
      mediaItem.value?.duration,
      hasNext: i != null && i + 1 < queue.value.length,
    );
    return switch (step) {
      SkipSeek(:final to) => seek(to),
      SkipNext() => skipToNext(),
    };
  }

  @override
  Future<void> skipToNext() async {
    _userMoved(true);
    final next = player.nextIndex, again = next != null && next == player.currentIndex; // on repeat: from its start
    await player.seekToNext();
    if (again) _castSeek(Duration.zero);
  }

  void _userMoved(bool forward) {
    _userMoveAt = DateTime.now();
    _movedForward = forward;
  }
  @override
  Future<void> skipToPrevious() async {
    if (player.position > const Duration(seconds: 4)) {
      return seek(Duration.zero); // (in the middle of its blend: it plays on by itself)
    }
    _userMoved(false);
    return player.seekToPrevious();
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    if (index < 0 || index >= _songs.length) return;
    if (!_loaded) {
      // a queue that couldn't load yet (no server at start-up): it's tried again from the song picked
      _restoredIndex = index;
      _restoredPosition = _keptPlace(_songs[index]);
      return startPlaying();
    }
    _userMoved(index > (player.currentIndex ?? 0));
    index = await _keepQueuedAhead(index);
    // the playing song picked again in the middle of its blend: it starts again and plays on by itself
    // (any other song is a song change, which ends the blend or takes over from it: _onIndex)
    final again = index == player.currentIndex;
    if (again && _fadeFrom != null) _cancelFade();
    await player.seek(Duration.zero, index: index);
    if (again) _castSeek(Duration.zero);
    player.play();
  }

  /// A song further down picked (past songs you added that haven't played): those stay ahead, right after
  /// it, so you still hear them, like Spotify's queue. Returns where the picked song is now.
  Future<int> _keepQueuedAhead(int index) async {
    final cur = player.currentIndex ?? -1;
    final ahead = [for (var k = cur + 1; k < index; k++) if (_queued.contains(_songs[k].id)) k];
    if (ahead.isEmpty || _queued.contains(_songs[index].id) && ahead.length == index - cur - 1) {
      return index; // the next one of them, or one of them with only them before it: they play from there
    }
    _rearranging = true;
    try {
      // from the last: each goes right after the picked song, which moves up one place each time
      for (var j = 0; j < ahead.length; j++) {
        final from = ahead[ahead.length - 1 - j];
        final to = index - j;
        _songs.insert(to, _songs.removeAt(from));
        await player.moveAudioSource(from, to);
      }
    } finally {
      _rearranging = false;
    }
    _broadcastQueue();
    _scheduleSave();
    return index - ahead.length;
  }

  @override
  Future<void> setSpeed(double speed) async {
    _cast == null ? await player.setSpeed(speed) : _castAtSpeed(speed);
    _setExtras(PlayerExtras(sleepAt: _extras.sleepAt, sleepAfterTrack: _extras.sleepAfterTrack, speed: speed));
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) => setShuffleKind(switch (shuffleMode) {
    AudioServiceShuffleMode.none => ShuffleKind.off,
    AudioServiceShuffleMode.group => ShuffleKind.smart,
    AudioServiceShuffleMode.all => ShuffleKind.on,
  });

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    await player.setLoopMode(switch (repeatMode) {
      AudioServiceRepeatMode.one => LoopMode.one,
      AudioServiceRepeatMode.all || AudioServiceRepeatMode.group => LoopMode.all,
      _ => LoopMode.off,
    });
    _rebroadcast(); // the buttons show it (the player sends no event for it)
    _scheduleSave();
    _keepGoing(); // repeat off: the queue can run out again
  }

  @override
  Future<void> setRating(Rating rating, [Map<String, dynamic>? extras]) async {
    final s = currentSong;
    final c = container.read(clientProvider);
    if (s == null || c == null) return;
    final starred = rating.hasHeart();
    try {
      starred ? await c.star(id: s.id) : await c.unstar(id: s.id);
      container.read(heartsProvider.notifier).set(s.id, starred);
      updateSong(s.copyWith(starred: starred));
    } catch (_) {} // offline: the heart stays as it was
  }

  @override
  Future<void> onTaskRemoved() => _saveQueue();

  // ── Broadcasting to the notification / UI ──
  void _broadcastQueue() {
    // (audio_service gets the picture of every song it's given here. In a browser that's a download each, and only
    // the playing song's is ever shown: mediaItem has it)
    queue.add([for (final s in _songs) _mediaItem(s, picture: !isWeb)]);
    _fetchAll(); // songs you don't have that just came into the queue: start getting them
  }

  void _broadcast(PlaybackEvent event) {
    final playing = player.playing;
    // A song that fails leaves the player "idle", and at that word Android ends the background playback and its
    // notification. It isn't said while the next song is on its way.
    if (!playing || player.processingState != ProcessingState.idle) _recovering = false;
    final recovering = playing && !_held && player.processingState == ProcessingState.idle && (_recovering || event.errorCode != null);
    final starred = currentSong?.starred ?? false;
    final buttons = withSkipControls(
      [
          MediaControl.skipToPrevious,
          if (playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
          MediaControl.custom(
            // (the full heart also tells a paired watch that the song is liked: the phone app's WearRemoteService)
            androidIcon: starred ? 'drawable/ic_heart_filled' : 'drawable/ic_heart',
            label: starred ? 'Unlike' : 'Like',
            name: 'toggleStar',
          ),
          MediaControl.custom(
            androidIcon: switch (_shuffleKind) {
              ShuffleKind.off => 'drawable/ic_aa_shuffle_off',
              ShuffleKind.on => 'drawable/ic_aa_shuffle',
              ShuffleKind.smart => 'drawable/ic_aa_shuffle_smart',
            },
            label: switch (_shuffleKind) {
              ShuffleKind.off => 'Shuffle',
              ShuffleKind.on => 'Smart shuffle',
              ShuffleKind.smart => 'Shuffle off',
            },
            name: 'cycleShuffle',
          ),
      ],
      settings: _settings,
      id: mediaItem.value?.id,
    );
    playbackState.add(
      playbackState.value.copyWith(
        controls: buttons.controls,
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
          MediaAction.setRating,
        },
        androidCompactActionIndices: buttons.compact,
        processingState: recovering ? AudioProcessingState.loading : const {
          ProcessingState.idle: AudioProcessingState.idle,
          ProcessingState.loading: AudioProcessingState.loading,
          ProcessingState.buffering: AudioProcessingState.buffering,
          ProcessingState.ready: AudioProcessingState.ready,
          ProcessingState.completed: AudioProcessingState.completed,
        }[player.processingState]!,
        playing: playing,
        updatePosition: player.position,
        bufferedPosition: player.bufferedPosition,
        speed: player.speed,
        queueIndex: _held ? _restoredIndex : event.currentIndex,
        shuffleMode: switch (_shuffleKind) {
          ShuffleKind.off => AudioServiceShuffleMode.none,
          ShuffleKind.on => AudioServiceShuffleMode.all,
          ShuffleKind.smart => AudioServiceShuffleMode.group,
        },
        repeatMode: switch (player.loopMode) {
          LoopMode.one => AudioServiceRepeatMode.one,
          LoopMode.all => AudioServiceRepeatMode.all,
          LoopMode.off => AudioServiceRepeatMode.none,
        },
      ),
    );
  }

  @override
  Future<dynamic> customAction(String name, [Map<String, dynamic>? extras]) async {
    // desktop: Plasma's media controls (MPRIS) set the volume
    if (name == 'dbusVolume' && isDesktop) {
      final v = extras?['value'];
      if (v is num) await setDesktopVolume(v.toDouble().clamp(0.0, 1.0));
      return null;
    }
    if (name == 'toggleStar') {
      final s = currentSong;
      if (s != null) await setRating(Rating.newHeartRating(!s.starred));
    }
    if (name == 'cycleShuffle') {
      await setShuffleKind(switch (_shuffleKind) {
        ShuffleKind.off => ShuffleKind.on,
        ShuffleKind.on => ShuffleKind.smart,
        ShuffleKind.smart => ShuffleKind.off,
      });
    }
  }

  // ── Android Auto / media browsers ──
  static const _root = AudioService.browsableRootId;
  static const _grid = {AndroidContentStyle.browsableHintKey: AndroidContentStyle.gridItemHintValue};

  @override
  Future<List<MediaItem>> getChildren(String parentMediaId, [Map<String, dynamic>? options]) async {
    final repo = container.read(repoProvider);
    final c = container.read(clientProvider);
    Uri? art(String id) => _carArtUri(c, id);
    MediaItem songItem(Song s, String id) => _mediaItem(s).copyWith(id: id, playable: true, artUri: art(s.coverArt));
    MediaItem folder(String id, String title, {Map<String, dynamic>? extras, String? subtitle}) =>
        MediaItem(id: id, title: title, playable: false, extras: extras, displaySubtitle: subtitle);
    MediaItem action(String id, String title, {String? subtitle, Uri? artUri}) =>
        MediaItem(id: id, title: title, playable: true, displaySubtitle: subtitle, artUri: artUri);
    MediaItem albumItem(Album a) =>
        MediaItem(id: 'album:${a.id}', title: a.name, artist: a.artist, playable: false, artUri: art(a.coverArt));
    try {
      switch (parentMediaId) {
        case AudioService.recentRootId:
          final cur = currentSong;
          return cur == null ? const [] : [songItem(cur, 'resume:${cur.id}')];
        case _root: // up to four tabs in the car
          return [
            folder('home', 'Home'),
            folder('playlists', 'Playlists'),
            folder('albums', 'Albums', extras: _grid),
            folder('radio', 'Radio stations'),
          ];
        case 'home':
          final online = repo.online;
          return [
            action('mix:liked', 'Liked songs', subtitle: 'Shuffle'),
            if (online) action('mix:liked-smart', 'Liked songs · smart shuffle', subtitle: 'With songs that fit'),
            if (online && container.read(aiProvider) != null)
              action('mix:foryou', 'Made for you', subtitle: 'From what you play most'),
            action('mix:downloads', 'Downloaded songs', subtitle: 'Shuffle, works offline'),
            action('mix:random', 'Shuffle everything'),
            if (online) folder('podcasts', 'New podcast episodes'),
            folder('list:recent', 'Recently played', extras: _grid),
            folder('list:newest', 'Recently added', extras: _grid),
          ];
        case 'albums':
          return [
            folder('list:starred', 'Liked albums', extras: _grid),
            folder('list:frequent', 'Most played', extras: _grid),
            folder('list:newest', 'Recently added', extras: _grid),
            folder('list:random', 'Something different', extras: _grid),
          ];
        case 'playlists':
          return [
            for (final p in await repo.playlists())
              MediaItem(
                id: 'pl:${p.id}',
                title: p.name,
                displaySubtitle: '${p.songCount ?? 0} songs',
                playable: false,
                artUri: art(p.coverArt),
              ),
          ];
        case 'podcasts':
          final eps = c == null ? const <PodcastEpisode>[] : await c.newestEpisodes(count: 25);
          return [
            for (final e in eps.where((e) => !e.played))
              MediaItem(
                id: 'episode:${e.id}',
                title: e.title,
                artist: e.show,
                displaySubtitle: e.show,
                playable: true,
                artUri: art(e.coverArt),
              ),
          ];
        case 'radio':
          final stations = repo.online && c != null ? await c.radios() : const <InternetRadio>[];
          return [
            for (final r in stations) action('station:${r.id}', r.name, subtitle: 'Radio station'),
            if (stations.isEmpty) MediaItem(id: 'none', title: 'No stations yet', playable: false),
          ];
      }
      if (parentMediaId.startsWith('list:')) {
        final type = parentMediaId.substring(5);
        if (type == 'starred') return (await repo.starred()).albums.map(albumItem).toList();
        return (await repo.albums(type, size: 40)).where((a) => !a.isLookup).map(albumItem).toList();
      }
      if (parentMediaId.startsWith('album:')) {
        final a = await repo.album(parentMediaId.substring(6));
        return [
          // the song's place in the album too: a song in it twice plays from the copy picked
          for (final (k, s) in a.songs.indexed)
            if (!s.isLookup && canPlay(s)) songItem(s, 'song:${a.id}:${s.id}:$k'),
        ];
      }
      if (parentMediaId.startsWith('pl:')) {
        final id = parentMediaId.substring(3);
        final p = await repo.playlist(id);
        return [
          action('plshuffle:$id', 'Shuffle', subtitle: p.name),
          for (final (k, s) in p.songs.indexed.where((e) => !e.$2.isLookup && canPlay(e.$2)).take(300))
            songItem(s, 'plsong:$id:${s.id}:$k'),
        ];
      }
    } catch (_) {}
    return const [];
  }

  @override
  Future<void> playFromMediaId(String mediaId, [Map<String, dynamic>? extras]) async {
    final repo = container.read(repoProvider);
    final p = mediaId.split(':');
    // song:<album>:<song>:<place in the album> (plsong: the same in a playlist): where in [songs] (the
    // album's or playlist's songs that aren't lookups) the picked one is
    int picked(List<Song> all, List<Song> songs) {
      final k = p.length > 3 ? int.tryParse(p[3]) : null;
      if (k != null && k < all.length && all[k].id == p[2] && !all[k].isLookup) {
        return all.take(k).where((s) => !s.isLookup).length;
      }
      return max(0, songs.indexWhere((s) => s.id == p[2]));
    }
    switch (p.first) {
      case 'resume':
        return play(); // the restored queue is already loaded
      case 'mix':
        switch (p.length > 1 ? p[1] : '') {
          case 'random':
            return playSongs(await repo.randomSongs(size: 200), shuffle: true);
          case 'liked' || 'liked-smart':
            await playSongs((await repo.starred()).songs, shuffle: true, context: const PlayContext.liked());
            final want = p[1] == 'liked-smart' ? ShuffleKind.smart : ShuffleKind.on;
            if (_shuffleKind != want) await setShuffleKind(want);
            return;
          case 'foryou':
            final ai = container.read(aiProvider);
            if (ai != null) return playSongs(await ai.forYou());
            return;
          case 'downloads':
            final songs = [for (final (s, _, _) in await container.read(dbProvider).downloads()) s];
            return playSongs(songs, shuffle: true, source: 'downloads');
        }
      case 'episode':
        final e = await container.read(clientProvider)?.podcastEpisode(p[1]);
        if (e != null) return playEpisode(e);
      case 'station':
        final c = container.read(clientProvider);
        final r = (await c?.radios() ?? const <InternetRadio>[]).where((x) => x.id == p[1]).firstOrNull;
        if (r != null) return playRadio(r);
      case 'playlist' || 'plshuffle':
        final pl = await repo.playlist(p[1]);
        return playSongs(pl.songs, shuffle: p.first == 'plshuffle', context: PlayContext.playlist(pl.id, pl.name));
      case 'plsong':
        final pl = await repo.playlist(p[1]);
        final songs = pl.songs.where((s) => !s.isLookup).toList();
        return playSongs(
          songs,
          index: picked(pl.songs, songs),
          context: PlayContext.playlist(pl.id, pl.name),
        );
      case 'song':
        final a = await repo.album(p[1]);
        final songs = a.songs.where((s) => !s.isLookup).toList();
        return playSongs(
          songs,
          index: picked(a.songs, songs),
          context: PlayContext.album(a.id, a.name),
        );
    }
  }

  @override
  Future<void> playFromSearch(String query, [Map<String, dynamic>? extras]) async {
    final repo = container.read(repoProvider);
    if (query.trim().isEmpty) return playSongs(await repo.randomSongs(size: 200), shuffle: true); // "play music"
    final r = await repo.search(query);
    final asked = fold(query);
    Future<void> playArtist(Artist found) async {
      final a = await repo.artist(found.id);
      final songs = <Song>[];
      for (final al in a.albums.take(10)) {
        songs.addAll((await repo.album(al.id)).songs.where((s) => !s.isLookup));
      }
      return playSongs(songs, shuffle: true);
    }

    final songs = r.songs.where((s) => !s.isLookup).toList();
    final albums = r.albums.where((a) => !a.isLookup).toList();
    final artists = r.artists.where((a) => !a.isLookup).toList();
    // what was said is the name of an artist or an album (and of no song): that artist, that album in order
    if (!songs.any((s) => fold(s.title) == asked)) {
      final artist = artists.where((a) => fold(a.name) == asked).firstOrNull;
      if (artist != null) return playArtist(artist);
      final named = albums.where((a) => fold(a.name) == asked).firstOrNull;
      if (named != null) return playSongs((await repo.album(named.id)).songs);
    }
    if (songs.isNotEmpty) return playSongs(songs);
    if (albums.isNotEmpty) return playSongs((await repo.album(albums.first.id)).songs);
    if (artists.isNotEmpty) return playArtist(artists.first);
  }
}

late EncoreAudioHandler audioHandler; // created in main()

/// An Ensemble whose friends hear the music on their own devices (data/jam.dart): songs change without a blend.
/// The friends' players follow one playhead, a place in one song, and a blend is two songs at once.
bool friendsListening = false;

/// Short messages from the player for the app to show (e.g. nothing playable while offline).
final playerNotices = StreamController<String>.broadcast();

/// A problem on the server side worth a banner (null: none).
final serverTrouble = ValueNotifier<String?>(null);

/// The speaker being cast to (null: playing on the phone).
class CastInfo {
  const CastInfo(this.name, {this.connecting = false, this.volume = 1});
  final String name;
  final bool connecting;
  final double volume;
}

final castInfo = ValueNotifier<CastInfo?>(null);

/// The plays still to send after sending [sent]: the ones that failed ([left]), and any queued meanwhile
/// (in [now], the saved list as it is after sending, but not among [sent]).
List<String> stillPending(List<String> sent, List<String> left, List<String> now) {
  final was = sent.toSet();
  return [...left, ...now.where((e) => !was.contains(e))];
}

/// Where the song at [cur] is once the one at [removed] is taken out ([left] songs are left): the one after
/// it takes its place when it's the one removed.
int placeAfterRemove(int cur, int removed, int left) =>
    (removed < cur ? cur - 1 : cur).clamp(0, max(0, left - 1));

/// Where the song at [cur] is once the one at [from] is moved to [to].
int placeAfterMove(int cur, int from, int to) {
  if (from == cur) return to;
  if (from < cur && to >= cur) return cur - 1;
  if (from > cur && to <= cur) return cur + 1;
  return cur;
}
