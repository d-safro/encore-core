// People's pictures as the pretend server draws them (fake_server.dart's fakeAvatarPng), kept as files: what
// ui/account_switcher.dart's avatarCache reads in tests, in place of the real picture cache (which needs the
// device's folders and a network).
import 'dart:io';

import 'package:file/local.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

import 'fake_server.dart';

class FakeAvatarCache implements BaseCacheManager {
  FakeAvatarCache(this.dir);
  final Directory dir;

  /// The addresses asked for, in order.
  final asked = <Uri>[];

  @override
  Stream<FileResponse> getFileStream(String url, {String? key, Map<String, String>? headers, bool withProgress = false}) {
    final u = Uri.parse(url);
    asked.add(u);
    final user = u.queryParameters['username'] ?? 'demo';
    final f = File('${dir.path}/${user.codeUnits.join('-')}.png');
    if (!f.existsSync()) f.writeAsBytesSync(fakeAvatarPng(user));
    return Stream.value(
      FileInfo(const LocalFileSystem().file(f.path), FileSource.Cache, DateTime.now().add(const Duration(days: 1)), key ?? url),
    );
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
