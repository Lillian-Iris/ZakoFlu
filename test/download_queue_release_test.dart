import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/models/transcode_format.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/audio_transcode_service.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

Uint8List _makeWav(int pcmBytes) {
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

Future<DownloadTask> _waitForTask(
  DownloadService service,
  String id,
  bool Function(DownloadTask task) predicate,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (DateTime.now().isBefore(deadline)) {
    final task = service.tasks.firstWhere((t) => t.id == id);
    if (predicate(task)) return task;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return service.tasks.firstWhere((t) => t.id == id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'a finished download releases its queue slot while transcoding continues',
    () async {
      if (!Platform.isLinux) return;
      final tmp = await Directory.systemTemp.createTemp('svc-queue-release-');
      debugAppStateDirectoryProvider = () async => tmp;
      addTearDown(() async {
        debugAppStateDirectoryProvider = null;
        AudioTranscodeService.debugTranscodeFileOverride = null;
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      Hive.init('${tmp.path}/hive');
      addTearDown(Hive.close);
      SharedPreferences.setMockInitialValues({
        'custom_download_path': tmp.path,
        DownloadService.maxConcurrentDownloadsKey: 1,
        TranscodeFormat.preferenceKey: TranscodeFormat.flac.value,
      });
      await StorageService.init();

      final wavA = _makeWav(32 * 1024);
      final wavB = _makeWav(32 * 1024);
      var requestsA = 0;
      var requestsB = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final isA = req.uri.path.endsWith('a.wav');
        if (isA) {
          requestsA++;
        } else {
          requestsB++;
        }
        final data = isA ? wavA : wavB;
        req.response.statusCode = 200;
        req.response.headers.set('content-length', data.length);
        req.response.add(data);
        await req.response.close();
      });

      final transcodeStarted = Completer<void>();
      final releaseFirstTranscode = Completer<TranscodeResult>();
      var transcodeCalls = 0;
      AudioTranscodeService.debugTranscodeFileOverride = () {
        transcodeCalls++;
        if (transcodeCalls == 1) {
          if (!transcodeStarted.isCompleted) transcodeStarted.complete();
          return releaseFirstTranscode.future;
        }
        return Future.value(
          TranscodeResult.ok(
            convertedSize: 1,
            originalSize: 1,
            format: TranscodeFormat.flac,
          ),
        );
      };

      final service = DownloadService.instance;
      final baseUrl = 'http://127.0.0.1:${server.port}';
      final taskA = await service.addTask(
        workId: 990101,
        workTitle: 'queue-release-a',
        fileName: 'a.wav',
        downloadUrl: '$baseUrl/a.wav',
        requestOwner: DownloadService.currentRequestOwner(),
        hash: null,
        totalBytes: wavA.length,
      );
      final taskB = await service.addTask(
        workId: 990102,
        workTitle: 'queue-release-b',
        fileName: 'b.wav',
        downloadUrl: '$baseUrl/b.wav',
        requestOwner: DownloadService.currentRequestOwner(),
        hash: null,
        totalBytes: wavB.length,
      );
      addTearDown(() async {
        if (!releaseFirstTranscode.isCompleted) {
          releaseFirstTranscode.complete(
            TranscodeResult.ok(
              convertedSize: 1,
              originalSize: 1,
              format: TranscodeFormat.flac,
            ),
          );
        }
        for (final task in [taskA, taskB]) {
          try {
            await service.deleteTask(task.id);
          } catch (_) {}
        }
      });

      await transcodeStarted.future.timeout(const Duration(seconds: 10));
      final requestDeadline = DateTime.now().add(const Duration(seconds: 10));
      while (requestsB == 0 && DateTime.now().isBefore(requestDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final second = service.tasks.firstWhere((task) => task.id == taskB.id);
      expect(second.status, isNot(DownloadStatus.pending));
      expect(requestsB, greaterThanOrEqualTo(1));
      expect(requestsA, greaterThanOrEqualTo(1));

      final first = service.tasks.firstWhere((task) => task.id == taskA.id);
      expect(first.status, DownloadStatus.converting);
      expect(releaseFirstTranscode.isCompleted, isFalse);

      // Delete must still wait for the detached transcode to settle.
      var deleteFinished = false;
      final deleteFuture = service.deleteTask(taskA.id).then((_) {
        deleteFinished = true;
      });
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(deleteFinished, isFalse);

      releaseFirstTranscode.complete(
        TranscodeResult.ok(
          convertedSize: 1,
          originalSize: 1,
          format: TranscodeFormat.flac,
        ),
      );
      await deleteFuture.timeout(const Duration(seconds: 10));
      expect(await File('${tmp.path}/990101/a.wav').exists(), isFalse);
      await _waitForTask(
        service,
        taskB.id,
        (task) =>
            task.status == DownloadStatus.completed ||
            task.status == DownloadStatus.failed,
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
