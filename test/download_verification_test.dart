import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/resumable_downloader.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:kikoeru_flutter/src/services/transcode_marker_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

Uint8List _makeWavData(int pcmBytes) {
  final bytes = Uint8List(44 + pcmBytes);
  final view = ByteData.sublistView(bytes);
  void ascii(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      bytes[offset + i] = text.codeUnitAt(i);
    }
  }

  ascii(0, 'RIFF');
  view.setUint32(4, 36 + pcmBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little);
  view.setUint16(22, 1, Endian.little);
  view.setUint32(24, 8000, Endian.little);
  view.setUint32(28, 16000, Endian.little);
  view.setUint16(32, 2, Endian.little);
  view.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  view.setUint32(40, pcmBytes, Endian.little);
  for (var i = 0; i < pcmBytes; i++) {
    bytes[44 + i] = (i * 13) & 0xFF;
  }
  return bytes;
}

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
    'corrupt download is deleted/fails and can be retried',
    () async {
      final tmp = await Directory.systemTemp.createTemp('svc-verify-');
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

      final valid = _makeWavData(64 * 1024);
      final corrupt = Uint8List.fromList(List<int>.filled(valid.length, 0x42));
      var requests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        requests++;
        final body = requests == 1 ? corrupt : valid;
        req.response.statusCode = 200;
        req.response.headers.set('content-length', body.length);
        req.response.add(body);
        await req.response.close();
      });

      final service = DownloadService.instance;
      final url = 'http://127.0.0.1:${server.port}/track.wav';
      final task = await service.addTask(
        workId: 990002,
        workTitle: 'verify-integration',
        fileName: 'track.wav',
        downloadUrl: url,
        requestOwner: DownloadService.currentRequestOwner(),
        hash: null,
        totalBytes: valid.length,
      );
      addTearDown(() async {
        try {
          await service.deleteTask(task.id);
        } catch (_) {}
      });

      final failed = await _waitForTerminal(service, task.id);
      expect(failed.status, DownloadStatus.failed);
      expect(failed.error, contains('文件校验失败'));
      expect(failed.error, contains('已删除损坏文件'));
      expect(failed.downloadedBytes, 0);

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
      expect(
        await TranscodeMarkerService.instance.markerFile(workDir).exists(),
        isFalse,
      );

      // Retrying downloads the valid file again; the old error must be cleared.
      await service.resumeTask(task.id);
      final completed = await _waitForTerminal(service, task.id);
      expect(
        completed.status,
        DownloadStatus.completed,
        reason: completed.error,
      );
      expect(completed.error, isNull);
      expect(requests, 2);
      expect(await File(filePath).readAsBytes(), valid);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
