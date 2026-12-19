import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/translation_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(
    () => SharedPreferences.setMockInitialValues({
      'translation_source': 'google',
      'locale_language': 'zh',
    }),
  );

  test('cached translations remain valid after seven days', () async {
    var calls = 0;
    final service = TranslationService.forTesting((text) async {
      calls++;
      return '译文:$text';
    });

    expect(await service.translate('作品A'), '译文:作品A');
    expect(calls, 1);

    final prefs = await SharedPreferences.getInstance();
    final cacheKeys = prefs
        .getKeys()
        .where((key) => key.startsWith('translation_cache_'))
        .toList();
    expect(cacheKeys, isNotEmpty);
    for (final key in cacheKeys) {
      final data = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
      data['timestamp'] = DateTime.now()
          .subtract(const Duration(days: 30))
          .millisecondsSinceEpoch;
      await prefs.setString(key, jsonEncode(data));
    }

    final cachedService = TranslationService.forTesting((text) async {
      calls++;
      return '新译文:$text';
    });
    expect(await cachedService.translate('作品A'), '译文:作品A');
    expect(calls, 1);
  });

  test('clearing a work only removes its title and file-name cache entries',
      () async {
    final prefs = await SharedPreferences.getInstance();
    final service = TranslationService.forTesting((text) async => '译文:$text');

    const chunk = 'track1.mp3\ntrack2.mp3';
    await service.translate('作品A', sourceLang: 'ja');
    await service.translate('作品B', sourceLang: 'ja');
    await service.translate(chunk, sourceLang: 'ja');

    // Simulate an old cache entry without the source-text metadata.
    final titleKey = prefs.getKeys().firstWhere((key) {
      if (!key.startsWith('translation_cache_')) return false;
      final data = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
      return data['text'] == '作品A';
    });
    final legacyTitle =
        jsonDecode(prefs.getString(titleKey)!) as Map<String, dynamic>;
    legacyTitle.remove('text');
    await prefs.setString(titleKey, jsonEncode(legacyTitle));

    // A second settings combination must also be removed by source text.
    await prefs.setString('locale_language', 'en');
    final englishService = TranslationService.forTesting(
      (text) async => 'EN:$text',
    );
    await englishService.translate('作品A', sourceLang: 'ja');
    await prefs.setString('locale_language', 'zh');

    await service.clearCachedTranslationsForTexts(
      const ['作品A', chunk],
      sourceLang: 'ja',
    );

    final remainingTexts = prefs
        .getKeys()
        .where((key) => key.startsWith('translation_cache_'))
        .map((key) {
          final data = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
          return data['text'];
        })
        .toSet();
    expect(remainingTexts, {'作品B'});

    var calls = 0;
    final afterClear = TranslationService.forTesting((text) async {
      calls++;
      return '重新翻译:$text';
    });
    expect(
      await afterClear.translate('作品A', sourceLang: 'ja'),
      '重新翻译:作品A',
    );
    expect(await afterClear.translate(chunk, sourceLang: 'ja'), '重新翻译:$chunk');
    expect(
      await afterClear.translate('作品B', sourceLang: 'ja'),
      '译文:作品B',
    );
    expect(calls, 2);
  });

  test('manual clearing prevents an in-flight result from being cached',
      () async {
    final completer = Completer<String>();
    final started = Completer<void>();
    final service = TranslationService.forTesting((text) {
      started.complete();
      return completer.future;
    });

    final pending = service.translate('作品A');
    await started.future;
    await service.clearCachedTranslationsForTexts(const ['作品A']);
    completer.complete('译文:作品A');

    expect(await pending, '译文:作品A');
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getKeys().where((key) => key.startsWith('translation_cache_')),
      isEmpty,
    );
  });
}
