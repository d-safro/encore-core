// "On this computer" is looked through again when something changes while it's still looking: a folder added or
// taken away in Settings, or files copied in.
import 'dart:async';
import 'dart:io';

import 'package:encore_core/data/local_files.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// Reads the chosen folders as a look starts, like the desktop's, and takes until [finish] to look through them.
class _Folders extends LocalSource {
  List<String> chosen = ['A'];
  final looks = <Completer<void>>[];
  final changed = StreamController<void>.broadcast();

  @override
  Future<bool> allowed({bool ask = false}) async => true;

  @override
  Stream<void> get changes => changed.stream;

  @override
  Future<List<LocalTrack>> scan(Map<String, LocalTrack> known) async {
    final folders = [...chosen], look = Completer<void>();
    looks.add(look);
    await look.future;
    return [for (final f in folders) LocalTrack(uri: '/$f/song.mp3', title: f)];
  }

  Future<void> finish() async {
    looks.last.complete();
    await Future<void>.delayed(const Duration(milliseconds: 100)); // the list is written to a file too
  }
}

void main() {
  late _Folders source;
  late ProviderContainer container;

  setUp(() async {
    final tmp = await Directory.systemTemp.createTemp('look-again');
    LocalLibraryNotifier.store = () async => File('${tmp.path}/list.json');
    localSource = source = _Folders();
    container = ProviderContainer();
    addTearDown(() async {
      container.dispose();
      localSource = null;
      await tmp.delete(recursive: true);
    });
    container.read(localLibraryProvider);
    while (source.looks.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  });

  Set<String> listed() => {for (final t in container.read(localLibraryProvider).tracks) t.title};
  Future<void> choose(List<String> folders) {
    source.chosen = folders; // as Settings does: saved, then looked through
    return container.read(localLibraryProvider.notifier).refresh();
  }

  test('a folder added while looking is looked through too', () async {
    await choose(['A', 'B']);
    await source.finish();
    expect(source.looks, hasLength(2));
    expect(container.read(localLibraryProvider).scanning, isTrue);
    await source.finish();
    expect(listed(), {'A', 'B'});
    expect(container.read(localLibraryProvider).scanning, isFalse);
  });

  test('a folder taken away while looking goes from the list', () async {
    await choose(['A', 'B']);
    await choose(['B']);
    await source.finish();
    await source.finish();
    expect(listed(), {'B'});
    expect(source.looks, hasLength(2)); // however often it was asked: one more look
  });

  test('files that arrive while looking are found', () async {
    source.changed.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 3200)); // (a burst of changes is waited for)
    source.chosen = ['A', 'new'];
    await source.finish();
    expect(source.looks, hasLength(2));
    await source.finish();
    expect(listed(), {'A', 'new'});
  });

  test('nothing asked meanwhile: one look', () async {
    await source.finish();
    expect(source.looks, hasLength(1));
    expect(listed(), {'A'});
  });
}
