import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'app_state_storage.dart';
import 'log_service.dart';
import '../services/preference_persistence.dart';

/// File-backed download task list.
///
/// The list can be large (hundreds of file-level tasks), so keeping it in the
/// SharedPreferences file makes every small settings/position write rewrite it.
class DownloadTaskStorage {
  DownloadTaskStorage();

  static const String fileName = 'download_tasks.json';
  static const String legacyPreferencesKey = 'download_tasks';

  final _log = LogService.instance;
  Directory? _directoryCache;
  Future<void> _writeQueue = Future<void>.value();

  Future<Directory> _directory() async {
    final cached = _directoryCache;
    if (cached != null) return cached;
    final directory = await getZakoFluStateDirectory();
    _directoryCache = directory;
    return directory;
  }

  void resetDirectoryCache() {
    _directoryCache = null;
  }

  Future<File> _file() async {
    final dir = await _directory();
    return File(p.join(dir.path, fileName));
  }

  Future<String?> read() async {
    try {
      final file = await _file();
      if (await file.exists()) {
        final raw = await file.readAsString();
        if (raw.trim().isNotEmpty) return raw;
      }
      return _migrateLegacy(file);
    } catch (error) {
      _log.error('读取下载任务失败: $error', tag: 'Download');
      return null;
    }
  }

  Future<String?> _migrateLegacy(File file) async {
    final prefs = await PreferencePersistence.prefs();
    final legacy = prefs.getString(legacyPreferencesKey);
    if (legacy == null || legacy.isEmpty) return null;
    try {
      final decoded = jsonDecode(legacy);
      if (decoded is! List) {
        throw const FormatException('Invalid legacy download task list');
      }
      await writeTextFileAtomically(file, legacy);
      await prefs.remove(legacyPreferencesKey);
      return legacy;
    } catch (error) {
      _log.error('旧下载任务数据无效，已丢弃: $error', tag: 'Download');
      await prefs.remove(legacyPreferencesKey);
      return null;
    }
  }

  Future<void> write(String contents) {
    return _enqueueWrite(() async {
      final file = await _file();
      await writeTextFileAtomically(file, contents);
    });
  }

  Future<void> clear() {
    return _enqueueWrite(() async {
      final file = await _file();
      await deleteFileIfExists(file);
      final prefs = await PreferencePersistence.prefs();
      await prefs.remove(legacyPreferencesKey);
    });
  }

  Future<void> _enqueueWrite(Future<void> Function() operation) {
    final result = _writeQueue.then((_) => operation());
    _writeQueue = result.catchError((Object _) {});
    return result;
  }
}
