import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/translation_cache_store.dart';
import 'package:kikoeru_flutter/src/services/translation_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MemoryTranslationCacheStore store;

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'translation_source': 'google',
      'locale_language': 'zh',
    });
    store = MemoryTranslationCacheStore();
  });

  TranslationService serviceWith(Future<String> Function(String) translate) {
    return TranslationService.forTesting(translate, cacheStore: store);
  }

  test('cached translations remain valid after thirty days', () async {
    var calls = 0;
    final service = serviceWith((text) async {
      calls++;
      return '译文:$text';
    });

    expect(await service.translate('作品A'), '译文:作品A');
    expect(calls, 1);

    final entries = await store.getAll();
    expect(entries, isNotEmpty);
    for (final entry in entries) {
      await store.put(
        key: entry.key,
        text: entry.text,
        translation: entry.translation,
        timestamp: DateTime.now()
            .subtract(const Duration(days: 30))
            .millisecondsSinceEpoch,
      );
    }

    final cachedService = serviceWith((text) async {
      calls++;
      return '新译文:$text';
    });
    expect(await cachedService.translate('作品A'), '译文:作品A');
    expect(calls, 1);
  });

  test(
    'clearing a work only removes its title and file-name cache entries',
    () async {
      final service = serviceWith((text) async => '译文:$text');

      const chunk = 'track1.mp3\ntrack2.mp3';
      await service.translate('作品A', sourceLang: 'ja');
      await service.translate('作品B', sourceLang: 'ja');
      await service.translate(chunk, sourceLang: 'ja');

      // Simulate an old cache entry without the source-text metadata.
      final titleEntry = (await store.getAll()).firstWhere(
        (entry) => entry.text == '作品A',
      );
      await store.put(
        key: titleEntry.key,
        text: '',
        translation: titleEntry.translation,
        timestamp: titleEntry.timestamp,
      );

      // A second settings combination must also be removed by source text.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('locale_language', 'en');
      final englishService = serviceWith((text) async => 'EN:$text');
      await englishService.translate('作品A', sourceLang: 'ja');
      await prefs.setString('locale_language', 'zh');

      await service.clearCachedTranslationsForTexts(const [
        '作品A',
        chunk,
      ], sourceLang: 'ja');

      final remainingTexts = (await store.getAll())
          .map((entry) => entry.text)
          .toSet();
      expect(remainingTexts, {'作品B'});

      var calls = 0;
      final afterClear = serviceWith((text) async {
        calls++;
        return '重新翻译:$text';
      });
      expect(await afterClear.translate('作品A', sourceLang: 'ja'), '重新翻译:作品A');
      expect(
        await afterClear.translate(chunk, sourceLang: 'ja'),
        '重新翻译:$chunk',
      );
      expect(await afterClear.translate('作品B', sourceLang: 'ja'), '译文:作品B');
      expect(calls, 2);
    },
  );

  test(
    'manual clearing prevents an in-flight result from being cached',
    () async {
      final completer = Completer<String>();
      final started = Completer<void>();
      final service = serviceWith((text) {
        started.complete();
        return completer.future;
      });

      final pending = service.translate('作品A');
      await started.future;
      await service.clearCachedTranslationsForTexts(const ['作品A']);
      completer.complete('译文:作品A');

      expect(await pending, '译文:作品A');
      expect(await store.getEntryCount(), 0);
    },
  );

  test('clearCache removes all cached translations', () async {
    final service = serviceWith((text) async => '译文:$text');

    await service.translate('作品A');
    await service.translate('作品B');
    expect(await store.getEntryCount(), 2);

    await service.clearCache();

    expect(await store.getEntryCount(), 0);
    expect(await store.getSizeBytes(), 0);
  });
}
