import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import 'log_service.dart';

/// Size limits for the persistent translation cache.
class TranslationCacheLimits {
  TranslationCacheLimits._();

  static const String preferenceKey = 'translation_cache_limit_mb';
  static const int minMB = 16;
  static const int maxMB = 1024; // 1 GiB
  static const int stepMB = 16;
  static const int defaultMB = 256;

  /// Clamps to the supported range and aligns to the slider step.
  static int normalize(int value) {
    final clamped = value.clamp(minMB, maxMB).toInt();
    final stepped = ((clamped + stepMB ~/ 2) ~/ stepMB) * stepMB;
    return stepped.clamp(minMB, maxMB).toInt();
  }

  static Future<int> readMB() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return normalize(prefs.getInt(preferenceKey) ?? defaultMB);
    } catch (_) {
      return defaultMB;
    }
  }

  static Future<int> writeMB(int value) async {
    final normalized = normalize(value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(preferenceKey, normalized);
    return normalized;
  }
}

int translationCacheEntrySizeBytes({
  required String key,
  required String text,
  required String translation,
}) {
  // Approximate UTF-8 payload plus a small per-row overhead (column/index
  // metadata). The limit is a soft cache budget, not an exact disk quota.
  return utf8.encode(key).length +
      utf8.encode(text).length +
      utf8.encode(translation).length +
      64;
}

class TranslationCacheEntry {
  const TranslationCacheEntry({
    required this.key,
    required this.text,
    required this.translation,
    required this.timestamp,
  });

  final String key;
  final String text;
  final String translation;
  final int timestamp;

  int get sizeBytes => translationCacheEntrySizeBytes(
    key: key,
    text: text,
    translation: translation,
  );
}

/// Persistent translation cache with a configurable size limit.
///
/// Entries are kept until the user clears them or the cache exceeds the
/// configured limit, in which case the oldest entries are removed.
abstract class TranslationCacheStore {
  static TranslationCacheStore _instance =
      SqliteTranslationCacheStore.defaultInstance;

  static TranslationCacheStore get instance => _instance;

  @visibleForTesting
  static void setInstanceForTesting(TranslationCacheStore store) {
    _instance = store;
  }

  @visibleForTesting
  static void resetInstanceForTesting() {
    _instance = SqliteTranslationCacheStore.defaultInstance;
  }

  Future<TranslationCacheEntry?> get(String key);

  Future<void> put({
    required String key,
    required String text,
    required String translation,
    int? timestamp,
  });

  Future<int> removeKeys(Iterable<String> keys);

  Future<int> removeBySourceTexts(Set<String> texts);

  Future<void> clear();

  Future<int> getSizeBytes();

  Future<int> getEntryCount();

  Future<List<TranslationCacheEntry>> getAll();

  Future<int> getLimitMB() => TranslationCacheLimits.readMB();

  Future<void> setLimitMB(int limitMB) async {
    await TranslationCacheLimits.writeMB(limitMB);
    await enforceLimit();
  }

  Future<void> enforceLimit();

  Future<void> close();
}

/// In-memory store used by tests (and possible temporary caches).
class MemoryTranslationCacheStore extends TranslationCacheStore {
  final Map<String, TranslationCacheEntry> _entries = {};

  @override
  Future<TranslationCacheEntry?> get(String key) async => _entries[key];

  @override
  Future<void> put({
    required String key,
    required String text,
    required String translation,
    int? timestamp,
  }) async {
    _entries[key] = TranslationCacheEntry(
      key: key,
      text: text,
      translation: translation,
      timestamp: timestamp ?? DateTime.now().millisecondsSinceEpoch,
    );
    await enforceLimit();
  }

  @override
  Future<int> removeKeys(Iterable<String> keys) async {
    var removed = 0;
    for (final key in keys.toSet()) {
      if (_entries.remove(key) != null) removed++;
    }
    return removed;
  }

  @override
  Future<int> removeBySourceTexts(Set<String> texts) async {
    final keys = _entries.values
        .where((entry) => texts.contains(entry.text))
        .map((entry) => entry.key)
        .toList();
    return removeKeys(keys);
  }

  @override
  Future<void> clear() async {
    _entries.clear();
  }

  @override
  Future<int> getSizeBytes() async {
    return _entries.values.fold<int>(0, (sum, entry) => sum + entry.sizeBytes);
  }

  @override
  Future<int> getEntryCount() async => _entries.length;

  @override
  Future<List<TranslationCacheEntry>> getAll() async {
    final entries = _entries.values.toList()
      ..sort((a, b) {
        final byTime = a.timestamp.compareTo(b.timestamp);
        return byTime != 0 ? byTime : a.key.compareTo(b.key);
      });
    return entries;
  }

  @override
  Future<void> enforceLimit() async {
    final limitBytes = (await getLimitMB()) * 1024 * 1024;
    await enforceLimitForTesting(limitBytes);
  }

  @visibleForTesting
  Future<void> enforceLimitForTesting(int limitBytes) async {
    if (limitBytes <= 0) return;
    var total = await getSizeBytes();
    if (total <= limitBytes) return;
    final target = (limitBytes * 0.8).floor();
    final entries = await getAll();
    for (final entry in entries) {
      if (total <= target) break;
      _entries.remove(entry.key);
      total -= entry.sizeBytes;
    }
  }

  @override
  Future<void> close() async {}
}

/// SQLite-backed translation cache.
///
/// The previous implementation stored every translation in
/// SharedPreferences, which loads and rewrites the whole preference file on
/// every access. Keeping large caches (allowed up to 1 GiB) there would make
/// startup and cache writes prohibitively slow, so the cache now lives in its
/// own database. Legacy SharedPreferences entries are migrated on first open.
class SqliteTranslationCacheStore extends TranslationCacheStore {
  SqliteTranslationCacheStore._({String? databasePath})
    : _databasePathOverride = databasePath;

  static final SqliteTranslationCacheStore _defaultInstance =
      SqliteTranslationCacheStore._();

  static SqliteTranslationCacheStore get defaultInstance => _defaultInstance;

  @visibleForTesting
  factory SqliteTranslationCacheStore.forTesting({
    required String databasePath,
  }) {
    return SqliteTranslationCacheStore._(databasePath: databasePath);
  }

  final String? _databasePathOverride;
  Database? _database;
  Future<Database>? _opening;

  static const String _table = 'translation_cache';
  static const String _metaTable = 'translation_cache_meta';
  static const String _legacyPrefix = 'translation_cache_';

  Future<Database> _getDatabase() async {
    final existing = _database;
    if (existing != null && existing.isOpen) return existing;
    final opening = _opening;
    if (opening != null) return opening;
    final future = _openDatabase();
    _opening = future;
    try {
      final db = await future;
      _database = db;
      return db;
    } finally {
      _opening = null;
    }
  }

  Future<Database> _openDatabase() async {
    final path = await _resolveDatabasePath();
    final db = await openDatabase(path, version: 1, onCreate: _createSchema);
    try {
      await _migrateLegacyPreferences(db);
      await _enforceLimitForDb(db, (await getLimitMB()) * 1024 * 1024);
    } catch (e) {
      LogService.instance.captureOutput('[TranslationCache] 初始化缓存失败: $e');
    }
    return db;
  }

  Future<String> _resolveDatabasePath() async {
    final override = _databasePathOverride;
    if (override != null) {
      final dir = Directory(p.dirname(override));
      if (!await dir.exists()) await dir.create(recursive: true);
      return override;
    }
    String databaseDir;
    if (Platform.isLinux) {
      final appDocDir = await getApplicationDocumentsDirectory();
      databaseDir = p.join(appDocDir.path, 'KikoFlu');
      await Directory(databaseDir).create(recursive: true);
    } else {
      databaseDir = await getDatabasesPath();
    }
    return p.join(databaseDir, 'translation_cache.db');
  }

  Future<void> _createSchema(Database db, int version) async {
    await db.execute('''
      CREATE TABLE $_table (
        cache_key TEXT PRIMARY KEY NOT NULL,
        source_text TEXT NOT NULL DEFAULT '',
        translation TEXT NOT NULL,
        timestamp INTEGER NOT NULL,
        size_bytes INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_translation_cache_timestamp '
      'ON $_table(timestamp)',
    );
    await db.execute(
      'CREATE INDEX idx_translation_cache_source_text '
      'ON $_table(source_text)',
    );
    await db.execute('''
      CREATE TABLE $_metaTable (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        total_bytes INTEGER NOT NULL DEFAULT 0,
        entry_count INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute(
      'INSERT INTO $_metaTable (id, total_bytes, entry_count) '
      'VALUES (1, 0, 0)',
    );
    await db.execute('''
      CREATE TRIGGER translation_cache_after_insert
      AFTER INSERT ON $_table
      BEGIN
        UPDATE $_metaTable
        SET total_bytes = total_bytes + NEW.size_bytes,
            entry_count = entry_count + 1
        WHERE id = 1;
      END
    ''');
    await db.execute('''
      CREATE TRIGGER translation_cache_after_update
      AFTER UPDATE ON $_table
      BEGIN
        UPDATE $_metaTable
        SET total_bytes = total_bytes - OLD.size_bytes + NEW.size_bytes
        WHERE id = 1;
      END
    ''');
    await db.execute('''
      CREATE TRIGGER translation_cache_after_delete
      AFTER DELETE ON $_table
      BEGIN
        UPDATE $_metaTable
        SET total_bytes = total_bytes - OLD.size_bytes,
            entry_count = entry_count - 1
        WHERE id = 1;
      END
    ''');
  }

  Future<void> _migrateLegacyPreferences(Database db) async {
    final prefs = await SharedPreferences.getInstance();
    final legacyKeys = prefs
        .getKeys()
        .where((key) => key.startsWith(_legacyPrefix))
        .toList();
    if (legacyKeys.isEmpty) return;

    final entries = <TranslationCacheEntry>[];
    final migratedKeys = <String>[];
    for (final key in legacyKeys) {
      final raw = prefs.getString(key);
      if (raw == null) continue;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map) continue;
        final translation = decoded['translation'];
        if (translation is! String) continue;
        final text = decoded['text'] is String ? decoded['text'] as String : '';
        final timestamp = decoded['timestamp'] is int
            ? decoded['timestamp'] as int
            : DateTime.now().millisecondsSinceEpoch;
        entries.add(
          TranslationCacheEntry(
            key: key,
            text: text,
            translation: translation,
            timestamp: timestamp,
          ),
        );
        migratedKeys.add(key);
      } catch (_) {
        // Ignore corrupt legacy entries; they are dropped when prefs are
        // cleaned up below.
      }
    }

    if (entries.isNotEmpty) {
      await db.transaction((txn) async {
        for (final entry in entries) {
          await txn.insert(_table, {
            'cache_key': entry.key,
            'source_text': entry.text,
            'translation': entry.translation,
            'timestamp': entry.timestamp,
            'size_bytes': entry.sizeBytes,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
      });
    }

    // Remove all legacy entries (including corrupt ones) after the database
    // transaction has committed so a crash cannot lose valid translations.
    for (final key in legacyKeys) {
      await prefs.remove(key);
    }
  }

  TranslationCacheEntry _entryFromRow(Map<String, Object?> row) {
    return TranslationCacheEntry(
      key: row['cache_key'] as String,
      text: (row['source_text'] as String?) ?? '',
      translation: row['translation'] as String,
      timestamp: (row['timestamp'] as num).toInt(),
    );
  }

  @override
  Future<TranslationCacheEntry?> get(String key) async {
    final db = await _getDatabase();
    final rows = await db.query(
      _table,
      where: 'cache_key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return _entryFromRow(rows.first);
  }

  @override
  Future<void> put({
    required String key,
    required String text,
    required String translation,
    int? timestamp,
  }) async {
    final db = await _getDatabase();
    final entry = TranslationCacheEntry(
      key: key,
      text: text,
      translation: translation,
      timestamp: timestamp ?? DateTime.now().millisecondsSinceEpoch,
    );
    final values = {
      'source_text': entry.text,
      'translation': entry.translation,
      'timestamp': entry.timestamp,
      'size_bytes': entry.sizeBytes,
    };
    await db.transaction((txn) async {
      final existing = await txn.query(
        _table,
        columns: ['cache_key'],
        where: 'cache_key = ?',
        whereArgs: [key],
        limit: 1,
      );
      if (existing.isEmpty) {
        await txn.insert(_table, {'cache_key': key, ...values});
      } else {
        await txn.update(
          _table,
          values,
          where: 'cache_key = ?',
          whereArgs: [key],
        );
      }
    });
    await _enforceLimitForDb(db, (await getLimitMB()) * 1024 * 1024);
  }

  @override
  Future<int> removeKeys(Iterable<String> keys) async {
    final unique = keys.toSet().toList();
    if (unique.isEmpty) return 0;
    final db = await _getDatabase();
    var removed = 0;
    await db.transaction((txn) async {
      for (var i = 0; i < unique.length; i += 400) {
        final chunk = unique.sublist(
          i,
          i + 400 > unique.length ? unique.length : i + 400,
        );
        final placeholders = List.filled(chunk.length, '?').join(',');
        removed += await txn.rawDelete(
          'DELETE FROM $_table WHERE cache_key IN ($placeholders)',
          chunk,
        );
      }
    });
    return removed;
  }

  @override
  Future<int> removeBySourceTexts(Set<String> texts) async {
    final unique = texts.where((text) => text.isNotEmpty).toSet().toList();
    if (unique.isEmpty) return 0;
    final db = await _getDatabase();
    var removed = 0;
    await db.transaction((txn) async {
      for (var i = 0; i < unique.length; i += 400) {
        final chunk = unique.sublist(
          i,
          i + 400 > unique.length ? unique.length : i + 400,
        );
        final placeholders = List.filled(chunk.length, '?').join(',');
        removed += await txn.rawDelete(
          'DELETE FROM $_table WHERE source_text IN ($placeholders)',
          chunk,
        );
      }
    });
    return removed;
  }

  Future<int> _deleteKeys(DatabaseExecutor txn, List<String> keys) async {
    if (keys.isEmpty) return 0;
    final placeholders = List.filled(keys.length, '?').join(',');
    return txn.rawDelete(
      'DELETE FROM $_table WHERE cache_key IN ($placeholders)',
      keys,
    );
  }

  @override
  Future<void> clear() async {
    final db = await _getDatabase();
    await db.transaction((txn) async {
      await txn.delete(_table);
      await txn.update(_metaTable, {
        'total_bytes': 0,
        'entry_count': 0,
      }, where: 'id = 1');
    });
    // Defensive cleanup for legacy entries that failed to migrate.
    final prefs = await SharedPreferences.getInstance();
    for (final key
        in prefs
            .getKeys()
            .where((key) => key.startsWith(_legacyPrefix))
            .toList()) {
      await prefs.remove(key);
    }
  }

  Future<int> _readTotalBytes(DatabaseExecutor txn) async {
    final rows = await txn.query(
      _metaTable,
      columns: ['total_bytes'],
      where: 'id = 1',
      limit: 1,
    );
    if (rows.isEmpty) return 0;
    return (rows.first['total_bytes'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<int> getSizeBytes() async {
    final db = await _getDatabase();
    return _readTotalBytes(db);
  }

  @override
  Future<int> getEntryCount() async {
    final db = await _getDatabase();
    final rows = await db.query(
      _metaTable,
      columns: ['entry_count'],
      where: 'id = 1',
      limit: 1,
    );
    if (rows.isEmpty) return 0;
    return (rows.first['entry_count'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<List<TranslationCacheEntry>> getAll() async {
    final db = await _getDatabase();
    final rows = await db.query(
      _table,
      orderBy: 'timestamp ASC, cache_key ASC',
    );
    return rows.map(_entryFromRow).toList();
  }

  Future<void> _enforceLimitForDb(Database db, int limitBytes) async {
    if (limitBytes <= 0) return;
    final total = await _readTotalBytes(db);
    if (total <= limitBytes) return;
    final target = (limitBytes * 0.8).floor();
    await db.transaction((txn) async {
      var remaining = total;
      while (remaining > target) {
        final rows = await txn.query(
          _table,
          columns: ['cache_key', 'size_bytes'],
          orderBy: 'timestamp ASC, cache_key ASC',
          limit: 200,
        );
        if (rows.isEmpty) break;
        final keys = <String>[];
        for (final row in rows) {
          if (remaining <= target) break;
          keys.add(row['cache_key'] as String);
          remaining -= (row['size_bytes'] as num).toInt();
        }
        if (keys.isEmpty) break;
        await _deleteKeys(txn, keys);
      }
    });
  }

  @override
  Future<void> enforceLimit() async {
    final db = await _getDatabase();
    await _enforceLimitForDb(db, (await getLimitMB()) * 1024 * 1024);
  }

  @visibleForTesting
  Future<void> enforceLimitForTesting(int limitBytes) async {
    final db = await _getDatabase();
    await _enforceLimitForDb(db, limitBytes);
  }

  @override
  Future<void> close() async {
    final db = _database;
    _database = null;
    _opening = null;
    if (db != null && db.isOpen) {
      await db.close();
    }
  }
}
