import 'package:audio_service/audio_service.dart';
import 'package:rxdart/rxdart.dart';

import '../core/anonymous.dart';

/// What's shown instead of the song in anonymous mode.
const anonymousItem = MediaItem(id: 'anonymous', title: 'Anonymous mode', artist: '');

/// The player as everything outside of Encore's pages sees it: the lock screen and notification, the computer's media
/// controls (MPRIS, Windows' media flyout), the tray, the window's title, the home-screen widget. Other programs read
/// those too, among them the ones that put what you play in your Discord status.
///
/// In anonymous mode it says nothing of what plays: [anonymousItem] instead of the song, and no queue. With
/// [hidePlaying] not even that something plays: those programs show whatever plays, by any name. (Not on a phone,
/// where the notification has to stay for the music to go on.) Linux then has no player to send the keyboard's media
/// keys to; the keys still reach Encore's window.
class QuietHandler extends CompositeAudioHandler {
  QuietHandler(this._player, {this.hidePlaying = false}) : super(_player) {
    _player.mediaItem.listen((_) => _tellItem());
    _player.queue.listen((_) => _tellQueue());
    _player.playbackState.listen((_) => _tellState());
    anonymousNow.addListener(() {
      _tellState(); // (first: not for a moment "Anonymous mode" playing)
      _tellItem();
      _tellQueue();
    });
  }

  final AudioHandler _player;
  final bool hidePlaying;

  late final _item = BehaviorSubject<MediaItem?>.seeded(_itemNow);
  late final _queue = BehaviorSubject<List<MediaItem>>.seeded(_queueNow);
  late final _state = BehaviorSubject<PlaybackState>.seeded(_stateNow);

  MediaItem? get _itemNow => anonymous && _player.mediaItem.value != null ? anonymousItem : _player.mediaItem.value;
  List<MediaItem> get _queueNow => anonymous ? const [] : _player.queue.value;
  PlaybackState get _stateNow => _hides ? _stopped : _player.playbackState.value;
  bool get _hides => hidePlaying && anonymous;
  static final _stopped = PlaybackState();

  void _tellItem() {
    final now = _itemNow;
    if (identical(now, anonymousItem) && identical(_item.value, anonymousItem)) return; // nothing new to say
    _item.add(now);
  }

  void _tellQueue() {
    if (anonymous && _queue.value.isEmpty) return;
    _queue.add(_queueNow);
  }

  void _tellState() {
    final now = _stateNow;
    if (!identical(now, _state.value)) _state.add(now);
  }

  @override
  BehaviorSubject<MediaItem?> get mediaItem => _item;
  @override
  BehaviorSubject<List<MediaItem>> get queue => _queue;
  @override
  BehaviorSubject<PlaybackState> get playbackState => _state;

  /// A media key with one button for both asks for "play" when it's told nothing plays.
  @override
  Future<void> play() => _hides && _player.playbackState.value.playing ? _player.pause() : super.play();

  /// What was played last, for the phone to offer again (after a restart, in its media controls).
  @override
  Future<List<MediaItem>> getChildren(String parentMediaId, [Map<String, dynamic>? options]) async =>
      anonymous && parentMediaId == AudioService.recentRootId ? const [] : await super.getChildren(parentMediaId, options);
}
