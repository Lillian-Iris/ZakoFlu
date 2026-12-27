import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/models/transcode_format.dart';
import 'package:kikoeru_flutter/src/services/audio_transcode_service.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/pending_transcode_store.dart';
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
    'auto-transcode download verifies source and output once',
    () async {
      if (!Platform.isLinux) return;
      final transcode = AudioTranscodeService.instance;
      if (!await transcode.isAvailable()) return;

      final tmp = await Directory.systemTemp.createTemp('svc-auto-transcode-');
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

      final wav = _makeWavData(64 * 1024);
      var requests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        requests++;
        req.response.statusCode = 200;
        req.response.headers.set('content-length', wav.length);
        req.response.add(wav);
        await req.response.close();
      });

      final service = DownloadService.instance;
      final url = 'http://127.0.0.1:${server.port}/auto.wav';
      final task = await service.addTask(
        workId: 990003,
        workTitle: 'auto-transcode-integration',
        fileName: 'auto.wav',
        downloadUrl: url,
        requestOwner: DownloadService.currentRequestOwner(),
        hash: null,
        totalBytes: wav.length,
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
      expect(requests, 1);

      final workDir = await service.getWorkDirectory(task.workId);
      final filePath = p.join(workDir.path, task.fileName);
      final bytes = await File(filePath).readAsBytes();
      expect(String.fromCharCodes(bytes.take(4)), 'fLaC');
      expect(completed.totalBytes, bytes.length);
      expect(completed.downloadedBytes, bytes.length);

      final marker = await TranscodeMarkerService.instance.entryFor(
        workDir,
        'auto.wav',
      );
      expect(marker, isNotNull);
      expect(marker!.format, TranscodeFormat.flac);
      expect(marker.size, bytes.length);
      expect(marker.originalSize, wav.length);
      expect(
        await PendingTranscodeStore.instance.loadPendingBatches(),
        isEmpty,
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
