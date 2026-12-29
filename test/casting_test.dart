// Playing on a speaker or TV: the real player (playback/handler.dart), on a pretend sound system, with the real
// Google Cast and UPnP / DLNA connections to a pretend speaker on this computer. The speaker plays in real time,
// so these tests take a few seconds each.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audio_service/audio_service.dart';
import 'package:encore_core/core/settings.dart';
import 'package:encore_core/data/account.dart';
import 'package:encore_core/data/library.dart';
import 'package:encore_core/data/models.dart';
import 'package:encore_core/data/subsonic.dart';
import 'package:encore_core/playback/cast.dart';
import 'package:encore_core/playback/handler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_audio.dart';

const _desc = '''<root><device><friendlyName>TV</friendlyName><serviceList>
<service><serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType><controlURL>/rc</controlURL></service>
<service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/av</controlURL></service>
</serviceList></device></root>''';

/// What either kind of speaker does: it plays in real time from where it's told.
abstract class _Speaker {
  /// The commands it got, with the song (or what else matters): 'load s1', 'play', 'seek 60', …
  final did = <String>[];
  int count(String what) => did.where((d) => d.startsWith(what)).length;

  /// The addresses and the formats (content types) it was given.
  final addresses = <String>[], types = <String>[];
  final refuses = <String>{}; // songs it can't play
  CastDevice get device;

  String state = 'IDLE';
  double _pos = 0, rate = 1;
  DateTime _since = DateTime.now();
  double get pos => state == 'PLAYING' ? _pos + DateTime.now().difference(_since).inMilliseconds / 1000 * rate : _pos;
  void to(String s, {double? at}) {
    _pos = at ?? pos;
    _since = DateTime.now();
    state = s;
  }

  static String songIn(String address) => Uri.parse(address).pathSegments.last;
}

/// A TV (UPnP / DLNA).
class _Tv extends _Speaker {
  late HttpServer _server;
  Duration answersAfter = Duration.zero, takesSongIn = Duration.zero;
  bool staysSilent = false; // takes a song, but can't fetch it

  @override
  CastDevice get device =>
      CastDevice('TV', '127.0.0.1', _server.port, location: 'http://127.0.0.1:${_server.port}/desc.xml');

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    addTearDown(() => _server.close(force: true));
    _server.listen((req) async {
      final body = await utf8.decodeStream(req);
      final action = (req.headers.value('SOAPACTION') ?? '').split('#').last.replaceAll('"', '');
      String arg(String name) => RegExp('<$name>(.*?)</$name>').firstMatch(body)?[1] ?? '';
      var out = '';
      switch (action) {
        case '':
          await Future<void>.delayed(answersAfter);
          out = _desc;
        case 'SetAVTransportURI':
          final song = _Speaker.songIn(arg('CurrentURI'));
          did.add('load $song');
          addresses.add(arg('CurrentURI'));
          types.add(RegExp('http-get:\\*:(.*?):').firstMatch(body)![1]!);
          await Future<void>.delayed(takesSongIn);
          if (refuses.contains(song)) {
            req.response.statusCode = 500;
            out = '<errorDescription>Unsupported format</errorDescription>';
          } else {
            to('IDLE', at: 0);
          }
        case 'Play':
          did.add('play');
          if (!staysSilent) to('PLAYING');
        case 'Pause':
          did.add('pause');
          to('PAUSED');
        case 'Stop':
          did.add('stop');
          to('IDLE', at: 0);
        case 'Seek':
          final t = arg('Target').split(':').map(int.parse).toList();
          did.add('seek ${t[0] * 3600 + t[1] * 60 + t[2]}');
          to(state, at: (t[0] * 3600 + t[1] * 60 + t[2]).toDouble());
        case 'GetVolume':
          out = '<CurrentVolume>30</CurrentVolume>';
        case 'GetTransportInfo':
          final s = {'PLAYING': 'PLAYING', 'PAUSED': 'PAUSED_PLAYBACK'}[state] ?? 'STOPPED';
          out = '<CurrentTransportState>$s</CurrentTransportState>';
        case 'GetPositionInfo':
          out = '<RelTime>0:${(pos ~/ 60).toString().padLeft(2, '0')}:${(pos.toInt() % 60).toString().padLeft(2, '0')}</RelTime>';
      }
      req.response.write(out);
      await req.response.close();
    });
  }
}

/// A Google Cast speaker.
class _Cast extends _Speaker {
  _Cast({this.startsAfter = Duration.zero, this.changesSpeed = true, this.answersLoad = true});
  final Duration startsAfter; // how long until there's sound, after a song or a new place in it
  final bool changesSpeed, answersLoad;
  static SecurityContext? _tls;
  late SecureServerSocket _server;
  Timer? _starting;

  @override
  CastDevice get device => CastDevice('Kitchen', '127.0.0.1', _server.port);

  Future<void> start() async {
    if (_tls == null) {
      final dir = await Directory.systemTemp.createTemp('cast');
      await Process.run('openssl', [
        'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', '${dir.path}/k', '-out', '${dir.path}/c', '-days', '1',
        '-subj', '/CN=fake-speaker',
      ]);
      _tls = SecurityContext()
        ..useCertificateChain('${dir.path}/c')
        ..usePrivateKey('${dir.path}/k');
      await dir.delete(recursive: true);
    }
    _server = await SecureServerSocket.bind('127.0.0.1', 0, _tls);
    addTearDown(_server.close);
    _server.listen(_talk, onError: (_) {});
  }

  void _talk(SecureSocket sock) {
    const media = 'urn:x-cast:com.google.cast.media';
    var buf = Uint8List(0);
    sock.done.ignore(); // (the app may hang up first)
    void say(Map<String, dynamic> p, [Object? id]) {
      try {
        sock.add(encodeCastMessage('web-7', 'sender-0', media, jsonEncode({...p, 'requestId': id ?? 0})));
      } catch (_) {} // gone
    }

    void status([Object? id, String? why]) => say({
      'type': 'MEDIA_STATUS',
      'status': [
        {'mediaSessionId': did.length, 'playerState': state, 'currentTime': pos, 'playbackRate': rate, 'idleReason': ?why},
      ],
    }, id);
    void begin(double at, bool play) {
      _starting?.cancel();
      to(!play ? 'PAUSED' : startsAfter == Duration.zero ? 'PLAYING' : 'BUFFERING', at: at);
      if (state != 'BUFFERING') return;
      _starting = Timer(startsAfter, () {
        to('PLAYING');
        status();
      });
    }

    sock.listen((data) {
      buf = Uint8List.fromList([...buf, ...data]);
      while (buf.length >= 4) {
        final len = ByteData.sublistView(buf, 0, 4).getUint32(0);
        if (buf.length < 4 + len) break;
        final (src, dst, ns, payload) = decodeCastMessage(Uint8List.sublistView(buf, 4, 4 + len));
        buf = Uint8List.fromList(buf.sublist(4 + len));
        final j = (jsonDecode(payload) as Map).cast<String, dynamic>();
        final id = j['requestId'];
        switch (j['type']) {
          case 'LAUNCH':
            sock.add(encodeCastMessage(dst, src, ns, jsonEncode({
              'type': 'RECEIVER_STATUS',
              'requestId': id,
              'status': {
                'applications': [
                  {'appId': 'CC1AD845', 'transportId': 'web-7', 'sessionId': 'sess-1'},
                ],
              },
            })));
          case 'LOAD':
            final m = j['media'] as Map, song = _Speaker.songIn('${m['contentId']}');
            did.add('load $song');
            addresses.add('${m['contentId']}');
            types.add('${m['contentType']}');
            rate = 1;
            if (!answersLoad) return;
            if (refuses.contains(song) || refuses.contains('$song ${types.last}')) {
              to('IDLE', at: 0);
              say({'type': 'LOAD_FAILED'}, id);
              return status(null, 'ERROR');
            }
            begin((j['currentTime'] as num).toDouble(), j['autoplay'] == true);
            status(id);
          case 'PLAY':
            did.add('play');
            if (state == 'PAUSED') to('PLAYING');
            status(id);
          case 'PAUSE':
            did.add('pause');
            to('PAUSED');
            status(id);
          case 'SEEK':
            did.add('seek ${(j['currentTime'] as num).round()}');
            begin((j['currentTime'] as num).toDouble(), state != 'PAUSED');
            status(id);
          case 'SET_PLAYBACK_RATE':
            did.add('speed ${j['playbackRate']}');
            if (!changesSpeed) {
              say({'type': 'INVALID_REQUEST'}, id);
              return;
            }
            to(state);
            rate = (j['playbackRate'] as num).toDouble();
            status(id);
          case 'STOP':
            did.add('stop');
        }
      }
    }, onError: (_) {});
  }
}

class _Downloads extends DownloadsNotifier {
  static Map<String, String> files = {};
  @override
  DownloadsState build() => DownloadsState(files: files);
}

Future<void> seconds(num s) => Future<void>.delayed(Duration(milliseconds: (s * 1000).round()));

Song song(int i, {String suffix = 'flac', int? rate}) =>
    Song(id: 's$i', title: 'Song $i', duration: 180, suffix: suffix, bitRate: rate);

void main() {
  late FakeAudio audio;
  late EncoreAudioHandler player;
  late HttpServer server; // the music server
  final asked = <Uri>[];
  final notices = <String>[];
  playerNotices.stream.listen(notices.add);

  setUp(() async {
    final b = TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = null;
    b.defaultBinaryMessenger.allMessagesHandler = (_, _, _) async => null;
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    JustAudioPlatform.instance = audio = FakeAudio();
    castInfo.value = null;
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((r) {
      asked.add(r.uri);
      r.response.write(r.uri.path.contains('stream') ? 'sound' : '{"subsonic-response":{"status":"ok"}}');
      r.response.close();
    });
    final container = ProviderContainer(overrides: [
      clientProvider.overrideWith((ref) => SubsonicClient(Credentials('http://127.0.0.1:${server.port}', 'me', 'pw'))),
      offlineProvider.overrideWithValue(false),
      onWifiProvider.overrideWithValue(true),
      downloadsProvider.overrideWith(_Downloads.new),
    ]);
    container
        .read(settingsProvider.notifier)
        .update({'scrobble': false, 'autoplay': false, 'syncPlayQueue': false, 'crossfade': 0});
    player = EncoreAudioHandler(container);
    await seconds(0.1);
    asked.clear();
    notices.clear();
  });
  tearDown(() async {
    await player.stopCasting();
    await player.player.stop();
    await server.close(force: true);
    _Downloads.files = {};
  });

  FakePlayer phone() => audio.made.lastWhere((p) => !p.gone);

  /// [songs] playing on the speaker.
  Future<void> cast(_Speaker s, {List<Song>? songs}) async {
    await player.playSongs(songs ?? [for (var i = 1; i <= 6; i++) song(i)]);
    await seconds(0.2);
    s is _Tv ? await s.start() : await (s as _Cast).start();
    await player.startCasting(s.device);
    expect(castInfo.value?.connecting, false, reason: '$notices');
    await seconds(0.3);
    expect(phone().heard, false, reason: 'only the speaker is heard');
  }

  group('a song the speaker can\'t play', () {
    test('is sent once more as MP3', () async {
      final s = _Cast()..refuses.add('s2 audio/flac');
      await cast(s);
      await player.skipToNext();
      await seconds(0.5);
      expect(s.did, ['load s1', 'load s2', 'load s2']);
      expect(s.types, ['audio/flac', 'audio/flac', 'audio/mpeg']);
      expect(s.state, 'PLAYING');
      expect(notices, isEmpty);
    });

    for (final make in [_Cast.new, _Tv.new]) {
      test('is skipped, and that\'s said (${make == _Tv.new ? 'UPnP' : 'Google Cast'})', () async {
        final s = make()..refuses.add('s2');
        await cast(s);
        await player.skipToNext();
        await seconds(0.8);
        expect(notices, ['${s.device.name} couldn\'t play "Song 2", skipped it']);
        expect(player.currentSong!.id, 's3');
        expect(s.did.last, make == _Tv.new ? 'play' : 'load s3');
        expect(s.state, 'PLAYING');
        expect(castInfo.value?.name, s.device.name);
        expect(phone().heard, false);
      });
    }

    test('none of them (it can\'t reach this device, say): it stops there and says so', () async {
      final s = _Cast()..refuses.addAll(['s2', 's3', 's4', 's5']);
      await cast(s);
      await player.skipToNext();
      await seconds(1.5);
      expect(player.currentSong!.id, 's4');
      expect(player.player.playing, false);
      expect(notices.last, startsWith('Kitchen couldn\'t play "Song 4"'));
      expect(s.count('load s5'), 0);
    });

    test('a TV that takes the songs and stays silent: said too', () async {
      final s = _Tv();
      await cast(s, songs: [song(1), song(2, suffix: 'wma')]);
      s.staysSilent = true;
      await player.skipToNext();
      await seconds(17);
      expect(notices.last, startsWith('TV couldn\'t play "Song 2"'));
      expect(player.player.playing, false);
    }, timeout: const Timeout(Duration(minutes: 1)));
  });

  group('the speaker isn\'t moved around in the song', () {
    for (final (what, make, speed, plays) in [
      ('at 1.5x, which Google Cast plays', () => _Cast(), 1.5, 1.5),
      ('at 1.5x, on a speaker that can\'t', () => _Cast(changesSpeed: false), 1.5, 1.0),
      ('at 1.5x, on a TV (they play at 1x)', () => _Tv(), 1.5, 1.0),
      ('when it takes 3 s to start', () => _Cast(startsAfter: const Duration(seconds: 3)), 1.0, 1.0),
    ]) {
      test(what, () async {
        final s = make();
        await player.setSpeed(speed);
        await cast(s);
        await seconds(11); // two of the checks
        expect(s.count('seek'), 0, reason: '${s.did}');
        expect(player.player.speed, plays);
        expect((player.player.position.inMilliseconds / 1000 - s.pos).abs(), lessThan(1.6));
        expect(notices, plays == speed ? isEmpty : ["${s.device.name} can't play at 1.5x, so it plays at 1x"]);
        await player.stopCasting();
        await seconds(0.3);
        expect(player.player.speed, speed, reason: 'as it was set, on this device');
      }, timeout: const Timeout(Duration(minutes: 1)));
    }

    test('but goes where you go, also while it\'s still loading the song', () async {
      final s = _Tv()..takesSongIn = const Duration(seconds: 1);
      await cast(s);
      await player.skipToNext();
      await seconds(0.3);
      await player.seek(const Duration(seconds: 90)); // the TV can't be told yet
      await seconds(6);
      expect(s.pos, closeTo(95, 3));
      await player.skipToPrevious(); // back to the song's start
      await seconds(0.3);
      expect(s.pos, lessThan(2));
      expect(player.player.position, lessThan(const Duration(seconds: 2)));
    });
  });

  for (final s in [_Cast.new, _Tv.new]) {
    final kind = s == _Tv.new ? 'UPnP' : 'Google Cast';
    test('a radio station started while casting plays on the speaker ($kind)', () async {
      final speaker = s();
      await cast(speaker);
      await player.playRadio(const InternetRadio('r1', 'FIP', 'http://radio.test/fip.mp3', ''));
      await seconds(6); // past a check: a station has no place to go back to
      expect(speaker.addresses.last, 'http://radio.test/fip.mp3');
      expect(speaker.state, 'PLAYING');
      expect(speaker.count('seek'), 0);
      expect(phone().heard, false);
    });

    test('a song on repeat plays again on the speaker ($kind)', () async {
      final speaker = s();
      await cast(speaker);
      await player.setRepeatMode(AudioServiceRepeatMode.one);
      phone().at(const Duration(seconds: 179));
      speaker.to('IDLE', at: 0); // it ended there
      await seconds(1.2);
      phone().at(Duration.zero); // and starts again here
      await seconds(0.5);
      expect(speaker.count('load s1'), 2);
      expect(speaker.state, 'PLAYING');
    });

    test('with Repeat on, the speaker gets each song once, and Next starts a repeated one again ($kind)', () async {
      final speaker = s();
      await cast(speaker);
      await player.setRepeatMode(AudioServiceRepeatMode.all);
      phone().at(const Duration(seconds: 179));
      phone().at(Duration.zero); // what the computer's player says at a song's end, just before it's on to the next one
      await seconds(0.02);
      phone().next();
      await seconds(1);
      expect(speaker.did.where((d) => d.startsWith('load')), ['load s1', 'load s2']);
      await player.setRepeatMode(AudioServiceRepeatMode.one);
      await player.seek(const Duration(seconds: 60));
      await seconds(0.3);
      await player.skipToNext();
      await seconds(1);
      expect(speaker.pos, lessThan(3));
    });

    test('"Stop casting" while the speaker takes the song stops it there ($kind)', () async {
      final speaker = s == _Tv.new ? (_Tv()..takesSongIn = const Duration(seconds: 1)) : _Cast(answersLoad: false);
      speaker is _Tv ? await speaker.start() : await (speaker as _Cast).start();
      await player.playSongs([song(1), song(2)]);
      final starting = player.startCasting(speaker.device);
      await seconds(0.6);
      expect(castInfo.value?.connecting, true);
      expect(speaker.did, contains('load s1'));
      await player.stopCasting();
      await starting;
      await seconds(0.5);
      expect((castInfo.value, player.casting), (null, false));
      expect(speaker.did.last, 'stop');
      expect(speaker.state, isNot('PLAYING'));
    });
  }

  test('"Stop casting" while it\'s still connecting: nothing plays on the speaker, and the music goes on here', () async {
    final s = _Tv()..answersAfter = const Duration(seconds: 1);
    await s.start();
    await player.playSongs([song(1), song(2)]);
    final starting = player.startCasting(s.device);
    await seconds(0.3);
    await player.stopCasting();
    expect(castInfo.value, isNull);
    await starting;
    await seconds(0.5);
    expect((castInfo.value, player.casting), (null, false));
    expect(s.did, isEmpty);
    expect(phone().heard, true);
    expect(notices, isEmpty);
  });

  test('"Stop casting" before a TV is sent to the place in the song', () async {
    final s = _Tv();
    await s.start();
    await player.playSongs([song(1), song(2)], position: const Duration(minutes: 1));
    final starting = player.startCasting(s.device);
    await seconds(0.4);
    expect((castInfo.value?.connecting, s.did.last), (true, 'play'));
    await player.stopCasting();
    await starting;
    await seconds(0.5);
    expect((castInfo.value, player.casting, s.did.last), (null, false, 'stop'));
  });

  test('each time casting starts, the speaker gets the address this device has now', () async {
    // (a new address can't be had here: a speaker that this computer reaches from another one stands in for it)
    final other = [
      for (final n in await NetworkInterface.list(type: InternetAddressType.IPv4))
        for (final a in n.addresses) a.address,
    ].firstOrNull;
    if (other == null) return markTestSkipped('no network here');
    final s = _Tv();
    await s.start();
    await player.playSongs([song(1), song(2)]);
    for (final at in [other, '127.0.0.1']) {
      await player.startCasting(CastDevice('TV', at, s.device.port, location: 'http://$at:${s.device.port}/desc.xml'));
      expect(Uri.parse(s.addresses.last).host, at);
      await player.stopCasting();
      await seconds(0.2);
    }
  });

  group('Apple Lossless is converted', () {
    for (final downloaded in [false, true]) {
      test(downloaded ? 'downloaded' : 'streamed', () async {
        if (downloaded) _Downloads.files = {'s1': '/downloads/s1.m4a'};
        final s = _Cast();
        await cast(s, songs: [song(1, suffix: 'm4a', rate: 900), song(2, suffix: 'm4a', rate: 256)]);
        expect(s.types, ['audio/mpeg']);
        await (await (await HttpClient().getUrl(Uri.parse(s.addresses.last))).close()).drain<void>();
        final sent = asked.lastWhere((u) => u.path.contains('stream')).queryParameters;
        expect((sent['id'], sent['format']), ('s1', 'mp3'));
        await player.skipToNext();
        await seconds(0.3);
        expect(s.types.last, 'audio/mp4', reason: 'an ordinary m4a (AAC) goes as it is');
      });
    }
  });
}
