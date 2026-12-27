import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/resumable_downloader.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null; // allow loopback HTTP in this integration test

  test(
    'DownloadService resumes from part file after pause',
    () async {
      final tmp = await Directory.systemTemp.createTemp('svc-resume-');
      debugAppStateDirectoryProvider = () async => tmp;
      addTearDown(() => tmp.delete(recursive: true));
      addTearDown(() => debugAppStateDirectoryProvider = null);
      Hive.init('${tmp.path}/hive');
      addTearDown(Hive.close);
      SharedPreferences.setMockInitialValues({
        'custom_download_path': tmp.path,
      });
      await StorageService.init();

      final data = _makeWavData(512 * 1024);
      final requests = <String?>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final range = req.headers.value('range');
        requests.add(range);
        if (range == null) {
          req.response.statusCode = 200;
          req.response.headers.set(
            'last-modified',
            'Fri, 18 Dec 2026 18:53:35 GMT',
          );
          req.response.headers.set('content-length', data.length);
          for (var offset = 0; offset < data.length; offset += 16 * 1024) {
            final end = (offset + 16 * 1024).clamp(0, data.length);
            req.response.add(data.sublist(offset, end));
            await req.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 30));
          }
          await req.response.close();
          return;
        }
        final start = int.parse(
          RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!,
        );
        req.response.statusCode = 206;
        req.response.headers.set(
          'last-modified',
          'Fri, 18 Dec 2026 18:53:35 GMT',
        );
        req.response.headers.set(
          'content-range',
          'bytes $start-${data.length - 1}/${data.length}',
        );
        req.response.headers.set('content-length', data.length - start);
        req.response.add(data.sublist(start));
        await req.response.close();
      });

      final service = DownloadService.instance;
      final url = 'http://127.0.0.1:${server.port}/track.bin';
      final task = await service.addTask(
        workId: 990001,
        workTitle: 'resume-integration',
        fileName: 'track.bin',
        downloadUrl: url,
        requestOwner: DownloadService.currentRequestOwner(),
        hash: null,
        totalBytes: data.length,
      );
      addTearDown(() async {
        try {
          await service.deleteTask(task.id);
        } catch (_) {}
      });

      // Wait for some bytes to arrive.
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (DateTime.now().isBefore(deadline)) {
        final current = service.tasks.firstWhere((t) => t.id == task.id);
        if (current.downloadedBytes > 0 &&
            current.downloadedBytes < data.length) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final before = service.tasks.firstWhere((t) => t.id == task.id);
      expect(before.status, DownloadStatus.downloading);
      expect(before.downloadedBytes, greaterThan(0));

      await service.pauseTask(task.id);
      // Wait for downloader to unwind and status to become paused.
      final pauseDeadline = DateTime.now().add(const Duration(seconds: 5));
      while (DateTime.now().isBefore(pauseDeadline)) {
        final current = service.tasks.firstWhere((t) => t.id == task.id);
        if (current.status == DownloadStatus.paused) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final paused = service.tasks.firstWhere((t) => t.id == task.id);
      expect(paused.status, DownloadStatus.paused);

      final workDir = await service.getWorkDirectory(task.workId);
      final filePath = p.join(workDir.path, task.fileName);
      final part = File(ResumableDownloader.partFilePath(filePath));
      final partSize = await part.exists() ? await part.length() : -1;
      final meta = File(ResumableDownloader.metaFilePath(filePath));
      // ignore: avoid_print
      print(
        'after pause: partSize=$partSize metaExists=${await meta.exists()} requests=$requests',
      );

      await service.resumeTask(task.id);
      final doneDeadline = DateTime.now().add(const Duration(seconds: 10));
      var finalTask = service.tasks.firstWhere((t) => t.id == task.id);
      while (DateTime.now().isBefore(doneDeadline)) {
        finalTask = service.tasks.firstWhere((t) => t.id == task.id);
        if (finalTask.status == DownloadStatus.completed ||
            finalTask.status == DownloadStatus.failed) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      // ignore: avoid_print
      print(
        'final: status=${finalTask.status} error=${finalTask.error} requests=$requests',
      );

      expect(
        finalTask.status,
        DownloadStatus.completed,
        reason: 'error=${finalTask.error}, requests=$requests',
      );
      expect(requests.length, 2);
      expect(requests[1], isNotNull);
      expect(await File(filePath).readAsBytes(), data);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
