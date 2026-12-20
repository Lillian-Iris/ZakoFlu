import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/audio_track.dart';
import 'app_state_storage.dart';
import 'log_service.dart';

class PlaybackSessionSnapshot {
  const PlaybackSessionSnapshot({
    required this.queue,
    required this.currentIndex,
    required this.position,
    required this.ownerKey,
  });

  static const int version = 1;

  final List<AudioTrack> queue;
  final int currentIndex;
  final Duration position;
  final String ownerKey;

  Map<String, dynamic> toJson() => {
    'version': version,
    'queue': queue.map((track) => track.toJson()).toList(),
    'currentIndex': currentIndex,
    'positionMs': position.inMilliseconds,
    'ownerKey': ownerKey,
  };

  factory PlaybackSessionSnapshot.fromJson(Map<String, dynamic> json) {
    if (json['version'] != version) {
      throw const FormatException('Unsupported playback session version');
    }

    final rawQueue = json['queue'];
    if (rawQueue is! List || rawQueue.isEmpty) {
      throw const FormatException('Playback session queue is empty');
    }

    final queue = rawQueue
        .map(
          (item) => AudioTrack.fromJson(Map<String, dynamic>.from(item as Map)),
        )
        .toList(growable: false);
    final currentIndex = json['currentIndex'];
    if (currentIndex is! int ||
        currentIndex < 0 ||
        currentIndex >= queue.length) {
      throw const FormatException('Invalid playback session index');
    }

    final rawPosition = json['positionMs'];
    final positionMs = rawPosition is num ? rawPosition.toInt() : 0;
    final ownerKey = json['ownerKey'];
    if (ownerKey is! String || ownerKey.isEmpty) {
      throw const FormatException('Playback session owner is missing');
    }
    return PlaybackSessionSnapshot(
      queue: queue,
      currentIndex: currentIndex,
      position: Duration(milliseconds: positionMs.clamp(0, 1 << 53)),
      ownerKey: ownerKey,
    );
  }
}

abstract interface class PlaybackSessionStore {
  Future<PlaybackSessionSnapshot?> load();

  Future<void> save(PlaybackSessionSnapshot snapshot);

  Future<void> savePosition(Duration position);

  Future<void> clear();
}

/// File-backed session storage.
///
/// The queue is written only when the queue changes, while frequent position
/// checkpoints update a tiny separate file. This keeps playback from rewriting
/// the whole SharedPreferences file every few seconds.
class FilePlaybackSessionStore implements PlaybackSessionStore {
  FilePlaybackSessionStore();

  static const String sessionFileName = 'playback_session.json';
  static const String positionFileName = 'playback_position';
  static const String legacyStorageKey = 'playback_session_v1';
  static const String legacyPositionKey = 'playback_session_position_v1';

  Directory? _directoryCache;

  Future<Directory> _directory() async {
    final cached = _directoryCache;
    if (cached != null) return cached;
    final directory = await getZakoFluStateDirectory();
    _directoryCache = directory;
    return directory;
  }

  File _sessionFile(Directory dir) => File(p.join(dir.path, sessionFileName));

  File _positionFile(Directory dir) => File(p.join(dir.path, positionFileName));

  Future<int?> _readPosition(File file) async {
    try {
      if (!await file.exists()) return null;
      final raw = await file.readAsString();
      final value = int.tryParse(raw.trim());
      if (value == null) return null;
      return value < 0 ? 0 : value;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<PlaybackSessionSnapshot?> load() async {
    try {
      final dir = await _directory();
      final sessionFile = _sessionFile(dir);
      final positionFile = _positionFile(dir);
      if (await sessionFile.exists()) {
        try {
          final raw = await sessionFile.readAsString();
          final decoded = jsonDecode(raw);
          if (decoded is! Map) {
            throw const FormatException('Invalid playback session JSON');
          }
          final snapshot = PlaybackSessionSnapshot.fromJson(
            Map<String, dynamic>.from(decoded),
          );
          final positionMs = await _readPosition(positionFile);
          if (positionMs == null) return snapshot;
          return PlaybackSessionSnapshot(
            queue: snapshot.queue,
            currentIndex: snapshot.currentIndex,
            position: Duration(milliseconds: positionMs),
            ownerKey: snapshot.ownerKey,
          );
        } catch (error) {
          _logError('invalid saved playback session', error);
          await deleteFileIfExists(sessionFile);
          await deleteFileIfExists(positionFile);
          return null;
        }
      }
      return _migrateLegacySession(dir);
    } catch (error) {
      _logError('failed to load playback session', error);
      return null;
    }
  }

  Future<PlaybackSessionSnapshot?> _migrateLegacySession(Directory dir) async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = prefs.getString(legacyStorageKey);
    if (encoded == null || encoded.isEmpty) {
      if (prefs.containsKey(legacyPositionKey)) {
        await prefs.remove(legacyPositionKey);
      }
      return null;
    }
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is! Map) {
        throw const FormatException('Invalid legacy playback session');
      }
      final snapshot = PlaybackSessionSnapshot.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      final positionMs = prefs.getInt(legacyPositionKey);
      final position = positionMs == null
          ? snapshot.position
          : Duration(milliseconds: positionMs.clamp(0, 1 << 53).toInt());
      final migrated = PlaybackSessionSnapshot(
        queue: snapshot.queue,
        currentIndex: snapshot.currentIndex,
        position: position,
        ownerKey: snapshot.ownerKey,
      );
      await _writeAll(dir, migrated);
      await prefs.remove(legacyStorageKey);
      await prefs.remove(legacyPositionKey);
      return migrated;
    } catch (error) {
      _logError('invalid legacy playback session', error);
      await prefs.remove(legacyStorageKey);
      await prefs.remove(legacyPositionKey);
      return null;
    }
  }

  @override
  Future<void> save(PlaybackSessionSnapshot snapshot) async {
    final dir = await _directory();
    await _writeAll(dir, snapshot);
  }

  @override
  Future<void> savePosition(Duration position) async {
    final dir = await _directory();
    await writeTextFileAtomically(
      _positionFile(dir),
      position.inMilliseconds.toString(),
    );
  }

  @override
  Future<void> clear() async {
    final dir = await _directory();
    await deleteFileIfExists(_sessionFile(dir));
    await deleteFileIfExists(_positionFile(dir));
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(legacyStorageKey);
    await prefs.remove(legacyPositionKey);
  }

  Future<void> _writeAll(
    Directory dir,
    PlaybackSessionSnapshot snapshot,
  ) async {
    await writeTextFileAtomically(
      _sessionFile(dir),
      jsonEncode(snapshot.toJson()),
    );
    await writeTextFileAtomically(
      _positionFile(dir),
      snapshot.position.inMilliseconds.toString(),
    );
  }

  void _logError(String context, Object error) {
    LogService.instance.captureOutput('[AudioSession] $context: $error');
  }
}

/// In-memory session store used by tests.
class MemoryPlaybackSessionStore implements PlaybackSessionStore {
  PlaybackSessionSnapshot? _snapshot;

  @override
  Future<PlaybackSessionSnapshot?> load() async => _snapshot;

  @override
  Future<void> save(PlaybackSessionSnapshot snapshot) async {
    _snapshot = snapshot;
  }

  @override
  Future<void> savePosition(Duration position) async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    _snapshot = PlaybackSessionSnapshot(
      queue: snapshot.queue,
      currentIndex: snapshot.currentIndex,
      position: position,
      ownerKey: snapshot.ownerKey,
    );
  }

  @override
  Future<void> clear() async {
    _snapshot = null;
  }
}
