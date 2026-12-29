// A pretend sound system for tests of the player (playback/handler.dart): just_audio's players are real, what
// they talk to is this. It plays nothing and only keeps what it was asked: which songs each player holds, where
// it is, whether it plays and how loud. A test moves the playing song along by hand ([FakePlayer.at],
// [FakePlayer.next]), can make a player stop answering ([FakeAudio.stall]), like a stream at an address
// that's gone, and can make songs fail ([FakePlayer.fail], [FakeAudio.broken]).
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

class FakeAudio extends JustAudioPlatform {
  /// Every player made, oldest first. (just_audio makes a new one each time a stopped player loads again.)
  final made = <FakePlayer>[];

  /// How long every song is.
  Duration songLength = const Duration(minutes: 3);

  /// Whether the player knows it (a browser doesn't, of a song that's sent as it's converted).
  bool lengthKnown = true;

  /// Songs (their ids) that can't be played: a player that gets to one fails.
  final broken = <String>{};

  /// Songs whose own format can't be played here: only the converted ones can.
  final needConverting = <String>{};

  /// While set, every load from an address fails after this long (a server that's gone: the phone's player tries for half a minute).
  Duration? loadsFailAfter;

  /// The addresses the queue's songs were last loaded from, in order.
  List<Uri> addresses = [];

  /// While set, new players wait for it to be done (the computer's take a moment to start).
  Completer<void>? starting;

  final _stalled = <(bool blend, String what)>{};

  /// From now on the main player's (or, with [blend], the crossfade's second player's) requests of this kind
  /// get no answer: 'load', 'seek', 'pause', 'volume', 'insert' or 'remove'. Until [answer].
  void stall(String what, {bool blend = false}) => _stalled.add((blend, what));

  /// New requests are answered again; the ones left waiting by [stall] stay so (until [answer]).
  void unstall() => _stalled.clear();

  /// The requests left waiting by [stall] are answered, and new ones are answered again.
  void answer() {
    _stalled.clear();
    for (final p in made) {
      p._answer();
    }
  }

  Iterable<FakePlayer> get _live => made.where((p) => !p.gone);

  /// The player with the queue.
  FakePlayer get main => _live.lastWhere((p) => p.songs.length > 1);

  /// The crossfade's second player (it holds one song: the next one), when there is one.
  FakePlayer? get blend => _live.where((p) => p.songs.length == 1).lastOrNull;

  /// What comes out of the speakers: who plays which song, e.g. `main:s1` or `main:s1 blend:s2`.
  String get heard => [
    for (final p in _live)
      if (p.heard) '${p.songs.length > 1 ? 'main' : 'blend'}:${p.song}',
  ].join(' ');

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    await starting?.future;
    final p = FakePlayer(request.id, this);
    made.add(p);
    return p;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async {
    for (final p in made.where((p) => p.id == request.id)) {
      await p.dispose(DisposeRequest());
    }
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class FakePlayer extends AudioPlayerPlatform {
  FakePlayer(super.id, this._audio);
  final FakeAudio _audio;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  final _data = StreamController<PlayerDataMessage>.broadcast();

  /// The songs it holds (their ids), in order.
  List<String> songs = [];
  int index = 0;
  Duration position = Duration.zero;
  ProcessingStateMessage state = ProcessingStateMessage.idle;
  bool playing = false;
  double volume = 1, speed = 1;

  /// Stopped for good (just_audio's stop() lets go of the platform's player).
  bool gone = false;

  /// What it was asked, in order: 'load s1 s2', 'play', 'pause', 'seek 0:06.1', 'seek 0:00.0 #2', …
  final asked = <String>[];

  /// The song it's on.
  String? get song => index < songs.length ? songs[index] : null;

  /// Sound comes out of it. (The end of a fade is cos(π/2) of the volume: a hair above zero.)
  bool get heard => !gone && playing && volume > 0.001 && state == ProcessingStateMessage.ready;

  final _waiting = <Completer<void>>[];
  Completer<void>? _playingUntil;
  int? _errorCode;
  String? _errorMessage;

  /// An answer from the platform: at once, or (stalled) when the test says so. A player stopped for good
  /// meanwhile then answers that it was cut off.
  Future<void> _reply(String what) async {
    if (_audio._stalled.contains((songs.length == 1, what))) {
      final c = Completer<void>();
      _waiting.add(c);
      await c.future;
    }
    if (gone) throw PlatformException(code: 'abort', message: 'Connection aborted');
  }

  void _answer() {
    for (final c in _waiting) {
      c.complete();
    }
    _waiting.clear();
  }

  void _emit() {
    if (gone) return;
    _events.add(PlaybackEventMessage(
      processingState: state,
      updateTime: DateTime.now(),
      updatePosition: position,
      bufferedPosition: position,
      duration: state == ProcessingStateMessage.idle || !_audio.lengthKnown ? null : _audio.songLength,
      icyMetadata: null,
      currentIndex: index,
      androidAudioSessionId: null,
      errorCode: _errorCode,
      errorMessage: _errorMessage,
    ));
  }

  // ── What a test does to it ──

  /// The song has got to here (the player says so, as it does while it plays).
  void at(Duration to) {
    position = to;
    _emit();
  }

  /// The song ended and the next one started by itself.
  void next() {
    index++;
    position = Duration.zero;
    if (_audio.broken.contains(song)) return fail();
    _emit();
  }

  /// The last song ended (with repeat off).
  void ended() {
    position = _audio.songLength;
    state = ProcessingStateMessage.completed;
    _emit();
  }

  /// The song it's on can't be played (any further). Said as the phone's player and the browser's do: an error
  /// among the events (which just_audio drops), then an idle event that carries it.
  void fail([String message = 'Source error']) {
    _events.addError(PlatformException(code: '0', message: message));
    _errorCode = 0;
    _errorMessage = message;
    state = ProcessingStateMessage.idle;
    _emit();
  }

  /// The stream stopped coming (or came back): it's waiting for more, or ready again.
  void buffering(bool on) {
    state = on ? ProcessingStateMessage.buffering : ProcessingStateMessage.ready;
    _emit();
  }

  // ── What just_audio asks of it ──

  String _id(AudioSourceMessage m) {
    final u = Uri.parse((m as UriAudioSourceMessage).uri);
    final id = u.queryParameters['id'] ?? u.pathSegments.last;
    if (!_audio.needConverting.contains(id) || u.queryParameters['format'] != null) return id;
    _audio.broken.add('$id as it is');
    return '$id as it is';
  }

  static String _at(Duration? d) => d == null
      ? 'live'
      : '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}.${d.inMilliseconds % 1000 ~/ 100}';

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;
  @override
  Stream<PlayerDataMessage> get playerDataMessageStream => _data.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    songs = [for (final m in (request.audioSourceMessage as ConcatenatingAudioSourceMessage).children) _id(m)];
    index = request.initialIndex ?? 0;
    position = request.initialPosition ?? Duration.zero;
    asked.add('load ${songs.join(' ')}');
    if (songs.length > 1) {
      _audio.addresses = [
        for (final m in (request.audioSourceMessage as ConcatenatingAudioSourceMessage).children)
          Uri.parse((m as UriAudioSourceMessage).uri),
      ];
    }
    _errorCode = _errorMessage = null;
    state = ProcessingStateMessage.loading;
    _emit();
    await _reply('load');
    final first = (request.audioSourceMessage as ConcatenatingAudioSourceMessage).children.elementAtOrNull(index);
    final file = first is UriAudioSourceMessage && first.uri.startsWith('file:');
    if (_audio.loadsFailAfter case final after? when !file) {
      await Future<void>.delayed(after);
      if (gone) throw PlatformException(code: 'abort', message: 'Connection aborted');
      fail();
      throw PlatformException(code: '0', message: 'Source error');
    }
    if (_audio.broken.contains(song)) {
      fail();
      throw PlatformException(code: '0', message: 'Source error');
    }
    state = ProcessingStateMessage.ready;
    _emit();
    return LoadResponse(duration: _audio.lengthKnown ? _audio.songLength : null);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    asked.add('play');
    if (playing) return PlayResponse();
    playing = true;
    await (_playingUntil = Completer<void>()).future; // answers when it stops playing, as the real ones do
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    asked.add('pause');
    await _reply('pause');
    playing = false;
    _playingUntil?.complete();
    _playingUntil = null;
    _emit();
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    asked.add('seek ${_at(request.position)}${request.index == null ? '' : ' #${request.index}'}');
    await _reply('seek');
    position = request.position ?? Duration.zero;
    index = request.index ?? index;
    if (state == ProcessingStateMessage.completed) state = ProcessingStateMessage.ready;
    _audio.broken.contains(song) ? fail() : _emit();
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async {
    await _reply('volume');
    volume = request.volume;
    return SetVolumeResponse();
  }

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async {
    speed = request.speed;
    return SetSpeedResponse();
  }

  @override
  Future<ConcatenatingInsertAllResponse> concatenatingInsertAll(ConcatenatingInsertAllRequest request) async {
    await _reply('insert');
    songs.insertAll(request.index, request.children.map(_id));
    if (request.index <= index) index += request.children.length;
    _emit();
    return ConcatenatingInsertAllResponse();
  }

  @override
  Future<ConcatenatingRemoveRangeResponse> concatenatingRemoveRange(ConcatenatingRemoveRangeRequest request) async {
    await _reply('remove');
    final (from, to) = (request.startIndex, request.endIndex);
    songs.removeRange(from, to);
    if (to <= index) {
      index -= to - from;
    } else if (from <= index) {
      // the playing one went: what came after it plays, from its start
      index = from;
      position = Duration.zero;
    }
    _emit();
    return ConcatenatingRemoveRangeResponse();
  }

  @override
  Future<ConcatenatingMoveResponse> concatenatingMove(ConcatenatingMoveRequest request) async {
    final playingSong = song;
    songs.insert(request.newIndex, songs.removeAt(request.currentIndex));
    if (playingSong != null) index = songs.indexOf(playingSong);
    _emit();
    return ConcatenatingMoveResponse();
  }

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    asked.add('stop');
    gone = true;
    playing = false;
    _playingUntil?.complete();
    _playingUntil = null;
    return DisposeResponse();
  }

  // settings the tests don't look at (the first three: the phone's equalizer and extra loudness)
  @override
  Future<AudioEffectSetEnabledResponse> audioEffectSetEnabled(AudioEffectSetEnabledRequest request) async =>
      AudioEffectSetEnabledResponse();
  @override
  Future<AndroidLoudnessEnhancerSetTargetGainResponse> androidLoudnessEnhancerSetTargetGain(
    AndroidLoudnessEnhancerSetTargetGainRequest request,
  ) async => AndroidLoudnessEnhancerSetTargetGainResponse();
  @override
  Future<AndroidEqualizerGetParametersResponse> androidEqualizerGetParameters(
    AndroidEqualizerGetParametersRequest request,
  ) async => AndroidEqualizerGetParametersResponse(
    parameters: AndroidEqualizerParametersMessage(minDecibels: -15, maxDecibels: 15, bands: []),
  );
  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async => SetPitchResponse();
  @override
  Future<SetSkipSilenceResponse> setSkipSilence(SetSkipSilenceRequest request) async => SetSkipSilenceResponse();
  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async => SetLoopModeResponse();
  @override
  Future<SetShuffleModeResponse> setShuffleMode(SetShuffleModeRequest request) async => SetShuffleModeResponse();
  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(SetShuffleOrderRequest request) async => SetShuffleOrderResponse();
  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse> setAutomaticallyWaitsToMinimizeStalling(
    SetAutomaticallyWaitsToMinimizeStallingRequest request,
  ) async => SetAutomaticallyWaitsToMinimizeStallingResponse();
  @override
  Future<SetAndroidAudioAttributesResponse> setAndroidAudioAttributes(
    SetAndroidAudioAttributesRequest request,
  ) async => SetAndroidAudioAttributesResponse();
}
