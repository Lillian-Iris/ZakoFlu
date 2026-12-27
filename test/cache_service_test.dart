import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/services/cache_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');

  @override
  Future<String?> getApplicationDocumentsPath() async => p.join(root, 'docs');

  @override
  Future<String?> getApplicationSupportPath() async => p.join(root, 'support');

  @override
  Future<String?> getTemporaryPath() async => p.join(root, 'tmp');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late PathProviderPlatform originalProvider;
  HttpOverrides? originalHttpOverrides;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('zakoflu_cache_test_');
    originalProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProvider(root.path);
    originalHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    Hive.init(p.join(root.path, 'hive'));
    await StorageService.init();
    addTearDown(() async {
      await Hive.close();
      PathProviderPlatform.instance = originalProvider;
      HttpOverrides.global = originalHttpOverrides;
      await root.delete(recursive: true);
    });
  });

  group('work detail cache', () {
    test('round-trips data and invalidates on request', () async {
      final data = <String, dynamic>{
        'id': 7,
        'title': 'demo',
        'children': [1, 2],
      };
      await CacheService.cacheWorkDetail(7, data);

      expect(await CacheService.getCachedWorkDetail(7), equals(data));

      await CacheService.invalidateWorkDetailCache(7);
      expect(await CacheService.getCachedWorkDetail(7), isNull);
    });

    test('removes expired entries', () async {
      final prefs = await StorageService.getPrefs();
      await prefs.setString('work_detail_8', '{"id":8}');
      await prefs.setInt(
        'work_detail_time_8',
        DateTime.now()
            .subtract(CacheService.workDetailCacheDuration)
            .subtract(const Duration(minutes: 1))
            .millisecondsSinceEpoch,
      );

      expect(await CacheService.getCachedWorkDetail(8), isNull);
      expect(prefs.getString('work_detail_8'), isNull);
      expect(prefs.getInt('work_detail_time_8'), isNull);
    });

    test('removes corrupted JSON instead of throwing', () async {
      final prefs = await StorageService.getPrefs();
      await prefs.setString('work_detail_9', 'not json');
      await prefs.setInt(
        'work_detail_time_9',
        DateTime.now().millisecondsSinceEpoch,
      );

      expect(await CacheService.getCachedWorkDetail(9), isNull);
      expect(prefs.getString('work_detail_9'), isNull);
      expect(prefs.getInt('work_detail_time_9'), isNull);
    });
  });

  group('work tracks cache', () {
    test('round-trips and expires', () async {
      await CacheService.cacheWorkTracks(12, '{"works":[]}');
      expect(await CacheService.getCachedWorkTracks(12), '{"works":[]}');

      final prefs = await StorageService.getPrefs();
      await prefs.setInt(
        'work_tracks_time_12',
        DateTime.now()
            .subtract(CacheService.workTracksCacheDuration)
            .subtract(const Duration(minutes: 1))
            .millisecondsSinceEpoch,
      );
      expect(await CacheService.getCachedWorkTracks(12), isNull);
      expect(prefs.getString('work_tracks_12'), isNull);
    });
  });

  group('audio cache', () {
    test(
      'finalizes only when the size matches and invalidates cleanly',
      () async {
        const hash = 'folder/track';
        final temp = await CacheService.prepareAudioCacheTempFile(hash);
        await temp.writeAsBytes(List<int>.filled(16, 7));

        expect(
          await CacheService.finalizeAudioCacheFile(hash, expectedSize: 15),
          isFalse,
        );
        expect(await temp.exists(), isTrue);

        expect(
          await CacheService.finalizeAudioCacheFile(hash, expectedSize: 16),
          isTrue,
        );
        expect(await temp.exists(), isFalse);
        final finalPath = await CacheService.audioCacheFinalPath(hash);
        expect(await File(finalPath).length(), 16);

        final prefs = await StorageService.getPrefs();
        expect(prefs.getInt('audio_cache_meta_folder_track'), isNotNull);

        await CacheService.invalidateAudioCache(hash);
        expect(await File(finalPath).exists(), isFalse);
        expect(prefs.getInt('audio_cache_meta_folder_track'), isNull);
      },
    );

    test('reset removes the partial file and stale metadata', () async {
      const hash = 'partial';
      final temp = await CacheService.prepareAudioCacheTempFile(hash);
      await temp.writeAsBytes([1, 2, 3]);
      final prefs = await StorageService.getPrefs();
      await prefs.setInt('audio_cache_meta_partial', 123);

      await CacheService.resetAudioCachePartial(hash);

      expect(await temp.exists(), isFalse);
      expect(prefs.getInt('audio_cache_meta_partial'), isNull);
    });
  });

  group('text and file caches', () {
    test('round-trips text content and removes expired content', () async {
      await CacheService.cacheTextContent(
        workId: 3,
        hash: 'a/b',
        content: 'hello cache',
      );
      expect(
        await CacheService.getCachedTextContent(workId: 3, hash: 'a/b'),
        'hello cache',
      );

      final prefs = await StorageService.getPrefs();
      await prefs.setInt(
        'text_cache_meta_3_a_b',
        DateTime.now()
            .subtract(CacheService.fileCacheDuration)
            .subtract(const Duration(minutes: 1))
            .millisecondsSinceEpoch,
      );
      expect(
        await CacheService.getCachedTextContent(workId: 3, hash: 'a/b'),
        isNull,
      );
    });

    test('downloads a file resource and serves it from cache', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var requests = 0;
      server.listen((request) async {
        requests++;
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType('application', 'pdf')
          ..add(List<int>.filled(32, 9));
        await request.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/file.pdf';
      final path = await CacheService.cacheFileResource(
        workId: 5,
        hash: 'hash/one',
        fileType: 'pdf',
        url: url,
        dio: Dio(),
      );

      expect(path, isNotNull);
      expect(await File(path!).length(), 32);
      expect(
        await CacheService.getCachedFileResource(
          workId: 5,
          hash: 'hash/one',
          fileType: 'pdf',
        ),
        path,
      );
      expect(requests, 1);
    });
  });

  test('cache size limit defaults and persists', () async {
    expect(
      await CacheService.getCacheSizeLimit(),
      CacheService.defaultCacheSizeLimitMB,
    );
    await CacheService.setCacheSizeLimit(123);
    expect(await CacheService.getCacheSizeLimit(), 123);
  });

  test('clearAllCache removes file and preference caches', () async {
    await CacheService.cacheWorkDetail(21, {'id': 21});
    await CacheService.cacheTextContent(
      workId: 21,
      hash: 'h',
      content: 'cached',
    );
    await CacheService.cacheWorkTracks(21, '[]');

    expect(await CacheService.getCacheSize(), greaterThan(0));
    await CacheService.clearAllCache();

    expect(await CacheService.getCachedWorkDetail(21), isNull);
    expect(await CacheService.getCachedWorkTracks(21), isNull);
    expect(
      await CacheService.getCachedTextContent(workId: 21, hash: 'h'),
      isNull,
    );
  });
}
