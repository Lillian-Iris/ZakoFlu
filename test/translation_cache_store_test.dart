import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/translation_cache_store.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tempDir;
  late String dbPath;
  late SqliteTranslationCacheStore store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('kiko-translation-cache-');
    dbPath = '${tempDir.path}/translation_cache.db';
    store = SqliteTranslationCacheStore.forTesting(databasePath: dbPath);
  });

  tearDown(() async {
    await store.close();
    await tempDir.delete(recursive: true);
    TranslationCacheStore.resetInstanceForTesting();
  });

  test('persists entries and keeps size and count in sync', () async {
    const key = 'translation_cache_v2_persisted';
    const text = 'こんにちは';
    const translation = '你好';

    await store.put(
      key: key,
      text: text,
      translation: translation,
      timestamp: 100,
    );

    final entry = await store.get(key);
    expect(entry, isNotNull);
    expect(entry!.text, text);
    expect(entry.translation, translation);
    expect(entry.timestamp, 100);
    expect(await store.getEntryCount(), 1);
    expect(
      await store.getSizeBytes(),
      translationCacheEntrySizeBytes(
        key: key,
        text: text,
        translation: translation,
      ),
    );

    await store.put(key: key, text: text, translation: '您好', timestamp: 200);
    expect(await store.getEntryCount(), 1);
    expect((await store.get(key))!.translation, '您好');
    expect(
      await store.getSizeBytes(),
      translationCacheEntrySizeBytes(key: key, text: text, translation: '您好'),
    );

    await store.close();
    store = SqliteTranslationCacheStore.forTesting(databasePath: dbPath);
    expect((await store.get(key))!.translation, '您好');
  });

  test('updates and removes entries through keys and source texts', () async {
    await store.put(key: 'k1', text: 'one', translation: '一', timestamp: 1);
    await store.put(key: 'k2', text: 'two', translation: '二', timestamp: 2);
    await store.put(key: 'k3', text: 'two', translation: '二二', timestamp: 3);

    expect(await store.removeKeys(const ['k1', 'missing']), 1);
    expect(await store.getEntryCount(), 2);
    expect(await store.get('k1'), isNull);

    expect(await store.removeBySourceTexts(const {'two'}), 2);
    expect(await store.getEntryCount(), 0);
    expect(await store.getSizeBytes(), 0);

    await store.put(key: 'k4', text: 'four', translation: '四');
    await store.clear();
    expect(await store.getEntryCount(), 0);
    expect(await store.getAll(), isEmpty);
  });

  test('evicts the oldest entries when the cache exceeds a limit', () async {
    for (var i = 0; i < 5; i++) {
      await store.put(
        key: 'k$i',
        text: 'text$i',
        translation: '译文$i',
        timestamp: i,
      );
    }
    final sizeBefore = await store.getSizeBytes();
    final limitBytes = sizeBefore - 1;

    await store.enforceLimitForTesting(limitBytes);

    final target = (limitBytes * 0.8).floor();
    expect(await store.getSizeBytes(), lessThanOrEqualTo(target));
    expect(await store.get('k0'), isNull);
    expect(await store.get('k4'), isNotNull);
    expect(await store.getEntryCount(), lessThan(5));
  });

  test('clamps the configured limit to 1GB and persists the setting', () async {
    expect(await store.getLimitMB(), TranslationCacheLimits.defaultMB);

    await store.setLimitMB(2048);
    expect(await store.getLimitMB(), TranslationCacheLimits.maxMB);

    await store.setLimitMB(1);
    expect(await store.getLimitMB(), TranslationCacheLimits.minMB);

    await store.setLimitMB(128);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt(TranslationCacheLimits.preferenceKey), 128);
    expect(await store.getLimitMB(), 128);
  });

  test('migrates and removes legacy SharedPreferences cache entries', () async {
    await store.close();
    SharedPreferences.setMockInitialValues({
      'translation_cache_v2_legacy': jsonEncode({
        'text': 'old',
        'translation': '旧译文',
        'timestamp': 123,
      }),
      'translation_cache_v2_corrupt': 'not-json',
      'work_detail_1': '{}',
    });
    store = SqliteTranslationCacheStore.forTesting(databasePath: dbPath);

    final migrated = await store.get('translation_cache_v2_legacy');
    expect(migrated, isNotNull);
    expect(migrated!.text, 'old');
    expect(migrated.translation, '旧译文');
    expect(migrated.timestamp, 123);
    expect(await store.get('translation_cache_v2_corrupt'), isNull);

    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getKeys().where((key) => key.startsWith('translation_cache_')),
      isEmpty,
    );
    expect(prefs.getString('work_detail_1'), '{}');
  });
}
