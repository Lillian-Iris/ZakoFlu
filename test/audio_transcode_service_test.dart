import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/transcode_format.dart';
import 'package:kikoeru_flutter/src/services/audio_integrity_service.dart';
import 'package:kikoeru_flutter/src/services/audio_transcode_service.dart';
import 'package:kikoeru_flutter/src/services/transcode_marker_service.dart';
import 'package:path/path.dart' as p;

void main() {
  test('buildFfmpegArgs uses FLAC level 5 and compatible encoder settings', () {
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
        '5',
        '-f',
        'flac',
        '-y',
        'out.flac',
      ],
    );
    expect(
      AudioTranscodeService.buildFfmpegArgs(
        TranscodeFormat.opus,
        'in.wav',
        'out.opus',
      ),
      [
        '-i',
        'in.wav',
        '-af',
        'aresample=48000:resampler=soxr:precision=28:cheby=1',
        '-c:a',
        'libopus',
        '-b:a',
        '192k',
        '-application',
        'audio',
        '-vbr',
        'on',
        '-compression_level',
        '10',
        '-frame_duration',
        '20',
        '-f',
        'ogg',
        '-y',
        'out.opus',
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
      [
        '-i',
        'in.wav',
        '-c:a',
        'aac',
        '-b:a',
        '256k',
        '-profile:a',
        'aac_low',
        '-f',
        'mp4',
        '-y',
        'out.m4a',
      ],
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

  test('bitrates stay generous for stereo/mono and scale for surround', () {
    expect(
      AudioTranscodeService.targetBitrateKbps(TranscodeFormat.opus, null),
      192,
    );
    expect(
      AudioTranscodeService.targetBitrateKbps(TranscodeFormat.opus, 1),
      192,
    );
    expect(
      AudioTranscodeService.targetBitrateKbps(TranscodeFormat.opus, 2),
      192,
    );
    expect(
      AudioTranscodeService.targetBitrateKbps(TranscodeFormat.opus, 6),
      576,
    );
    expect(
      AudioTranscodeService.targetBitrateKbps(TranscodeFormat.aac, null),
      256,
    );
    expect(
      AudioTranscodeService.targetBitrateKbps(TranscodeFormat.aac, 1),
      256,
    );
    expect(
      AudioTranscodeService.targetBitrateKbps(TranscodeFormat.aac, 6),
      768,
    );

    final opus6 = AudioTranscodeService.buildFfmpegArgs(
      TranscodeFormat.opus,
      'in.wav',
      'out.opus',
      channels: 6,
    );
    expect(opus6, containsAllInOrder(['-b:a', '576k']));
    final aac6 = AudioTranscodeService.buildFfmpegArgs(
      TranscodeFormat.aac,
      'in.wav',
      'out.m4a',
      channels: 6,
    );
    expect(aac6, containsAllInOrder(['-b:a', '768k']));
  });

  test('AAC keeps <=48k sources and resamples hi-res sources with soxr', () {
    List<String> args(int? sampleRate, {bool useSoxr = true}) =>
        AudioTranscodeService.buildFfmpegArgs(
          TranscodeFormat.aac,
          'in.wav',
          'out.m4a',
          sampleRate: sampleRate,
          useSoxr: useSoxr,
        );

    expect(args(44100), isNot(contains('-af')));
    expect(args(48000), isNot(contains('-af')));
    expect(
      args(96000),
      containsAllInOrder([
        '-af',
        'aresample=48000:resampler=soxr:precision=28:cheby=1',
      ]),
    );
    expect(
      args(96000, useSoxr: false),
      containsAllInOrder(['-af', 'aresample=48000']),
    );
  });

  test('Opus resample filter falls back to swr without soxr', () {
    final args = AudioTranscodeService.buildFfmpegArgs(
      TranscodeFormat.opus,
      'in.wav',
      'out.opus',
      sampleRate: 44100,
      useSoxr: false,
    );
    expect(args, containsAllInOrder(['-af', 'aresample=48000']));
  });

  test('channelCountFromLayout parses common ffprobe channel layouts', () {
    expect(AudioIntegrityService.channelCountFromLayout('mono'), 1);
    expect(AudioIntegrityService.channelCountFromLayout('stereo'), 2);
    expect(AudioIntegrityService.channelCountFromLayout('2.1'), 3);
    expect(AudioIntegrityService.channelCountFromLayout('5.1'), 6);
    expect(AudioIntegrityService.channelCountFromLayout('5.1(side)'), 6);
    expect(AudioIntegrityService.channelCountFromLayout('7.1(wide)'), 8);
    expect(AudioIntegrityService.channelCountFromLayout('quad'), 4);
    expect(AudioIntegrityService.channelCountFromLayout(''), isNull);
    expect(AudioIntegrityService.channelCountFromLayout(null), isNull);
  });

  test('FLAC runs one file at a time; Opus and AAC allow four', () {
    expect(
      AudioTranscodeService.maxConcurrentForFormat(TranscodeFormat.flac),
      1,
    );
    expect(
      AudioTranscodeService.maxConcurrentForFormat(TranscodeFormat.opus),
      4,
    );
    expect(
      AudioTranscodeService.maxConcurrentForFormat(TranscodeFormat.aac),
      4,
    );
  });

  group('transcode progress parsing', () {
    test('parseFfmpegProgressLine reads out_time fields', () {
      expect(
        AudioTranscodeService.parseFfmpegProgressLine('out_time_us=30000000'),
        30000,
      );
      expect(
        AudioTranscodeService.parseFfmpegProgressLine('out_time_ms=1234567'),
        1234,
      );
      expect(
        AudioTranscodeService.parseFfmpegProgressLine(
          'out_time=00:01:02.345000',
        ),
        62345,
      );
      expect(
        AudioTranscodeService.parseFfmpegProgressLine('progress=continue'),
        isNull,
      );
      expect(
        AudioTranscodeService.parseFfmpegProgressLine('out_time_us=N/A'),
        isNull,
      );
    });

    test('parseFfmpegDurationMs reads ffmpeg stderr duration', () {
      expect(
        AudioTranscodeService.parseFfmpegDurationMs(
          '  Duration: 00:01:02.34, start: 0.000000, bitrate: 1411 kb/s',
        ),
        62340,
      );
      expect(
        AudioTranscodeService.parseFfmpegDurationMs('Duration: N/A'),
        isNull,
      );
    });

    test('parseFlacPercents reads all flac CLI progress values in order', () {
      expect(
        AudioTranscodeService.parseFlacPercents(
          'x.wav: 28% complete, ratio=0.087',
        ),
        [28],
      );
      expect(
        AudioTranscodeService.parseFlacPercents(
          'x.wav: 28% complete, ratio=0.087\b\b58% complete, ratio=0.087',
        ),
        [28, 58],
      );
      expect(
        AudioTranscodeService.parseFlacPercents(
          'x.wav: wrote 100 bytes, ratio=0.5',
        ),
        isEmpty,
      );
    });
  });

  group('transcode cancellation', () {
    test('cancel token notifies listeners once', () {
      final token = TranscodeCancelToken();
      var calls = 0;
      token.addListener(() => calls++);

      expect(token.isCancelled, isFalse);
      token.cancel();
      token.cancel();

      expect(token.isCancelled, isTrue);
      expect(calls, 1);
    });

    test('pre-cancelled token leaves the source untouched', () async {
      final workDir = await Directory.systemTemp.createTemp('zakoflu_cancel_');
      addTearDown(() async {
        if (await workDir.exists()) await workDir.delete(recursive: true);
      });
      final track = File(p.join(workDir.path, '01.wav'));
      final originalBytes = [1, 2, 3, 4];
      await track.writeAsBytes(originalBytes);
      final token = TranscodeCancelToken()..cancel();

      final result = await AudioTranscodeService.instance.transcodeFileInPlace(
        workDir: workDir,
        relativePath: '01.wav',
        filePath: track.path,
        format: TranscodeFormat.flac,
        cancelToken: token,
      );

      expect(result.success, isFalse);
      expect(result.error, TranscodeError.cancelled);
      expect(await track.readAsBytes(), originalBytes);
      final leftovers = await workDir
          .list()
          .map((entity) => p.basename(entity.path))
          .toList();
      expect(
        leftovers.where(
          (name) =>
              name.startsWith('.zakoflu_tmp_') ||
              name.startsWith('.zakoflu_orig_'),
        ),
        isEmpty,
      );
    });

    test('cancelling during encoding restores the original WAV', () async {
      final service = AudioTranscodeService.instance;
      if (!Platform.isLinux) return;
      if (!await service.isAvailable()) return;

      final workDir = await Directory.systemTemp.createTemp(
        'zakoflu_cancel_encode_',
      );
      addTearDown(() async {
        if (await workDir.exists()) await workDir.delete(recursive: true);
      });
      final track = File(p.join(workDir.path, 'long.wav'));
      final generated = await Process.run('ffmpeg', [
        '-hide_banner',
        '-loglevel',
        'error',
        '-f',
        'lavfi',
        '-i',
        'anoisesrc=color=pink:duration=600:sample_rate=48000',
        '-ac',
        '2',
        '-c:a',
        'pcm_u8',
        track.path,
      ]);
      expect(generated.exitCode, 0, reason: generated.stderr.toString());
      final originalLength = await track.length();

      final token = TranscodeCancelToken();
      var cancelRequested = false;
      final result = await service.transcodeFileInPlace(
        workDir: workDir,
        relativePath: 'long.wav',
        filePath: track.path,
        format: TranscodeFormat.flac,
        cancelToken: token,
        onProgress: (progress) {
          if (!cancelRequested && progress > 0) {
            cancelRequested = true;
            token.cancel();
          }
        },
      );

      expect(cancelRequested, isTrue);
      expect(result.success, isFalse);
      expect(result.error, TranscodeError.cancelled);
      expect(await track.length(), originalLength);
      final header = await track.openRead(0, 4).first;
      expect(String.fromCharCodes(header), 'RIFF');
      final marker = await TranscodeMarkerService.instance.entryFor(
        workDir,
        'long.wav',
      );
      expect(marker, isNull);
      final leftovers = await workDir
          .list()
          .map((entity) => p.basename(entity.path))
          .toList();
      expect(
        leftovers.where(
          (name) =>
              name.startsWith('.zakoflu_tmp_') ||
              name.startsWith('.zakoflu_orig_'),
        ),
        isEmpty,
      );
    });
  });

  test(
    'a retry reuses the target temp namespace and clears stale attempts',
    () async {
      final service = AudioTranscodeService.instance;
      if (!Platform.isLinux) return;
      if (!await service.isAvailable()) return;

      final workDir = await Directory.systemTemp.createTemp(
        'zakoflu_temp_reuse_',
      );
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
        '-c:a',
        'pcm_s16le',
        track.path,
      ]);
      expect(generated.exitCode, 0, reason: generated.stderr.toString());

      final stem = AudioTranscodeService.tempFileStem('01.wav');
      final staleFlac = File(p.join(workDir.path, '${stem}_flac'));
      final staleOpus = File(p.join(workDir.path, '${stem}_opus'));
      await staleFlac.writeAsBytes([1, 2, 3]);
      await staleOpus.writeAsBytes([4, 5, 6]);

      final result = await service.transcodeFileInPlace(
        workDir: workDir,
        relativePath: '01.wav',
        filePath: track.path,
        format: TranscodeFormat.flac,
      );

      expect(result.success, isTrue, reason: result.detail);
      expect(await staleFlac.exists(), isFalse);
      expect(await staleOpus.exists(), isFalse);
      final leftovers = await workDir
          .list()
          .map((entity) => p.basename(entity.path))
          .toList();
      expect(
        leftovers.where(
          (name) =>
              name.startsWith('.zakoflu_tmp_') ||
              name.startsWith('.zakoflu_orig_'),
        ),
        isEmpty,
      );
    },
  );

  test(
    'listWavRelativePaths finds nested WAV files and skips dot files',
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

      final files = await AudioTranscodeService.instance.listWavRelativePaths(
        workDir,
      );
      expect(files, ['01.WAV', 'disc1/02.wav']);
    },
  );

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

  test(
    'transcodeFileInPlace keeps file name and writes validated marker',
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
      final progressValues = <double>[];

      final result = await service.transcodeFileInPlace(
        workDir: workDir,
        relativePath: '01.wav',
        filePath: track.path,
        format: TranscodeFormat.flac,
        onProgress: progressValues.add,
      );
      expect(result.success, isTrue, reason: result.detail);
      expect(progressValues, isNotEmpty);
      expect(progressValues.last, 1.0);
      for (var i = 1; i < progressValues.length; i++) {
        expect(progressValues[i], greaterThanOrEqualTo(progressValues[i - 1]));
      }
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
        leftovers.where(
          (name) =>
              name.startsWith('.zakoflu_tmp_') ||
              name.startsWith('.zakoflu_orig_'),
        ),
        isEmpty,
      );

      // Transcoding the same file to the same format again must be skipped via
      // the marker instead of re-encoding the already-converted file.
      final skipped = await service.transcodeFileInPlace(
        workDir: workDir,
        relativePath: '01.wav',
        filePath: track.path,
        format: TranscodeFormat.flac,
      );
      expect(skipped.success, isTrue, reason: skipped.detail);
      expect(skipped.convertedSize, convertedSize);
      expect(await track.length(), convertedSize);
    },
  );

  test(
    'transcodeFileInPlace produces Ogg Opus content and records marker',
    () async {
      final service = AudioTranscodeService.instance;
      if (!service.isPlatformSupported) return;
      if (!await service.isAvailable()) return;

      final workDir = await Directory.systemTemp.createTemp(
        'zakoflu_opus_e2e_',
      );
      addTearDown(() async {
        if (await workDir.exists()) await workDir.delete(recursive: true);
      });
      final track = File(p.join(workDir.path, '02.wav'));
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
        relativePath: '02.wav',
        filePath: track.path,
        format: TranscodeFormat.opus,
      );
      expect(result.success, isTrue, reason: result.detail);
      expect(p.basename(track.path), '02.wav');
      expect(await track.exists(), isTrue);

      final bytes = await track.readAsBytes();
      expect(String.fromCharCodes(bytes.take(4)), 'OggS');
      expect(
        String.fromCharCodes(bytes.take(128).toList()).contains('OpusHead'),
        isTrue,
      );
      final convertedSize = bytes.length;
      expect(convertedSize, lessThan(originalSize));

      final entry = await TranscodeMarkerService.instance.entryFor(
        workDir,
        '02.wav',
      );
      expect(entry, isNotNull);
      expect(entry!.format, TranscodeFormat.opus);
      expect(entry.size, convertedSize);
      expect(entry.originalSize, originalSize);
    },
  );

  test(
    'transcodeFileInPlace resamples hi-res WAV for AAC and records marker',
    () async {
      final service = AudioTranscodeService.instance;
      if (!service.isPlatformSupported) return;
      if (!await service.isAvailable()) return;

      final workDir = await Directory.systemTemp.createTemp('zakoflu_aac_e2e_');
      addTearDown(() async {
        if (await workDir.exists()) await workDir.delete(recursive: true);
      });
      final track = File(p.join(workDir.path, '03.wav'));
      final generated = await Process.run('ffmpeg', [
        '-hide_banner',
        '-loglevel',
        'error',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:duration=1',
        '-ar',
        '96000',
        '-ac',
        '2',
        track.path,
      ]);
      expect(generated.exitCode, 0, reason: generated.stderr.toString());
      final originalSize = await track.length();

      final result = await service.transcodeFileInPlace(
        workDir: workDir,
        relativePath: '03.wav',
        filePath: track.path,
        format: TranscodeFormat.aac,
      );
      expect(result.success, isTrue, reason: result.detail);
      expect(p.basename(track.path), '03.wav');
      expect(await track.exists(), isTrue);

      final bytes = await track.readAsBytes();
      expect(String.fromCharCodes(bytes.sublist(4, 8)), 'ftyp');
      final convertedSize = bytes.length;
      expect(convertedSize, lessThan(originalSize));

      final entry = await TranscodeMarkerService.instance.entryFor(
        workDir,
        '03.wav',
      );
      expect(entry, isNotNull);
      expect(entry!.format, TranscodeFormat.aac);
      expect(entry.size, convertedSize);
      expect(entry.originalSize, originalSize);
    },
  );

  test('AAC data with a .wav suffix is detected and handled', () async {
    final service = AudioTranscodeService.instance;
    if (!service.isPlatformSupported) return;
    if (!await service.isAvailable()) return;

    final workDir = await Directory.systemTemp.createTemp('zakoflu_aac_wav_');
    addTearDown(() async {
      if (await workDir.exists()) await workDir.delete(recursive: true);
    });
    final track = File(p.join(workDir.path, 'aac_track.wav'));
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
      '-c:a',
      'aac',
      '-b:a',
      '128k',
      '-f',
      'adts',
      track.path,
    ]);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
    final originalBytes = await track.readAsBytes();

    // Target AAC: the content is already AAC, so keep the bytes untouched and
    // only record the marker (avoiding a lossy second generation).
    final skipped = await service.transcodeFileInPlace(
      workDir: workDir,
      relativePath: 'aac_track.wav',
      filePath: track.path,
      format: TranscodeFormat.aac,
    );
    expect(skipped.success, isTrue, reason: skipped.detail);
    expect(await track.readAsBytes(), originalBytes);
    final aacEntry = await TranscodeMarkerService.instance.entryFor(
      workDir,
      'aac_track.wav',
    );
    expect(aacEntry, isNotNull);
    expect(aacEntry!.format, TranscodeFormat.aac);
    expect(aacEntry.size, originalBytes.length);

    // Metadata supplied by the caller repairs the marker's original size.
    const originalWavSize = 123456;
    final repaired = await service.transcodeFileInPlace(
      workDir: workDir,
      relativePath: 'aac_track.wav',
      filePath: track.path,
      format: TranscodeFormat.aac,
      originalSizeHint: originalWavSize,
    );
    expect(repaired.success, isTrue, reason: repaired.detail);
    final repairedEntry = await TranscodeMarkerService.instance.entryFor(
      workDir,
      'aac_track.wav',
    );
    expect(repairedEntry!.originalSize, originalWavSize);

    // Target FLAC: decode the AAC content via ffmpeg (not libFLAC WAV path).
    final converted = await service.transcodeFileInPlace(
      workDir: workDir,
      relativePath: 'aac_track.wav',
      filePath: track.path,
      format: TranscodeFormat.flac,
    );
    expect(converted.success, isTrue, reason: converted.detail);
    final flacHeader = (await track.readAsBytes()).take(4).toList();
    expect(String.fromCharCodes(flacHeader), 'fLaC');
    final flacEntry = await TranscodeMarkerService.instance.entryFor(
      workDir,
      'aac_track.wav',
    );
    expect(flacEntry, isNotNull);
    expect(flacEntry!.format, TranscodeFormat.flac);
    expect(flacEntry.originalSize, originalWavSize);
  });

  test('truncated WAV source is rejected and left untouched', () async {
    final service = AudioTranscodeService.instance;
    if (!service.isPlatformSupported) return;
    if (!await service.isAvailable()) return;

    final workDir = await Directory.systemTemp.createTemp('zakoflu_truncated_');
    addTearDown(() async {
      if (await workDir.exists()) await workDir.delete(recursive: true);
    });
    final source = File(p.join(workDir.path, 'broken.wav'));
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
      '-c:a',
      'pcm_s16le',
      source.path,
    ]);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
    final bytes = await source.readAsBytes();
    final truncatedBytes = bytes.sublist(0, bytes.length - 2048);
    await source.writeAsBytes(truncatedBytes);

    final result = await service.transcodeFileInPlace(
      workDir: workDir,
      relativePath: 'broken.wav',
      filePath: source.path,
      format: TranscodeFormat.flac,
    );
    expect(result.success, isFalse);
    expect(result.error, TranscodeError.sourceVerificationFailed);
    expect(await source.readAsBytes(), truncatedBytes);
    final marker = await TranscodeMarkerService.instance.entryFor(
      workDir,
      'broken.wav',
    );
    expect(marker, isNull);
  });

  test(
    'file lock serializes the same target but not different targets',
    () async {
      final workDir = await Directory.systemTemp.createTemp(
        'zakoflu-file-lock-',
      );
      addTearDown(() async {
        if (await workDir.exists()) await workDir.delete(recursive: true);
      });
      final service = AudioTranscodeService.instance;
      final events = <String>[];
      final releaseFirst = Completer<void>();
      final first = service.runWithFileLock(
        workDir: workDir,
        relativePath: 'a.wav',
        action: () async {
          events.add('a-start');
          await releaseFirst.future;
          events.add('a-end');
        },
      );
      final second = service.runWithFileLock(
        workDir: workDir,
        relativePath: 'a.wav',
        action: () async {
          events.add('a-second');
        },
      );
      final other = service.runWithFileLock(
        workDir: workDir,
        relativePath: 'b.wav',
        action: () async {
          events.add('b');
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(events, contains('a-start'));
      expect(events, contains('b'));
      expect(events, isNot(contains('a-second')));

      releaseFirst.complete();
      await Future.wait([first, second, other]);
      expect(events.indexOf('a-second'), greaterThan(events.indexOf('a-end')));
    },
  );

  test('discardTempFiles only removes the requested target', () async {
    final workDir = await Directory.systemTemp.createTemp('zakoflu-discard-');
    addTearDown(() async {
      if (await workDir.exists()) await workDir.delete(recursive: true);
    });
    final stem = AudioTranscodeService.tempFileStem('a.wav');
    final staleFlac = File('${workDir.path}/${stem}_flac');
    final staleOpus = File('${workDir.path}/${stem}_opus');
    final other = File('${workDir.path}/.zakoflu_tmp_other_flac');
    await staleFlac.writeAsString('flac');
    await staleOpus.writeAsString('opus');
    await other.writeAsString('other');

    await AudioTranscodeService.instance.discardTempFiles(
      workDir: workDir,
      relativePath: 'a.wav',
    );

    expect(await staleFlac.exists(), isFalse);
    expect(await staleOpus.exists(), isFalse);
    expect(await other.exists(), isTrue);
  });
}
