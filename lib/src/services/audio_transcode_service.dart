import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/return_code.dart';
import 'package:ffmpeg_kit_flutter_new_min/session.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../models/transcode_format.dart';
import 'log_service.dart';
import 'transcode_marker_service.dart';

enum TranscodeError {
  unsupportedFormat,
  unsupportedPlatform,
  fileNotFound,
  notWavFile,
  ffmpegMissing,
  encodeFailed,
  replaceFailed,
  markerFailed,
}

class TranscodeResult {
  const TranscodeResult._({
    required this.success,
    this.error,
    this.detail,
    this.originalSize,
    this.convertedSize,
    this.format,
  });

  factory TranscodeResult.ok({
    required int convertedSize,
    required int originalSize,
    required TranscodeFormat format,
  }) =>
      TranscodeResult._(
        success: true,
        convertedSize: convertedSize,
        originalSize: originalSize,
        format: format,
      );

  factory TranscodeResult.failure(
    TranscodeError error, {
    String? detail,
    int? originalSize,
    int? convertedSize,
    TranscodeFormat? format,
  }) =>
      TranscodeResult._(
        success: false,
        error: error,
        detail: detail,
        originalSize: originalSize,
        convertedSize: convertedSize,
        format: format,
      );

  final bool success;
  final TranscodeError? error;
  final String? detail;
  final int? originalSize;
  final int? convertedSize;
  final TranscodeFormat? format;
}

class TranscodeBatchSummary {
  const TranscodeBatchSummary({
    required this.total,
    required this.successCount,
    required this.failureCount,
    this.lastError,
  });

  final int total;
  final int successCount;
  final int failureCount;
  final String? lastError;

  bool get allSucceeded => failureCount == 0;
}

/// Converts downloaded WAV files in place, keeping the original file name and
/// `.wav` suffix unchanged.
///
/// Pipeline for every file:
/// 1. encode into a dot-prefixed temporary file in the same directory
///    (existing scanners skip dot files, so it never shows up as a track);
/// 2. replace the original file atomically (backup -> rename -> delete backup);
/// 3. record the real codec and converted size in the work marker file.
///
/// Failure at any step leaves the original WAV untouched.
class AudioTranscodeService {
  AudioTranscodeService._();

  static final AudioTranscodeService instance = AudioTranscodeService._();

  final LogService _log = LogService.instance;
  static const int flacCompressionLevel = 5;
  static const MethodChannel _flacChannel =
      MethodChannel('com.meteor.kikoeruflutter/flac_encoder');

  /// Android (ffmpeg-kit / ExoPlayer) and Linux desktop (ffmpeg / mpv) sniff
  /// the container from file content.
  bool get isPlatformSupported => Platform.isAndroid || Platform.isLinux;

  bool? _desktopFfmpegAvailable;
  bool? _desktopFlacAvailable;

  /// Whether the encoder backend is usable on the current platform.
  Future<bool> isAvailable() async {
    if (!isPlatformSupported) return false;
    if (Platform.isAndroid) return true;
    final cached = _desktopFfmpegAvailable;
    if (cached != null) return cached;
    try {
      final result = await Process.run(
        'ffmpeg',
        ['-version'],
      );
      _desktopFfmpegAvailable = result.exitCode == 0;
    } catch (_) {
      _desktopFfmpegAvailable = false;
    }
    return _desktopFfmpegAvailable!;
  }

  /// FFmpeg arguments shared by the desktop CLI and Android ffmpeg-kit.
  static List<String> buildFfmpegArgs(
    TranscodeFormat format,
    String input,
    String output,
  ) {
    switch (format) {
      case TranscodeFormat.flac:
        return [
          '-i',
          input,
          '-compression_level',
          '$flacCompressionLevel',
          '-f',
          'flac',
          '-y',
          output,
        ];
      case TranscodeFormat.alac:
        return ['-i', input, '-c:a', 'alac', '-f', 'mp4', '-y', output];
      case TranscodeFormat.aac:
        return ['-i', input, '-c:a', 'aac', '-b:a', '256k', '-y', output];
      case TranscodeFormat.none:
        return const [];
    }
  }

  /// Lists work-relative paths of all WAV files under [workDir].
  Future<List<String>> listWavRelativePaths(Directory workDir) async {
    final result = <String>[];
    if (!await workDir.exists()) return result;

    Future<void> visit(Directory dir) async {
      try {
        await for (final entity in dir.list(followLinks: false)) {
          final name = p.basename(entity.path);
          if (name.startsWith('.')) continue;
          if (entity is Directory) {
            await visit(entity);
          } else if (entity is File &&
              name.toLowerCase().endsWith('.wav')) {
            final relative = p
                .relative(entity.path, from: workDir.path)
                .split(p.separator)
                .join('/');
            result.add(relative);
          }
        }
      } catch (e) {
        _log.warning('[Transcode] 扫描 WAV 文件失败: ${dir.path} $e',
            tag: 'Transcode');
      }
    }

    await visit(workDir);
    result.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return result;
  }

  /// Transcodes [filePath] in place to [format].
  ///
  /// [relativePath] is the work-directory relative path used as marker key.
  /// The original file name (including `.wav`) is never changed.
  Future<TranscodeResult> transcodeFileInPlace({
    required Directory workDir,
    required String relativePath,
    required String filePath,
    required TranscodeFormat format,
    void Function(double progress)? onProgress,
  }) async {
    if (format == TranscodeFormat.none) {
      return TranscodeResult.failure(TranscodeError.unsupportedFormat);
    }
    if (!isPlatformSupported) {
      return TranscodeResult.failure(TranscodeError.unsupportedPlatform);
    }
    if (!filePath.toLowerCase().endsWith('.wav')) {
      return TranscodeResult.failure(TranscodeError.notWavFile);
    }

    final source = File(filePath);
    if (!await source.exists()) {
      return TranscodeResult.failure(TranscodeError.fileNotFound);
    }

    final originalSize = await source.length();
    if (originalSize <= 0) {
      return TranscodeResult.failure(
        TranscodeError.encodeFailed,
        detail: 'empty source file',
        originalSize: originalSize,
      );
    }

    final normalizedRelativePath =
        TranscodeMarkerService.normalizeRelativePath(relativePath);
    final existingMarker =
        (await TranscodeMarkerService.instance.read(workDir))[normalizedRelativePath];
    if (existingMarker != null &&
        existingMarker.format == format &&
        existingMarker.size == originalSize) {
      _log.info(
        '[Transcode] 跳过已转码文件（标记匹配）: $relativePath (${format.displayName})',
        tag: 'Transcode',
      );
      onProgress?.call(1.0);
      return TranscodeResult.ok(
        convertedSize: originalSize,
        originalSize: existingMarker.originalSize ?? originalSize,
        format: format,
      );
    }

    // Some files have a .wav suffix but actually contain AAC/ALAC/FLAC/MP4
    // data. Detect the real content so we neither feed non-PCM input to
    // libFLAC nor re-encode a file that is already in the target codec.
    final sourceCodec = await _detectAudioCodec(filePath);
    if (_matchesTargetCodec(sourceCodec, format)) {
      _log.info(
        '[Transcode] 跳过已是目标编码的文件: $relativePath '
        '检测编码=${sourceCodec ?? 'unknown'} 目标=${format.displayName}',
        tag: 'Transcode',
      );
      try {
        await TranscodeMarkerService.instance.markTranscoded(
          workDir,
          relativePath: relativePath,
          format: format,
          size: originalSize,
          originalSize: existingMarker?.originalSize,
        );
      } catch (e) {
        _log.error(
          '[Transcode] 写入标记文件失败: $relativePath ($e)',
          tag: 'Transcode',
        );
        return TranscodeResult.failure(
          TranscodeError.markerFailed,
          detail: '$e',
          originalSize: originalSize,
          convertedSize: originalSize,
          format: format,
        );
      }
      onProgress?.call(1.0);
      return TranscodeResult.ok(
        convertedSize: originalSize,
        originalSize: existingMarker?.originalSize ?? originalSize,
        format: format,
      );
    }

    if (!await isAvailable()) {
      return TranscodeResult.failure(
        TranscodeError.ffmpegMissing,
        originalSize: originalSize,
      );
    }

    final stamp = DateTime.now().microsecondsSinceEpoch;
    final extension = format == TranscodeFormat.flac ? 'flac' : 'm4a';
    final tempPath = p.join(
      source.parent.path,
      '.zakoflu_tmp_${stamp}_$extension',
    );
    final tempFile = File(tempPath);

    try {
      final encodeError = await _encodeWithBestBackend(
        input: filePath,
        output: tempPath,
        format: format,
        inputLength: originalSize,
        sourceCodec: sourceCodec,
        onProgress: onProgress,
      );

      if (encodeError != null) {
        await _deleteQuietly(tempFile);
        _log.warning(
          '[Transcode] 编码失败: $filePath (${format.value}): $encodeError',
          tag: 'Transcode',
        );
        return TranscodeResult.failure(
          TranscodeError.encodeFailed,
          detail: encodeError,
          originalSize: originalSize,
        );
      }

      if (!await tempFile.exists() || await tempFile.length() <= 0) {
        await _deleteQuietly(tempFile);
        return TranscodeResult.failure(
          TranscodeError.encodeFailed,
          detail: 'encoder produced no output',
          originalSize: originalSize,
        );
      }

      // Replace the original in place: keep the exact same file path / suffix.
      final backup = File(
        p.join(source.parent.path, '.zakoflu_orig_$stamp.bak'),
      );
      try {
        await source.rename(backup.path);
        try {
          await tempFile.rename(filePath);
        } catch (e) {
          // Restore the untouched original if the final rename failed.
          await _restoreOriginal(backup, source);
          await _deleteQuietly(tempFile);
          return TranscodeResult.failure(
            TranscodeError.replaceFailed,
            detail: '$e',
            originalSize: originalSize,
          );
        }
      } on FileSystemException catch (e) {
        await _deleteQuietly(tempFile);
        return TranscodeResult.failure(
          TranscodeError.replaceFailed,
          detail: '$e',
          originalSize: originalSize,
        );
      }

      final replaced = File(filePath);
      if (!await replaced.exists() || await replaced.length() <= 0) {
        await _deleteQuietly(replaced);
        await _restoreOriginal(backup, source);
        return TranscodeResult.failure(
          TranscodeError.replaceFailed,
          detail: 'replaced file missing',
          originalSize: originalSize,
        );
      }

      final convertedSize = await replaced.length();
      await _deleteQuietly(backup);

      try {
        await TranscodeMarkerService.instance.markTranscoded(
          workDir,
          relativePath: relativePath,
          format: format,
          size: convertedSize,
          originalSize: originalSize,
        );
      } catch (e) {
        _log.error(
          '[Transcode] 写入标记文件失败: $relativePath ($e)',
          tag: 'Transcode',
        );
        return TranscodeResult.failure(
          TranscodeError.markerFailed,
          detail: '$e',
          originalSize: originalSize,
          convertedSize: convertedSize,
          format: format,
        );
      }

      onProgress?.call(1.0);
      _log.info(
        '[Transcode] 转码完成: $relativePath WAV($originalSize B) -> '
        '${format.displayName}($convertedSize B)，文件名保持不变',
        tag: 'Transcode',
      );
      return TranscodeResult.ok(
        convertedSize: convertedSize,
        originalSize: originalSize,
        format: format,
      );
    } catch (e) {
      await _deleteQuietly(tempFile);
      _log.error('[Transcode] 转码异常: $filePath: $e', tag: 'Transcode');
      return TranscodeResult.failure(
        TranscodeError.encodeFailed,
        detail: '$e',
        originalSize: originalSize,
      );
    }
  }

  Future<String?> _encodeWithBestBackend({
    required String input,
    required String output,
    required TranscodeFormat format,
    required int inputLength,
    required String? sourceCodec,
    void Function(double progress)? onProgress,
  }) async {
    if (format == TranscodeFormat.flac && _isPcmSourceCodec(sourceCodec)) {
      if (Platform.isAndroid) {
        final nativeError = await _encodeAndroidLibFlac(
          input: input,
          output: output,
          inputLength: inputLength,
          onProgress: onProgress,
        );
        if (nativeError == null) return null;
        await _deleteQuietly(File(output));
        _log.warning(
          '[Transcode] libFLAC 失败，回退 ffmpeg-kit: $input: $nativeError',
          tag: 'Transcode',
        );
      } else if (Platform.isLinux && await _isDesktopFlacAvailable()) {
        final flacError = await _encodeDesktopFlac(
          input: input,
          output: output,
        );
        if (flacError == null) return null;
        await _deleteQuietly(File(output));
        _log.warning(
          '[Transcode] flac CLI 失败，回退 ffmpeg: $input: $flacError',
          tag: 'Transcode',
        );
      }
    }
    if (Platform.isAndroid) {
      return _encodeAndroid(
        input: input,
        output: output,
        format: format,
        inputLength: inputLength,
        onProgress: onProgress,
      );
    }
    return _encodeDesktop(
      input: input,
      output: output,
      format: format,
      onProgress: onProgress,
    );
  }

  Future<String?> _encodeAndroidLibFlac({
    required String input,
    required String output,
    required int inputLength,
    void Function(double progress)? onProgress,
  }) async {
    Timer? progressTimer;
    if (onProgress != null && inputLength > 0) {
      progressTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
        try {
          final outputFile = File(output);
          if (!outputFile.existsSync()) return;
          final length = outputFile.lengthSync();
          if (length > 0) {
            onProgress((length / inputLength).clamp(0.0, 1.0));
          }
        } catch (_) {}
      });
    }
    try {
      final threads = math.max(1, math.min(4, Platform.numberOfProcessors));
      final result = await _flacChannel.invokeMethod<int>('encodeFlac', {
        'input': input,
        'output': output,
        'compressionLevel': flacCompressionLevel,
        'threads': threads,
      });
      final outputFile = File(output);
      if (result == 0 &&
          await outputFile.exists() &&
          await outputFile.length() > 0) {
        return null;
      }
      return 'libFLAC failed (code: $result)';
    } on MissingPluginException {
      return 'libFLAC channel unavailable';
    } on PlatformException catch (e) {
      return e.message ?? e.code;
    } catch (e) {
      return '$e';
    } finally {
      progressTimer?.cancel();
    }
  }

  Future<bool> _isDesktopFlacAvailable() async {
    final cached = _desktopFlacAvailable;
    if (cached != null) return cached;
    try {
      final result = await Process.run('flac', ['--help']);
      final output = '${result.stdout}\n${result.stderr}';
      _desktopFlacAvailable = output.contains('--threads');
    } catch (_) {
      _desktopFlacAvailable = false;
    }
    return _desktopFlacAvailable!;
  }

  Future<String?> _encodeDesktopFlac({
    required String input,
    required String output,
  }) async {
    try {
      final threads = math.max(1, math.min(4, Platform.numberOfProcessors));
      final args = [
        '-s',
        '-f',
        '-$flacCompressionLevel',
        '-j',
        '$threads',
        '-o',
        output,
        input,
      ];
      _log.info('[Transcode] flac ${args.join(' ')}', tag: 'Transcode');
      final process = await Process.start('flac', args);
      final stderrBuffer = StringBuffer();
      final stdoutDone = process.stdout.drain<void>();
      final stderrDone = process.stderr
          .transform(const SystemEncoding().decoder)
          .listen(stderrBuffer.write)
          .asFuture<void>();
      final exitCode = await process.exitCode;
      await stdoutDone;
      try {
        await stderrDone;
      } catch (_) {}
      final outputFile = File(output);
      if (exitCode == 0 &&
          await outputFile.exists() &&
          await outputFile.length() > 0) {
        return null;
      }
      final stderrText = stderrBuffer.toString().trim();
      return stderrText.isEmpty
          ? 'flac exited with code $exitCode'
          : stderrText;
    } on ProcessException catch (e) {
      return 'flac not found: ${e.message}';
    } catch (e) {
      return '$e';
    }
  }

  bool _isPcmSourceCodec(String? codec) {
    return codec == null || codec == 'pcm' || codec.startsWith('pcm_');
  }

  bool _matchesTargetCodec(String? sourceCodec, TranscodeFormat format) {
    if (sourceCodec == null) return false;
    final codec = sourceCodec.toLowerCase();
    return switch (format) {
      TranscodeFormat.flac => codec == 'flac',
      TranscodeFormat.alac => codec == 'alac',
      TranscodeFormat.aac => codec == 'aac',
      TranscodeFormat.none => false,
    };
  }

  Future<String?> _detectAudioCodec(String path) async {
    final sniffed = await _sniffHeaderCodec(path);
    if (sniffed != null && sniffed != 'wav_other') return sniffed;
    return _probeAudioCodec(path);
  }

  Future<String?> _sniffHeaderCodec(String path) async {
    RandomAccessFile? raf;
    try {
      raf = await File(path).open();
      final fileLength = await raf.length();
      if (fileLength < 4) return null;
      final bytes = await raf.read(math.min<int>(fileLength, 4096));
      if (bytes.length >= 4 && _ascii(bytes, 0, 4) == 'fLaC') {
        return 'flac';
      }
      if (bytes.length >= 12 &&
          _ascii(bytes, 0, 4) == 'RIFF' &&
          _ascii(bytes, 8, 12) == 'WAVE') {
        return _wavCodecFromHeader(bytes);
      }
      if (bytes.length >= 2 &&
          bytes[0] == 0xFF &&
          (bytes[1] & 0xF6) == 0xF0) {
        return 'aac';
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      await raf?.close();
    }
  }

  String _ascii(List<int> bytes, int start, int end) {
    return String.fromCharCodes(bytes.sublist(start, end));
  }

  String? _wavCodecFromHeader(List<int> bytes) {
    var pos = 12;
    while (pos + 8 <= bytes.length) {
      final id = _ascii(bytes, pos, pos + 4);
      final size = bytes[pos + 4] |
          (bytes[pos + 5] << 8) |
          (bytes[pos + 6] << 16) |
          (bytes[pos + 7] << 24);
      final payload = pos + 8;
      if (id == 'fmt ' && payload + 16 <= bytes.length) {
        final formatTag = bytes[payload] | (bytes[payload + 1] << 8);
        final channels = bytes[payload + 2] | (bytes[payload + 3] << 8);
        final blockAlign = bytes[payload + 12] | (bytes[payload + 13] << 8);
        final bits = bytes[payload + 14] | (bytes[payload + 15] << 8);
        var actualTag = formatTag;
        var validBits = bits;
        if (formatTag == 0xFFFE) {
          if (size < 40 || payload + 40 > bytes.length) return 'wav_other';
          validBits = bytes[payload + 18] | (bytes[payload + 19] << 8);
          actualTag = bytes[payload + 24] | (bytes[payload + 25] << 8);
        }
        final pcmLike = actualTag == 1 &&
            (bits == 8 || bits == 16 || bits == 24 || bits == 32) &&
            (validBits == 0 || validBits == bits) &&
            channels >= 1 &&
            channels <= 8 &&
            blockAlign == channels * (bits ~/ 8);
        return pcmLike ? 'pcm' : 'wav_other';
      }
      if (id == 'data') return 'wav_other';
      final next = payload + size + (size & 1);
      if (next <= pos) return 'wav_other';
      pos = next;
    }
    return 'wav_other';
  }

  Future<String?> _probeAudioCodec(String path) async {
    if (Platform.isAndroid) {
      try {
        final session = await FFprobeKit.getMediaInformation(path);
        final information = session.getMediaInformation();
        if (information == null) return null;
        for (final stream in information.getStreams()) {
          if (stream.getType() == 'audio') {
            final codec = stream.getCodec();
            if (codec != null && codec.isNotEmpty) {
              return codec.toLowerCase();
            }
          }
        }
      } catch (_) {}
      return null;
    }
    if (Platform.isLinux) {
      try {
        final result = await Process.run('ffprobe', [
          '-v',
          'error',
          '-select_streams',
          'a:0',
          '-show_entries',
          'stream=codec_name',
          '-of',
          'default=noprint_wrappers=1:nokey=1',
          path,
        ]);
        if (result.exitCode == 0) {
          for (final line in result.stdout.toString().split('\n')) {
            final codec = line.trim();
            if (codec.isNotEmpty) return codec.toLowerCase();
          }
        }
      } catch (_) {}
    }
    return null;
  }

  Future<String?> _encodeDesktop({
    required String input,
    required String output,
    required TranscodeFormat format,
    void Function(double progress)? onProgress,
  }) async {
    try {
      final args = [
        '-hide_banner',
        '-nostdin',
        ...buildFfmpegArgs(format, input, output),
      ];
      _log.info(
        '[Transcode] ffmpeg ${args.join(' ')}',
        tag: 'Transcode',
      );
      final process = await Process.start(
        'ffmpeg',
        args,
      );
      final stderrBuffer = StringBuffer();
      final stdoutDone = process.stdout.drain<void>();
      final stderrDone = process.stderr
          .transform(const SystemEncoding().decoder)
          .listen(stderrBuffer.write)
          .asFuture<void>();
      final exitCode = await process.exitCode;
      await stdoutDone;
      try {
        await stderrDone;
      } catch (_) {
        // Ignore stderr decoding issues; exit code still decides success.
      }
      final outputFile = File(output);
      if (exitCode == 0 &&
          await outputFile.exists() &&
          await outputFile.length() > 0) {
        return null;
      }
      final lines = stderrBuffer
          .toString()
          .trim()
          .split('\n')
          .where((line) => line.trim().isNotEmpty)
          .toList();
      final tail = lines.length > 8
          ? lines.sublist(lines.length - 8).join('\n')
          : lines.join('\n');
      return tail.isEmpty ? 'ffmpeg exited with code $exitCode' : tail;
    } on ProcessException catch (e) {
      return 'ffmpeg not found: ${e.message}';
    } catch (e) {
      return '$e';
    }
  }

  Future<String?> _encodeAndroid({
    required String input,
    required String output,
    required TranscodeFormat format,
    required int inputLength,
    void Function(double progress)? onProgress,
  }) async {
    try {
      final command = buildFfmpegArgs(format, input, output)
          .map(_quotePath)
          .join(' ');
      _log.info('[Transcode] ffmpeg-kit $command', tag: 'Transcode');
      final completer = Completer<Session>();
      FFmpegKit.executeAsync(
        command,
        (session) {
          if (!completer.isCompleted) completer.complete(session);
        },
        (log) {},
        (statistics) {
          if (onProgress == null || inputLength <= 0) return;
          final size = statistics.getSize();
          if (size > 0) {
            onProgress((size / inputLength).clamp(0.0, 1.0));
          }
        },
      );
      final session = await completer.future;
      final returnCode = await session.getReturnCode();
      final outputFile = File(output);
      if (ReturnCode.isSuccess(returnCode) &&
          await outputFile.exists() &&
          await outputFile.length() > 0) {
        return null;
      }
      return 'ffmpeg-kit failed (return code: $returnCode)';
    } catch (e) {
      return '$e';
    }
  }

  static String _quotePath(String value) =>
      value.contains(' ') ? '"$value"' : value;

  Future<void> _restoreOriginal(File backup, File original) async {
    try {
      if (await backup.exists()) {
        if (await original.exists()) await original.delete();
        await backup.rename(original.path);
      }
    } catch (e) {
      _log.error(
        '[Transcode] 恢复原文件失败: ${original.path}: $e',
        tag: 'Transcode',
      );
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}
