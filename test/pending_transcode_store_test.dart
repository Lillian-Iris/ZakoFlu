import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/pending_transcode.dart';
import 'package:kikoeru_flutter/src/models/transcode_format.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/pending_transcode_store.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory baseDir;
  late Directory stateDir;

  setUp(() async {
    baseDir = await Directory.systemTemp.createTemp('zakoflu_pending_test_');
    stateDir = Directory(p.join(baseDir.path, 'state'));
    await stateDir.create(recursive: true);
    debugAppStateDirectoryProvider = () async => stateDir;
  });

  tearDown(() async {
    debugAppStateDirectoryProvider = null;
    if (await baseDir.exists()) {
      await baseDir.delete(recursive: true);
    }
  });

  test('manual batch keeps remaining files and status', () async {
    final store = PendingTranscodeStore.instance;
    final id = await store.createManualBatch(
      workDir: '/tmp/work',
      format: TranscodeFormat.opus,
      relativePaths: ['a.wav', 'disc/b.wav'],
      originalSizes: {'a.wav': 100, 'disc/b.wav': 200},
    );

    var pending = await store.loadPendingBatches();
    expect(pending, hasLength(1));
    expect(pending.single.id, id);
    expect(pending.single.source, PendingTranscodeSource.manual);
    expect(pending.single.format, TranscodeFormat.opus);
    expect(pending.single.remainingCount, 2);
    expect(pending.single.entries.last.originalSize, 200);

    await store.updateEntryStatus(
      batchId: id,
      relativePath: 'a.wav',
      status: PendingTranscodeEntryStatus.completed,
    );
    pending = await store.loadPendingBatches();
    expect(pending.single.remainingCount, 1);
    expect(pending.single.remainingEntries.single.relativePath, 'disc/b.wav');

    await store.updateEntryStatus(
      batchId: id,
      relativePath: 'disc/b.wav',
      status: PendingTranscodeEntryStatus.failed,
      error: 'boom',
    );
    pending = await store.loadPendingBatches();
    expect(pending.single.remainingCount, 1);
    expect(pending.single.remainingEntries.single.error, 'boom');

    await store.removeBatch(id);
    pending = await store.loadPendingBatches();
    expect(pending, isEmpty);
  });

  test('automatic batch records target, work dir and download task', () async {
    final store = PendingTranscodeStore.instance;
    final id = await store.createAutoBatch(
      workDir: '/tmp/work',
      relativePath: '01.wav',
      format: TranscodeFormat.flac,
      downloadTaskId: '42:hash:abc',
      originalSize: 1234,
    );

    final pending = await store.loadPendingBatches();
    expect(pending, hasLength(1));
    final batch = pending.single;
    expect(batch.id, id);
    expect(batch.source, PendingTranscodeSource.auto);
    expect(batch.format, TranscodeFormat.flac);
    expect(batch.workDir, '/tmp/work');
    expect(batch.downloadTaskId, '42:hash:abc');
    expect(batch.entries.single.relativePath, '01.wav');
    expect(batch.entries.single.originalSize, 1234);

    final file = File(
      p.join(
        (await getZakoFluStateDirectory()).path,
        PendingTranscodeStore.fileName,
      ),
    );
    final decoded = jsonDecode(await file.readAsString());
    expect(decoded['version'], 1);
    expect((decoded['batches'] as List).single['format'], 'flac');
  });

  test(
    'a cancelled entry is removed while the rest of the batch remains',
    () async {
      final store = PendingTranscodeStore.instance;
      final id = await store.createManualBatch(
        workDir: '/tmp/work',
        format: TranscodeFormat.opus,
        relativePaths: ['a.wav', 'disc/b.wav'],
      );

      await store.removeEntry(batchId: id, relativePath: 'a.wav');
      var pending = await store.loadPendingBatches();
      expect(pending, hasLength(1));
      expect(pending.single.entries.map((entry) => entry.relativePath), [
        'disc/b.wav',
      ]);

      await store.removeEntry(batchId: id, relativePath: 'disc/b.wav');
      pending = await store.loadPendingBatches();
      expect(pending, isEmpty);
    },
  );

  test('completed-only batch is pruned on load', () async {
    final store = PendingTranscodeStore.instance;
    final id = await store.createAutoBatch(
      workDir: '/tmp/work',
      relativePath: '01.wav',
      format: TranscodeFormat.aac,
      downloadTaskId: 'task-1',
    );
    await store.updateEntryStatus(
      batchId: id,
      relativePath: '01.wav',
      status: PendingTranscodeEntryStatus.completed,
    );

    final pending = await store.loadPendingBatches();
    expect(pending, isEmpty);
    final file = File(
      p.join(
        (await getZakoFluStateDirectory()).path,
        PendingTranscodeStore.fileName,
      ),
    );
    final decoded = jsonDecode(await file.readAsString());
    expect(decoded['batches'], isEmpty);
  });

  test('concurrent batch writes keep every batch', () async {
    final store = PendingTranscodeStore.instance;
    await Future.wait([
      for (var i = 0; i < 20; i++)
        store.createManualBatch(
          workDir: '/tmp/work$i',
          format: TranscodeFormat.aac,
          relativePaths: ['$i.wav'],
        ),
    ]);

    final pending = await store.loadPendingBatches();
    expect(pending, hasLength(20));
    expect(
      pending.map((batch) => batch.entries.single.relativePath).toSet(),
      hasLength(20),
    );
  });
}
