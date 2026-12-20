import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/playback_session_store.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late File sessionFile;
  late File positionFile;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('kiko-session-store-');
    debugAppStateDirectoryProvider = () async => temp;
    final stateDir = Directory(p.join(temp.path, 'zakoflu_state'));
    sessionFile = File(
      p.join(stateDir.path, FilePlaybackSessionStore.sessionFileName),
    );
    positionFile = File(
      p.join(stateDir.path, FilePlaybackSessionStore.positionFileName),
    );
  });

  tearDown(() async {
    debugAppStateDirectoryProvider = null;
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  test('playback session preserves queue, index, and exact position', () async {
    const tracks = [
      AudioTrack(
        id: 'one',
        title: 'Track one',
        url: 'https://example.com/one.mp3',
        artist: 'Artist',
        duration: Duration(minutes: 3),
        workId: 10,
        hash: 'hash-one',
      ),
      AudioTrack(
        id: 'two',
        title: 'Track two',
        url: 'file:///tmp/two.mp3',
        sourcePath: '/tmp/two.mp3',
        subtitleWorkDirPath: '/tmp',
      ),
    ];
    const snapshot = PlaybackSessionSnapshot(
      queue: tracks,
      currentIndex: 1,
      position: Duration(minutes: 1, seconds: 23, milliseconds: 456),
      ownerKey: 'https://example.com\ntester',
    );
    final store = FilePlaybackSessionStore();

    await store.save(snapshot);
    final restored = await store.load();

    expect(restored, isNotNull);
    expect(restored!.queue, tracks);
    expect(restored.currentIndex, 1);
    expect(restored.position, snapshot.position);
    expect(restored.ownerKey, snapshot.ownerKey);
    expect(await sessionFile.exists(), isTrue);
    expect(await positionFile.exists(), isTrue);
  });

  test('position checkpoints do not rewrite queue metadata', () async {
    final store = FilePlaybackSessionStore();
    await store.save(
      const PlaybackSessionSnapshot(
        queue: [
          AudioTrack(
            id: 'track',
            title: 'Track',
            url: 'https://example.com/audio.mp3',
          ),
        ],
        currentIndex: 0,
        position: Duration(seconds: 10),
        ownerKey: 'https://example.com\ntester',
      ),
    );
    final originalMetadata = await sessionFile.readAsString();

    await store.savePosition(const Duration(seconds: 45));
    final restored = await store.load();

    expect(await sessionFile.readAsString(), originalMetadata);
    expect(await positionFile.readAsString(), '45000');
    expect(restored?.position, const Duration(seconds: 45));
  });

  test('clearing a completed queue removes the restorable session', () async {
    final store = FilePlaybackSessionStore();
    await store.save(
      const PlaybackSessionSnapshot(
        queue: [
          AudioTrack(
            id: 'track',
            title: 'Track',
            url: 'https://example.com/audio.mp3',
          ),
        ],
        currentIndex: 0,
        position: Duration(seconds: 30),
        ownerKey: 'https://example.com\ntester',
      ),
    );

    await store.clear();

    expect(await store.load(), isNull);
    expect(await sessionFile.exists(), isFalse);
    expect(await positionFile.exists(), isFalse);
  });

  test('invalid saved sessions are discarded instead of retried', () async {
    await sessionFile.parent.create(recursive: true);
    await sessionFile.writeAsString('not-json');
    final store = FilePlaybackSessionStore();

    expect(await store.load(), isNull);
    expect(await sessionFile.exists(), isFalse);
    expect(await positionFile.exists(), isFalse);
  });

  test('legacy SharedPreferences sessions are migrated to files', () async {
    final legacy = jsonEncode({
      'version': PlaybackSessionSnapshot.version,
      'queue': [
        {
          'id': 'legacy',
          'title': 'Legacy track',
          'url': 'https://example.com/legacy.mp3',
        },
      ],
      'currentIndex': 0,
      'positionMs': 30000,
      'ownerKey': 'https://example.com\ntester',
    });
    SharedPreferences.setMockInitialValues({
      FilePlaybackSessionStore.legacyStorageKey: legacy,
      FilePlaybackSessionStore.legacyPositionKey: 42000,
    });
    final store = FilePlaybackSessionStore();

    final restored = await store.load();

    expect(restored, isNotNull);
    expect(restored!.queue.single.id, 'legacy');
    expect(restored.position, const Duration(seconds: 42));
    expect(await sessionFile.exists(), isTrue);
    expect(await positionFile.exists(), isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.containsKey(FilePlaybackSessionStore.legacyStorageKey),
      isFalse,
    );
    expect(
      prefs.containsKey(FilePlaybackSessionStore.legacyPositionKey),
      isFalse,
    );
  });
}
