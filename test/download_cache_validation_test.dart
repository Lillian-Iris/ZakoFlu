import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';

  @override
  Future<String?> getApplicationDocumentsPath() async => '$root/docs';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a corrupt cache copy falls back to the network instead of completing',
    () async {
      final tmp = await Directory.systemTemp.createTemp('kiko-cache-check-');
      final originalProvider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _FakePathProvider(tmp.path);
      debugAppStateDirectoryProvider = () async => tmp;
      DownloadService.instance.debugResetTaskStorageDirectory();
      addTearDown(() async {
        PathProviderPlatform.instance = originalProvider;
        debugAppStateDirectoryProvider = null;
        await Hive.close();
        await tmp.delete(recursive: true);
      });
      Hive.init('${tmp.path}/hive');
      SharedPreferences.setMockInitialValues({
        'custom_download_path': '${tmp.path}/downloads',
      });
      await StorageService.init();
      await Directory('${tmp.path}/downloads').create(recursive: true);

      final payload = List<int>.generate(256, (index) => index % 251);
      var networkRequests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        networkRequests++;
        request.response.statusCode = 200;
        request.response.headers.set('content-length', payload.length);
        request.response.add(payload);
        await request.response.close();
      });
      final url = 'http://127.0.0.1:${server.port}/file.txt';

      const hash = 'cache-validation-hash';
      final cacheDir = Directory('${tmp.path}/cache/kikoeru_audio_cache');
      await cacheDir.create(recursive: true);
      final cachedFile = File('${cacheDir.path}/$hash.audio');
      await cachedFile.writeAsBytes(payload);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        'audio_cache_meta_$hash',
        DateTime.now().millisecondsSinceEpoch,
      );
      // Corrupt the cache after it was written; task creation must not trust it.
      await cachedFile.writeAsString('bad');

      final service = DownloadService.instance;
      final task = await service.addTask(
        workId: 991001,
        workTitle: 'cache-check',
        fileName: 'file.txt',
        downloadUrl: url,
        requestOwner: DownloadService.currentRequestOwner(),
        hash: hash,
        totalBytes: payload.length,
      );

      final deadline = DateTime.now().add(const Duration(seconds: 10));
      late DownloadTask settled;
      while (DateTime.now().isBefore(deadline)) {
        settled = service.tasks.firstWhere((item) => item.id == task.id);
        if (settled.status == DownloadStatus.completed ||
            settled.status == DownloadStatus.failed) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(settled.status, DownloadStatus.completed);
      expect(networkRequests, greaterThanOrEqualTo(1));
      final downloaded = await File(
        '${tmp.path}/downloads/991001/file.txt',
      ).readAsBytes();
      expect(downloaded, payload);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
