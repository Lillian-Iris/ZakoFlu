import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'initialize(syncDisk: false) loads cached tasks before disk sync',
    () async {
      final tmp = await Directory.systemTemp.createTemp('kiko-startup-');
      debugAppStateDirectoryProvider = () async => tmp;
      DownloadService.instance.debugResetTaskStorageDirectory();
      DownloadService.instance.debugResetTaskStorageDirectory();
      addTearDown(() async {
        debugAppStateDirectoryProvider = null;
        await Hive.close();
        await tmp.delete(recursive: true);
      });
      Hive.init('${tmp.path}/hive');
      final root = Directory('${tmp.path}/downloads');
      await root.create(recursive: true);
      SharedPreferences.setMockInitialValues({
        'custom_download_path': root.path,
      });
      await StorageService.init();

      // Create a work folder that is not in the cached task list yet.
      final workDir = Directory('${root.path}/RJ0123456 Sample');
      await workDir.create(recursive: true);
      await File('${workDir.path}/work_metadata.json').writeAsString(
        jsonEncode({
          'id': 123456,
          'title': 'Sample Work',
          'children': [
            {'type': 'audio', 'title': 'track.wav', 'hash': 'h1'},
          ],
        }),
      );
      await File('${workDir.path}/track.wav').writeAsBytes(List.filled(32, 1));

      final cached = DownloadTask(
        id: '123456:path:cached.wav',
        workId: 123456,
        workTitle: 'Sample Work',
        fileName: 'cached.wav',
        downloadUrl: '',
        status: DownloadStatus.completed,
        createdAt: DateTime(2026, 1, 1),
      );
      await StorageService.setString(
        'download_tasks',
        jsonEncode([cached.toJson()]),
      );

      final service = DownloadService.instance;
      final stateEvents = <int>[];
      final sub = service.taskStateStream.listen(
        (tasks) => stateEvents.add(tasks.length),
      );
      addTearDown(sub.cancel);

      await service.initialize(syncDisk: false);

      // Cached task is available immediately; the disk-only file has not been
      // scanned yet because the full sync was deferred.
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('download_tasks'), isFalse);
      expect(service.tasks.map((t) => t.id), contains(cached.id));
      expect(service.tasks.length, 1);
      await Future<void>.delayed(Duration.zero);
      expect(stateEvents, contains(1));

      await service.syncDownloadedFiles();

      // The deferred sync discovers the on-disk file, drops the missing cached
      // task, and attaches the parsed work metadata once per work.
      expect(service.tasks.length, 1);
      final scanned = service.tasks.single;
      expect(scanned.fileName, 'track.wav');
      expect(scanned.totalBytes, 32);
      expect(scanned.downloadedBytes, 32);
      expect(scanned.status, DownloadStatus.completed);
      expect(scanned.workTitle, 'Sample Work');
      expect(scanned.workMetadata, isNotNull);
      expect(scanned.workMetadata!['title'], 'Sample Work');
    },
  );

  test('initialize settles interrupted pending/downloading tasks', () async {
    final tmp = await Directory.systemTemp.createTemp('kiko-startup-state-');
    debugAppStateDirectoryProvider = () async => tmp;
    DownloadService.instance.debugResetTaskStorageDirectory();
    addTearDown(() async {
      debugAppStateDirectoryProvider = null;
      await Hive.close();
      await tmp.delete(recursive: true);
    });
    Hive.init('${tmp.path}/hive');
    SharedPreferences.setMockInitialValues({
      'custom_download_path': '${tmp.path}/downloads',
    });
    await StorageService.init();

    DownloadTask task(int id, DownloadStatus status) => DownloadTask(
      id: '$id:path:$id.wav',
      workId: id,
      workTitle: 'work-$id',
      fileName: '$id.wav',
      downloadUrl: '',
      status: status,
      createdAt: DateTime(2026, 1, 1),
    );
    final tasks = [
      task(1001, DownloadStatus.pending),
      task(1002, DownloadStatus.downloading),
      task(1003, DownloadStatus.converting),
    ];
    await StorageService.setString(
      'download_tasks',
      jsonEncode(tasks.map((task) => task.toJson()).toList()),
    );

    final service = DownloadService.instance;
    await service.initialize(syncDisk: false);

    DownloadTask find(int id) =>
        service.tasks.firstWhere((task) => task.workId == id);
    expect(find(1001).status, DownloadStatus.paused);
    expect(find(1002).status, DownloadStatus.paused);
    expect(find(1003).status, DownloadStatus.completed);
  });

  test('a corrupt task record does not discard the other tasks', () async {
    final tmp = await Directory.systemTemp.createTemp('kiko-startup-corrupt-');
    debugAppStateDirectoryProvider = () async => tmp;
    DownloadService.instance.debugResetTaskStorageDirectory();
    addTearDown(() async {
      debugAppStateDirectoryProvider = null;
      await Hive.close();
      await tmp.delete(recursive: true);
    });
    Hive.init('${tmp.path}/hive');
    SharedPreferences.setMockInitialValues({
      'custom_download_path': '${tmp.path}/downloads',
    });
    await StorageService.init();

    final valid = DownloadTask(
      id: '1004:path:good.wav',
      workId: 1004,
      workTitle: 'good',
      fileName: 'good.wav',
      downloadUrl: '',
      status: DownloadStatus.paused,
      createdAt: DateTime(2026, 1, 1),
    );
    await StorageService.setString(
      'download_tasks',
      jsonEncode([
        valid.toJson(),
        {'id': 'broken'},
      ]),
    );

    final service = DownloadService.instance;
    await service.initialize(syncDisk: false);

    expect(service.tasks.map((task) => task.workId), [1004]);
  });
}
