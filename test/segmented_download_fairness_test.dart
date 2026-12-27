import 'dart:async';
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
    'five simultaneous downloads all receive a connection',
    () async {
      final tmp = await Directory.systemTemp.createTemp('svc-fair-');
      debugAppStateDirectoryProvider = () async => tmp;
      addTearDown(() async {
        debugAppStateDirectoryProvider = null;
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      Hive.init('${tmp.path}/hive');
      addTearDown(Hive.close);
      SharedPreferences.setMockInitialValues({
        'custom_download_path': tmp.path,
        'max_concurrent_downloads': 5,
        'transcode_after_download_format': 'none',
      });
      await StorageService.init();

      const total = 8 * 1024 * 1024;
      final data = Uint8List.fromList(
        List<int>.generate(total, (i) => (i * 13 + 5) & 0xFF),
      );
      final arrived = <int>{};
      final allStarted = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final index = int.parse(req.uri.path.replaceAll('/', ''));
        final rangeHeader = req.headers.value('range');
        if (rangeHeader == null) {
          req.response.statusCode = 200;
          req.response.headers.set('content-length', total);
          req.response.add(data);
          await req.response.close();
          return;
        }
        final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader)!;
        final start = int.parse(match.group(1)!);
        final end = match.group(2)!.isEmpty
            ? total - 1
            : int.parse(match.group(2)!);
        final isProbe = start == 0 && end == 0;
        if (!isProbe) {
          arrived.add(index);
          if (arrived.length == 5 && !allStarted.isCompleted) {
            allStarted.complete();
          }
          // Hold segment responses until every task has a segment request in
          // flight. A starved task would never reach the server.
          await allStarted.future;
        }
        req.response.statusCode = 206;
        req.response.headers.set('content-range', 'bytes $start-$end/$total');
        req.response.headers.set('content-length', end - start + 1);
        req.response.add(data.sublist(start, end + 1));
        await req.response.close();
      });

      final service = DownloadService.instance;
      final tasks = <DownloadTask>[];
      for (var i = 0; i < 5; i++) {
        tasks.add(
          await service.addTask(
            workId: 990010 + i,
            workTitle: 'fairness-$i',
            fileName: 'track.bin',
            downloadUrl: 'http://127.0.0.1:${server.port}/$i',
            requestOwner: DownloadService.currentRequestOwner(),
            hash: null,
            totalBytes: total,
          ),
        );
      }
      addTearDown(() async {
        for (final task in tasks) {
          try {
            await service.deleteTask(task.id);
          } catch (_) {}
        }
      });

      final results = <DownloadTask>[];
      for (final task in tasks) {
        results.add(await _waitForTerminal(service, task.id));
      }
      for (var i = 0; i < 5; i++) {
        expect(
          results[i].status,
          DownloadStatus.completed,
          reason: results[i].error,
        );
        expect(results[i].downloadedBytes, total);
        final workDir = await service.getWorkDirectory(results[i].workId);
        final filePath = p.join(workDir.path, results[i].fileName);
        expect(await File(filePath).readAsBytes(), data);
      }
      expect(allStarted.isCompleted, isTrue);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
