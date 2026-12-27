import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/audio_integrity_service.dart';
import 'package:path/path.dart' as p;

Future<bool> _toolAvailable(String tool, List<String> args) async {
  try {
    final result = await Process.run(tool, args);
    return result.exitCode == 0;
  } catch (_) {
    return false;
  }
}

Future<ProcessResult> _ffmpeg(List<String> args) {
  return Process.run('ffmpeg', ['-hide_banner', '-loglevel', 'error', ...args]);
}

void main() {
  test(
    'WAV structure check accepts complete file and rejects truncation',
    () async {
      if (!await _toolAvailable('ffmpeg', ['-version'])) return;
      if (!await _toolAvailable('ffprobe', ['-version'])) return;
      final workDir = await Directory.systemTemp.createTemp(
        'zakoflu_verify_wav_',
      );
      addTearDown(() async {
        if (await workDir.exists()) await workDir.delete(recursive: true);
      });
      final wav = File(p.join(workDir.path, 'ok.wav'));
      final generated = await _ffmpeg([
        '-y',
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
        wav.path,
      ]);
      expect(generated.exitCode, 0, reason: generated.stderr.toString());

      final ok = await AudioIntegrityService.instance.verifyFile(wav.path);
      expect(ok.success, isTrue, reason: ok.detail);
      expect(ok.codec, 'pcm');

      final sizeMismatch = await AudioIntegrityService.instance.verifyFile(
        wav.path,
        expectedBytes: (await wav.length()) + 1,
      );
      expect(sizeMismatch.success, isFalse);
      expect(sizeMismatch.detail, contains('文件大小不一致'));

      final bytes = await wav.readAsBytes();
      final truncated = File(p.join(workDir.path, 'truncated.wav'));
      await truncated.writeAsBytes(bytes.sublist(0, bytes.length - 2048));
      final bad = await AudioIntegrityService.instance.verifyFile(
        truncated.path,
      );
      expect(bad.success, isFalse);
      expect(bad.detail, contains('WAV'));
    },
  );

  test(
    'WAV validation tolerates an overstated RIFF size but rejects a short one',
    () async {
      if (!await _toolAvailable('ffmpeg', ['-version'])) return;
      if (!await _toolAvailable('ffprobe', ['-version'])) return;
      final workDir = await Directory.systemTemp.createTemp(
        'zakoflu_verify_riff_',
      );
      addTearDown(() async {
        if (await workDir.exists()) await workDir.delete(recursive: true);
      });
      final wav = File(p.join(workDir.path, 'source.wav'));
      final generated = await _ffmpeg([
        '-y',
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
        wav.path,
      ]);
      expect(generated.exitCode, 0, reason: generated.stderr.toString());

      final bytes = await wav.readAsBytes();
      final riffSize = ByteData.sublistView(bytes).getUint32(4, Endian.little);

      Future<AudioVerifyResult> verifyWithRiffSize(int value) async {
        final copy = Uint8List.fromList(bytes);
        ByteData.sublistView(copy).setUint32(4, value, Endian.little);
        final file = File(p.join(workDir.path, 'riff_$value.wav'));
        await file.writeAsBytes(copy);
        return AudioIntegrityService.instance.verifyFile(file.path);
      }

      final plusOne = await verifyWithRiffSize(riffSize + 1);
      expect(plusOne.success, isTrue, reason: plusOne.detail);

      final plusHundred = await verifyWithRiffSize(riffSize + 100);
      expect(plusHundred.success, isTrue, reason: plusHundred.detail);

      final short = await verifyWithRiffSize(36);
      expect(short.success, isFalse);
      expect(short.detail, contains('RIFF'));
    },
  );

  test(
    'FLAC full decode verifies valid file and rejects corrupt data',
    () async {
      if (!await _toolAvailable('ffmpeg', ['-version'])) return;
      final workDir = await Directory.systemTemp.createTemp(
        'zakoflu_verify_flac_',
      );
      addTearDown(() async {
        if (await workDir.exists()) await workDir.delete(recursive: true);
      });
      final wav = File(p.join(workDir.path, 'source.wav'));
      final flac = File(p.join(workDir.path, 'ok.flac'));
      final generatedWav = await _ffmpeg([
        '-y',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:duration=2',
        '-ar',
        '44100',
        '-ac',
        '2',
        '-c:a',
        'pcm_s16le',
        wav.path,
      ]);
      expect(generatedWav.exitCode, 0, reason: generatedWav.stderr.toString());
      final generatedFlac = await _ffmpeg([
        '-y',
        '-i',
        wav.path,
        '-compression_level',
        '5',
        '-f',
        'flac',
        flac.path,
      ]);
      expect(
        generatedFlac.exitCode,
        0,
        reason: generatedFlac.stderr.toString(),
      );

      final ok = await AudioIntegrityService.instance.verifyFile(flac.path);
      expect(ok.success, isTrue, reason: ok.detail);
      expect(ok.codec, 'flac');

      final bytes = await flac.readAsBytes();
      final corruptBytes = List<int>.from(bytes);
      corruptBytes[(bytes.length * 7) ~/ 10] ^= 0xFF;
      final corrupt = File(p.join(workDir.path, 'corrupt.flac'));
      await corrupt.writeAsBytes(corruptBytes);
      final bad = await AudioIntegrityService.instance.verifyFile(corrupt.path);
      expect(bad.success, isFalse);
      expect(bad.codec, 'flac');
    },
  );

  test('AAC/ALAC data with .wav suffix passes ffprobe verification', () async {
    if (!await _toolAvailable('ffmpeg', ['-version'])) return;
    if (!await _toolAvailable('ffprobe', ['-version'])) return;
    final workDir = await Directory.systemTemp.createTemp(
      'zakoflu_verify_aac_',
    );
    addTearDown(() async {
      if (await workDir.exists()) await workDir.delete(recursive: true);
    });
    final aac = File(p.join(workDir.path, 'aac.wav'));
    final generatedAac = await _ffmpeg([
      '-y',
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
      aac.path,
    ]);
    expect(generatedAac.exitCode, 0, reason: generatedAac.stderr.toString());
    final aacResult = await AudioIntegrityService.instance.verifyFile(aac.path);
    expect(aacResult.success, isTrue, reason: aacResult.detail);
    expect(aacResult.codec, 'aac');

    final alac = File(p.join(workDir.path, 'alac.wav'));
    final generatedAlac = await _ffmpeg([
      '-y',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:duration=1',
      '-ar',
      '44100',
      '-ac',
      '2',
      '-c:a',
      'alac',
      '-f',
      'mp4',
      alac.path,
    ]);
    expect(generatedAlac.exitCode, 0, reason: generatedAlac.stderr.toString());
    final alacResult = await AudioIntegrityService.instance.verifyFile(
      alac.path,
    );
    expect(alacResult.success, isTrue, reason: alacResult.detail);
    expect(alacResult.codec, 'alac');
  });
}
