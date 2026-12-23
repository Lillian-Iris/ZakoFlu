import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/transcode_format.dart';
import 'package:kikoeru_flutter/src/services/local_work_metadata_service.dart';
import 'package:kikoeru_flutter/src/services/offline_local_file_scanner.dart';
import 'package:kikoeru_flutter/src/services/transcode_marker_service.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory workDir;

  setUp(() async {
    workDir = await Directory.systemTemp.createTemp('zakoflu_marker_test_');
  });

  tearDown(() async {
    if (await workDir.exists()) {
      await workDir.delete(recursive: true);
    }
  });

  Future<File> writeTrack(String relativePath, int size) async {
    final file = File(p.joinAll([workDir.path, ...relativePath.split('/')]));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List<int>.filled(size, 1));
    return file;
  }

  test('marker file is dot-prefixed and skipped by existing scanners', () {
    expect(TranscodeMarkerService.markerFileName.startsWith('.'), isTrue);
    expect(
      LocalWorkMetadataService.shouldSkipMetadataFile(
        TranscodeMarkerService.markerFileName,
        isRoot: true,
      ),
      isTrue,
    );
  });

  test(
    'markTranscoded writes validated entry and keeps original file name',
    () async {
      final track = await writeTrack('disc1/01.wav', 64);
      await TranscodeMarkerService.instance.markTranscoded(
        workDir,
        relativePath: 'disc1/01.wav',
        format: TranscodeFormat.flac,
        size: 64,
        originalSize: 128,
      );

      final markerFile = TranscodeMarkerService.instance.markerFile(workDir);
      expect(await markerFile.exists(), isTrue);
      final decoded =
          jsonDecode(await markerFile.readAsString()) as Map<String, dynamic>;
      expect(decoded['version'], 1);
      final entries = decoded['entries'] as Map<String, dynamic>;
      expect(entries.keys, contains('disc1/01.wav'));
      expect((entries['disc1/01.wav'] as Map)['codec'], 'flac');

      final entry = await TranscodeMarkerService.instance.entryFor(
        workDir,
        'disc1/01.wav',
      );
      expect(entry, isNotNull);
      expect(entry!.format, TranscodeFormat.flac);
      expect(entry.size, 64);
      expect(await track.exists(), isTrue);
      expect(p.basename(track.path), '01.wav');
    },
  );

  test('stale marker entry is ignored when file size changes', () async {
    final track = await writeTrack('01.wav', 64);
    await TranscodeMarkerService.instance.markTranscoded(
      workDir,
      relativePath: '01.wav',
      format: TranscodeFormat.aac,
      size: 64,
    );
    expect(
      await TranscodeMarkerService.instance.entryFor(workDir, '01.wav'),
      isNotNull,
    );

    // Simulate the file being replaced externally.
    await track.writeAsBytes(List<int>.filled(96, 2));
    final entries = await TranscodeMarkerService.instance.readValidatedEntries(
      workDir,
    );
    expect(entries, isEmpty);
    expect(
      await TranscodeMarkerService.instance.entryFor(workDir, '01.wav'),
      isNull,
    );
  });

  test('removeEntry deletes marker file when last entry is removed', () async {
    await writeTrack('01.wav', 16);
    await TranscodeMarkerService.instance.markTranscoded(
      workDir,
      relativePath: '01.wav',
      format: TranscodeFormat.opus,
      size: 16,
    );
    final markerFile = TranscodeMarkerService.instance.markerFile(workDir);
    expect(await markerFile.exists(), isTrue);

    await TranscodeMarkerService.instance.removeEntry(workDir, '01.wav');
    expect(await markerFile.exists(), isFalse);
  });

  test('concurrent markTranscoded calls keep every entry', () async {
    await Future.wait([
      for (var i = 0; i < 20; i++)
        TranscodeMarkerService.instance.markTranscoded(
          workDir,
          relativePath: 'f$i.wav',
          format: TranscodeFormat.flac,
          size: i + 1,
        ),
    ]);
    final entries = await TranscodeMarkerService.instance.read(workDir);
    expect(entries.length, 20);
    for (var i = 0; i < 20; i++) {
      expect(entries['f$i.wav']?.size, i + 1);
    }
  });

  test('coversAll requires a validated marker for every requested WAV', () {
    final entry = TranscodeMarkerEntry(
      codec: 'flac',
      size: 64,
      convertedAt: DateTime(2024),
    );
    final markers = {'a.wav': entry, 'disc/b.wav': entry};

    expect(
      TranscodeMarkerService.coversAll(['a.wav', 'disc\\b.wav'], markers),
      isTrue,
    );
    expect(
      TranscodeMarkerService.coversAll(['a.wav', 'disc/missing.wav'], markers),
      isFalse,
    );
  });

  test('carriedOriginalSize survives a second conversion of the same file', () {
    final marker = TranscodeMarkerEntry(
      codec: 'aac',
      size: 50,
      originalSize: 500,
      convertedAt: DateTime(2024),
    );

    expect(
      TranscodeMarkerService.carriedOriginalSize(marker, sourceSize: 50),
      500,
    );
    expect(
      TranscodeMarkerService.carriedOriginalSize(marker, sourceSize: 500),
      isNull,
    );
    expect(
      TranscodeMarkerService.carriedOriginalSize(null, sourceSize: 50),
      isNull,
    );
  });

  test('offline scanner does not list marker or temp files', () async {
    await writeTrack('01.wav', 32);
    final marker = TranscodeMarkerService.instance.markerFile(workDir);
    await marker.writeAsString('{"version":1,"entries":{}}');
    await File(p.join(workDir.path, '.zakoflu_tmp_1.flac')).writeAsBytes([1]);

    final result = await const OfflineLocalFileScanner().scan(
      fileTree: const [],
      workDirPath: workDir.path,
    );
    final titles = result.files
        .whereType<Map>()
        .map((item) => item['title']?.toString() ?? '')
        .toList();
    expect(titles, contains('01.wav'));
    expect(titles, isNot(contains(TranscodeMarkerService.markerFileName)));
    expect(titles.any((t) => t.startsWith('.zakoflu')), isFalse);
  });

  test('legacy ALAC markers and preferences are still understood', () async {
    await writeTrack('old.wav', 32);
    await TranscodeMarkerService.instance.markTranscoded(
      workDir,
      relativePath: 'old.wav',
      format: TranscodeFormat.alac,
      size: 32,
    );

    final entry =
        await TranscodeMarkerService.instance.entryFor(workDir, 'old.wav');
    expect(entry?.codec, 'alac');
    expect(entry?.format, TranscodeFormat.alac);
    expect(TranscodeFormat.targets, isNot(contains(TranscodeFormat.alac)));
    expect(
      TranscodeFormat.fromPreferenceValue('alac'),
      TranscodeFormat.flac,
    );
    expect(TranscodeFormat.fromPreferenceValue('opus'), TranscodeFormat.opus);
  });
}
