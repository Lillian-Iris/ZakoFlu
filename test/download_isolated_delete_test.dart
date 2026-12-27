import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/resumable_downloader.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'deleting an active isolated download waits for cleanup',
    () async {
      final tmp = await Directory.systemTemp.createTemp('svc-isolated-delete-');
      debugAppStateDirectoryProvider = () async => tmp;
      addTearDown(() async {
        debugAppStateDirectoryProvider = null;
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      Hive.init('${tmp.path}/hive');
      addTearDown(Hive.close);
      SharedPreferences.setMockInitialValues({
        'custom_download_path': tmp.path,
        'transcode_after_download_format': 'none',
      });
      await StorageService.init();

      const total = 1024 * 1024;
      final data = Uint8List.fromList(
        List<int>.generate(total, (i) => (i * 17 + 9) & 0xFF),
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        try {
          req.response.statusCode = 200;
          req.response.headers.set('content-length', total);
          for (var offset = 0; offset < total; offset += 16 * 1024) {
            req.response.add(
              data.sublist(offset, (offset + 16 * 1024).clamp(0, total)),
            );
            await req.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 30));
          }
          await req.response.close();
        } catch (_) {}
      });

      final service = DownloadService.instance;
      final task = await service.addTask(
        workId: 990021,
        workTitle: 'isolated-delete',
        fileName: 'track.bin',
        downloadUrl: 'http://127.0.0.1:${server.port}/track.bin',
        requestOwner: DownloadService.currentRequestOwner(),
        hash: null,
        totalBytes: total,
      );

      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(deadline)) {
        final current = service.tasks.firstWhere((t) => t.id == task.id);
        if (current.downloadedBytes > 0 &&
            current.status == DownloadStatus.downloading) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      await service.deleteTask(task.id);
      expect(service.tasks.any((t) => t.id == task.id), isFalse);

      final workDir = await service.getWorkDirectory(task.workId);
      final filePath = p.join(workDir.path, task.fileName);
      expect(await File(filePath).exists(), isFalse);
      expect(
        await File(ResumableDownloader.partFilePath(filePath)).exists(),
        isFalse,
      );
      expect(
        await File(ResumableDownloader.metaFilePath(filePath)).exists(),
        isFalse,
      );

      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(await File(filePath).exists(), isFalse);
      expect(
        await File(ResumableDownloader.partFilePath(filePath)).exists(),
        isFalse,
      );
      expect(
        await File(ResumableDownloader.metaFilePath(filePath)).exists(),
        isFalse,
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );
}
