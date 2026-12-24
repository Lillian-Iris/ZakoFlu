import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/pending_transcode.dart';
import 'package:kikoeru_flutter/src/models/transcode_format.dart';
import 'package:kikoeru_flutter/src/models/transcode_task.dart';
import 'package:kikoeru_flutter/src/services/audio_transcode_service.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/failed_transcode_store.dart';
import 'package:kikoeru_flutter/src/services/pending_transcode_store.dart';
import 'package:kikoeru_flutter/src/services/transcode_task_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory baseDir;
  late Directory workDir;

  setUp(() async {
    baseDir = await Directory.systemTemp.createTemp('zakoflu_manager_test_');
    workDir = Directory('${baseDir.path}/work');
    await workDir.create();
    debugAppStateDirectoryProvider = () async => baseDir;
  });

  tearDown(() async {
    debugAppStateDirectoryProvider = null;
    if (await baseDir.exists()) {
      await baseDir.delete(recursive: true);
    }
  });

  test(
    'failed manual transcodes stay in settings and leave no pending batch',
    () async {
      final manager = TranscodeTaskManager.test();
      addTearDown(manager.dispose);

      final handle = await manager.startManualBatch(
        workDir: workDir,
        relativePaths: const ['missing.wav'],
        format: TranscodeFormat.flac,
      );
      expect(manager.activeTasks, hasLength(1));

      final summary = await handle.completion;
      expect(summary.failureCount, 1);
      expect(manager.activeTasks, isEmpty);

      final failures = manager.failedTasks;
      expect(failures, hasLength(1));
      expect(failures.single.relativePath, 'missing.wav');
      expect(failures.single.source, PendingTranscodeSource.manual);
      expect(failures.single.format, TranscodeFormat.flac);
      expect(failures.single.errorCode, isNotNull);

      expect(
        await PendingTranscodeStore.instance.loadPendingBatches(),
        isEmpty,
      );
      expect(await FailedTranscodeStore.instance.load(), hasLength(1));

      await manager.removeFailure(failures.single.id);
      expect(manager.failedTasks, isEmpty);
      expect(await FailedTranscodeStore.instance.load(), isEmpty);
    },
  );

  test(
    'auto sessions keep live state and persist unexpected failures',
    () async {
      final manager = TranscodeTaskManager.test();
      addTearDown(manager.dispose);

      final failureSession = manager.beginAutoTask(
        workDir: workDir.path,
        relativePath: 'auto-fail.wav',
        format: TranscodeFormat.opus,
        downloadTaskId: 'task-1',
        workTitle: 'Work one',
      );
      expect(manager.activeTasks, hasLength(1));
      expect(manager.activeTasks.single.source, PendingTranscodeSource.auto);

      await failureSession.markFailed(detail: 'encoder stopped', code: 'boom');
      expect(manager.activeTasks, isEmpty);
      expect(manager.failedTasks, hasLength(1));
      expect(manager.failedTasks.single.downloadTaskId, 'task-1');
      expect(manager.failedTasks.single.errorDetail, 'encoder stopped');
      expect(await FailedTranscodeStore.instance.load(), hasLength(1));

      final successSession = manager.beginAutoTask(
        workDir: workDir.path,
        relativePath: 'auto-ok.wav',
        format: TranscodeFormat.aac,
        downloadTaskId: 'task-2',
        workTitle: 'Work two',
      );
      var completed = 0;
      final subscription = manager.completionStream.listen((_) => completed++);
      addTearDown(subscription.cancel);

      await successSession.markCompleted();
      await Future<void>.delayed(Duration.zero);
      expect(manager.activeTasks, isEmpty);
      expect(completed, 1);
    },
  );

  test('cancelling a queued file removes it immediately', () async {
    final started = <String>[];
    final blockers = <Completer<void>>[];
    final firstFourStarted = Completer<void>();
    final manager = TranscodeTaskManager.test(
      transcodeFile:
          ({
            required workDir,
            required relativePath,
            required filePath,
            required format,
            onProgress,
            cancelToken,
            originalSizeHint,
          }) async {
            started.add(relativePath);
            final blocker = Completer<void>();
            blockers.add(blocker);
            if (started.length == 4) firstFourStarted.complete();
            await blocker.future;
            onProgress?.call(1);
            return TranscodeResult.ok(
              convertedSize: 100,
              originalSize: 100,
              format: format,
            );
          },
    );
    addTearDown(manager.dispose);

    final handle = await manager.startManualBatch(
      workDir: workDir,
      relativePaths: const ['01.wav', '02.wav', '03.wav', '04.wav', '05.wav'],
      format: TranscodeFormat.aac,
    );
    await firstFourStarted.future;

    expect(manager.activeTasks, hasLength(5));
    final queued = manager.activeTasks.firstWhere(
      (task) => task.stage == TranscodeTaskStage.queued,
    );
    expect(queued.relativePath, '05.wav');

    manager.cancelTask(queued.id);
    expect(manager.activeTasks.any((task) => task.id == queued.id), isFalse);
    expect(manager.activeTasks, hasLength(4));
    expect(started, hasLength(4));

    for (final blocker in blockers) {
      blocker.complete();
    }
    final summary = await handle.completion;
    expect(summary.total, 5);
    expect(summary.successCount, 4);
    expect(summary.failureCount, 0);
    expect(started, hasLength(4));
    expect(await PendingTranscodeStore.instance.loadPendingBatches(), isEmpty);
  });
}
