import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

Future<DownloadTask> _waitForTerminal(
  DownloadService service,
  String id,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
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
    'DownloadService downloads a large file through segmented ranges',
    () async {
      final tmp = await Directory.systemTemp.createTemp('svc-segmented-');
      debugAppStateDirectoryProvider = () async => tmp;
      addTearDown(() async {
        debugAppStateDirectoryProvider = null;
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      Hive.init('${tmp.path}/hive');
      addTearDown(Hive.close);
      SharedPreferences.setMockInitialValues({
        'custom_download_path': tmp.path,
        'max_concurrent_downloads': 2,
        'transcode_after_download_format': 'none',
      });
      await StorageService.init();

      const total = 8 * 1024 * 1024 + 4096;
      final data = Uint8List.fromList(
        List<int>.generate(total, (i) => (i * 17 + 3) & 0xFF),
      );
      var requests = 0;
      final ranges = <String?>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        requests++;
        final rangeHeader = req.headers.value('range');
        ranges.add(rangeHeader);
        if (rangeHeader != null) {
          final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader)!;
          final start = int.parse(match.group(1)!);
          final end = match.group(2)!.isEmpty
              ? total - 1
              : int.parse(match.group(2)!);
          req.response.statusCode = 206;
          req.response.headers.set('content-range', 'bytes $start-$end/$total');
          req.response.headers.set('content-length', end - start + 1);
          req.response.add(data.sublist(start, end + 1));
        } else {
          req.response.statusCode = 200;
          req.response.headers.set('content-length', total);
          req.response.add(data);
        }
        await req.response.close();
      });

      final service = DownloadService.instance;
      final task = await service.addTask(
        workId: 990005,
        workTitle: 'segmented-service',
        fileName: 'track.bin',
        downloadUrl: 'http://127.0.0.1:${server.port}/track.bin',
        requestOwner: DownloadService.currentRequestOwner(),
        hash: null,
        totalBytes: total,
      );
      addTearDown(() async {
        try {
          await service.deleteTask(task.id);
        } catch (_) {}
      });

      final completed = await _waitForTerminal(service, task.id);
      expect(
        completed.status,
        DownloadStatus.completed,
        reason: completed.error,
      );
      expect(completed.error, isNull);
      expect(completed.totalBytes, total);
      expect(completed.downloadedBytes, total);

      final workDir = await service.getWorkDirectory(task.workId);
      final filePath = p.join(workDir.path, task.fileName);
      expect(await File(filePath).readAsBytes(), data);
      // max_concurrent_downloads=2 still gives four segments per file:
      // probe + 4 segments.
      expect(requests, 5);
      expect(ranges, contains('bytes=0-0'));
      expect(ranges.where((range) => range == 'bytes=0-0').length, 1);
      expect(ranges.where((range) => range == null), isEmpty);
      expect(
        ranges.where((range) => range != null && range != 'bytes=0-0').length,
        4,
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
