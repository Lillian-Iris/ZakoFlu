import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/models/transcode_format.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/resumable_downloader.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:kikoeru_flutter/src/services/transcode_marker_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

Future<DownloadTask> _waitForTerminal(
  DownloadService service,
  String id,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  while (DateTime.now().isBefore(deadline)) {
    final task = service.tasks.firstWhere((t) => t.id == id);
    if (task.status == DownloadStatus.completed ||
        task.status == DownloadStatus.failed) {
      return task;
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  return service.tasks.firstWhere((t) => t.id == id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'non-audio download skips audio verification and rejects empty files',
    () async {
      final tmp = await Directory.systemTemp.createTemp('svc-non-audio-');
      debugAppStateDirectoryProvider = () async => tmp;
      addTearDown(() async {
        debugAppStateDirectoryProvider = null;
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      Hive.init('${tmp.path}/hive');
      addTearDown(Hive.close);
      SharedPreferences.setMockInitialValues({
        'custom_download_path': tmp.path,
        TranscodeFormat.preferenceKey: TranscodeFormat.flac.value,
      });
      await StorageService.init();

      final subtitle = utf8.encode(
        '1\n00:00:00,000 --> 00:00:01,000\nHello subtitle\n',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (req.uri.path == '/empty.srt') {
          req.response.statusCode = 200;
          req.response.headers.set('content-length', 0);
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        req.response.headers.set('content-length', subtitle.length);
        req.response.add(subtitle);
        await req.response.close();
      });

      final service = DownloadService.instance;
      final okTask = await service.addTask(
        workId: 990004,
        workTitle: 'non-audio-verification',
        fileName: 'track.srt',
        downloadUrl: 'http://127.0.0.1:${server.port}/ok.srt',
        requestOwner: DownloadService.currentRequestOwner(),
        hash: null,
        totalBytes: subtitle.length,
      );
      final badTask = await service.addTask(
        workId: 990004,
        workTitle: 'non-audio-verification',
        fileName: 'empty.srt',
        downloadUrl: 'http://127.0.0.1:${server.port}/empty.srt',
        requestOwner: DownloadService.currentRequestOwner(),
        hash: null,
      );
      addTearDown(() async {
        for (final task in [okTask, badTask]) {
          try {
            await service.deleteTask(task.id);
          } catch (_) {}
        }
      });

      final completed = await _waitForTerminal(service, okTask.id);
      expect(
        completed.status,
        DownloadStatus.completed,
        reason: completed.error,
      );
      expect(completed.error, isNull);

      final workDir = await service.getWorkDirectory(okTask.workId);
      final okPath = p.join(workDir.path, okTask.fileName);
      expect(await File(okPath).readAsBytes(), subtitle);
      expect(
        await File(ResumableDownloader.partFilePath(okPath)).exists(),
        isFalse,
      );
      expect(
        await File(ResumableDownloader.metaFilePath(okPath)).exists(),
        isFalse,
      );
      expect(
        await TranscodeMarkerService.instance.entryFor(
          workDir,
          okTask.fileName,
        ),
        isNull,
      );

      final failed = await _waitForTerminal(service, badTask.id);
      expect(failed.status, DownloadStatus.failed);
      expect(failed.error, contains('文件校验失败'));
      expect(failed.error, contains('文件为空'));
      expect(failed.downloadedBytes, 0);

      final badPath = p.join(workDir.path, badTask.fileName);
      expect(await File(badPath).exists(), isFalse);
      expect(
        await File(ResumableDownloader.partFilePath(badPath)).exists(),
        isFalse,
      );
      expect(
        await File(ResumableDownloader.metaFilePath(badPath)).exists(),
        isFalse,
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
