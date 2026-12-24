import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/pending_transcode.dart';
import 'package:kikoeru_flutter/src/models/transcode_format.dart';
import 'package:kikoeru_flutter/src/models/transcode_task.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/failed_transcode_store.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory baseDir;

  setUp(() async {
    baseDir = await Directory.systemTemp.createTemp('zakoflu_failed_test_');
    debugAppStateDirectoryProvider = () async => baseDir;
  });

  tearDown(() async {
    debugAppStateDirectoryProvider = null;
    if (await baseDir.exists()) {
      await baseDir.delete(recursive: true);
    }
  });

  test('failed transcodes round-trip through the state file', () async {
    final store = FailedTranscodeStore();
    final failedAt = DateTime.utc(2026, 12, 24, 10, 30);
    final failures = [
      TranscodeFailure(
        id: 'failure-1',
        source: PendingTranscodeSource.auto,
        workDir: '/work/42',
        relativePath: 'disc/01.wav',
        format: TranscodeFormat.opus,
        failedAt: failedAt,
        originalSize: 1234,
        downloadTaskId: '42:path:01.wav',
        workTitle: 'Test work',
        errorCode: 'encodeFailed',
        errorDetail: 'encoder stopped',
      ),
      TranscodeFailure(
        id: 'failure-2',
        source: PendingTranscodeSource.manual,
        workDir: '/work/43',
        relativePath: '02.wav',
        format: TranscodeFormat.flac,
        failedAt: failedAt.add(const Duration(minutes: 1)),
      ),
    ];

    await store.save(failures);
    final loaded = await store.load();

    expect(loaded, hasLength(2));
    expect(loaded.first.id, 'failure-1');
    expect(loaded.first.source, PendingTranscodeSource.auto);
    expect(loaded.first.format, TranscodeFormat.opus);
    expect(loaded.first.failedAt, failedAt);
    expect(loaded.first.originalSize, 1234);
    expect(loaded.first.downloadTaskId, '42:path:01.wav');
    expect(loaded.first.workTitle, 'Test work');
    expect(loaded.first.errorCode, 'encodeFailed');
    expect(loaded.first.errorDetail, 'encoder stopped');
    expect(loaded.last.errorDetail, isNull);

    final stateDir = await getZakoFluStateDirectory();
    final file = File(p.join(stateDir.path, FailedTranscodeStore.fileName));
    final decoded = jsonDecode(await file.readAsString());
    expect(decoded['version'], 1);
    expect((decoded['failures'] as List), hasLength(2));
  });

  test('malformed records are skipped when loading', () async {
    final stateDir = await getZakoFluStateDirectory();
    final file = File(p.join(stateDir.path, FailedTranscodeStore.fileName));
    await file.writeAsString(
      jsonEncode({
        'version': 1,
        'failures': [
          {'id': 'broken'},
          {
            'id': 'valid',
            'source': 'manual',
            'workDir': '/work',
            'relativePath': '03.wav',
            'format': 'aac',
            'failedAt': '2026-12-24T10:30:00.000Z',
            'errorDetail': 'boom',
          },
        ],
      }),
    );

    final loaded = await FailedTranscodeStore().load();
    expect(loaded, hasLength(1));
    expect(loaded.single.id, 'valid');
    expect(loaded.single.errorDetail, 'boom');
  });
}
