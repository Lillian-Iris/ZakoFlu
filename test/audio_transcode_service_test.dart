import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/transcode_format.dart';
import 'package:kikoeru_flutter/src/services/audio_transcode_service.dart';
import 'package:kikoeru_flutter/src/services/transcode_marker_service.dart';
import 'package:path/path.dart' as p;

void main() {
  test('buildFfmpegArgs keeps Edge-compatible encoder settings', () {
    expect(
      AudioTranscodeService.buildFfmpegArgs(
        TranscodeFormat.flac,
        'in.wav',
        'out.flac',
      ),
      [
        '-i',
        'in.wav',
        '-compression_level',
        '8',
        '-f',
        'flac',
        '-y',
        'out.flac',
      ],
    );
    expect(
      AudioTranscodeService.buildFfmpegArgs(
        TranscodeFormat.alac,
        'in.wav',
        'out.m4a',
      ),
      ['-i', 'in.wav', '-c:a', 'alac', '-f', 'mp4', '-y', 'out.m4a'],
    );
    expect(
      AudioTranscodeService.buildFfmpegArgs(
        TranscodeFormat.aac,
        'in.wav',
        'out.m4a',
      ),
      ['-i', 'in.wav', '-c:a', 'aac', '-b:a', '256k', '-y', 'out.m4a'],
    );
    expect(
      AudioTranscodeService.buildFfmpegArgs(
        TranscodeFormat.none,
        'in.wav',
        'out.wav',
      ),
      isEmpty,
    );
  });

  test('listWavRelativePaths finds nested WAV files and skips dot files',
      () async {
    final workDir = await Directory.systemTemp.createTemp('zakoflu_scan_');
    addTearDown(() async {
      if (await workDir.exists()) await workDir.delete(recursive: true);
    });

    Future<void> write(String relative, List<int> bytes) async {
      final file = File(p.joinAll([workDir.path, ...relative.split('/')]));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes);
    }

    await write('01.WAV', [1]);
    await write('disc1/02.wav', [1, 2]);
    await write('disc1/03.flac', [1]);
    await write('.hidden.wav', [1]);
    await write('.zakoflu_tmp_1.wav', [1]);
    await write('disc1/notes.txt', [1]);

    final files =
        await AudioTranscodeService.instance.listWavRelativePaths(workDir);
    expect(files, ['01.WAV', 'disc1/02.wav']);
  });

  test('transcodeFileInPlace rejects unsupported / invalid inputs', () async {
    final workDir = await Directory.systemTemp.createTemp('zakoflu_guard_');
    addTearDown(() async {
      if (await workDir.exists()) await workDir.delete(recursive: true);
    });
    final track = File(p.join(workDir.path, '01.wav'));
    await track.writeAsBytes([1, 2, 3]);

    final none = await AudioTranscodeService.instance.transcodeFileInPlace(
      workDir: workDir,
      relativePath: '01.wav',
      filePath: track.path,
      format: TranscodeFormat.none,
    );
    expect(none.success, isFalse);
    expect(none.error, TranscodeError.unsupportedFormat);

    final notWav = await AudioTranscodeService.instance.transcodeFileInPlace(
      workDir: workDir,
      relativePath: '01.flac',
      filePath: p.join(workDir.path, '01.flac'),
      format: TranscodeFormat.flac,
    );
    expect(notWav.success, isFalse);
    expect(notWav.error, TranscodeError.notWavFile);

    final missing = await AudioTranscodeService.instance.transcodeFileInPlace(
      workDir: workDir,
      relativePath: 'missing.wav',
      filePath: p.join(workDir.path, 'missing.wav'),
      format: TranscodeFormat.flac,
    );
    expect(missing.success, isFalse);
    expect(missing.error, TranscodeError.fileNotFound);
    expect(await track.exists(), isTrue);
  });

  test('transcodeFileInPlace keeps file name and writes validated marker',
      () async {
    final service = AudioTranscodeService.instance;
    if (!service.isPlatformSupported) return;
    if (!await service.isAvailable()) return;

    final workDir = await Directory.systemTemp.createTemp('zakoflu_e2e_');
    addTearDown(() async {
      if (await workDir.exists()) await workDir.delete(recursive: true);
    });
    final track = File(p.join(workDir.path, '01.wav'));
    final generated = await Process.run('ffmpeg', [
      '-hide_banner',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:duration=1',
      '-ar',
      '44100',
      '-ac',
      '2',
      track.path,
    ]);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
    final originalSize = await track.length();

    final result = await service.transcodeFileInPlace(
      workDir: workDir,
      relativePath: '01.wav',
      filePath: track.path,
      format: TranscodeFormat.flac,
    );
    expect(result.success, isTrue, reason: result.detail);
    expect(p.basename(track.path), '01.wav');
    expect(await track.exists(), isTrue);
    final convertedSize = await track.length();
    expect(convertedSize, lessThan(originalSize));

    final entry = await TranscodeMarkerService.instance.entryFor(
      workDir,
      '01.wav',
    );
    expect(entry, isNotNull);
    expect(entry!.format, TranscodeFormat.flac);
    expect(entry.size, convertedSize);
    expect(entry.originalSize, originalSize);

    final leftovers = await workDir
        .list()
        .map((entity) => p.basename(entity.path))
        .toList();
    expect(
      leftovers.where((name) =>
          name.startsWith('.zakoflu_tmp_') ||
          name.startsWith('.zakoflu_orig_')),
      isEmpty,
    );
  });
}
