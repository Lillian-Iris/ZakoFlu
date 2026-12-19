import 'dart:async';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/return_code.dart';
import 'package:ffmpeg_kit_flutter_new_min/session.dart';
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

  /// iOS AVFoundation relies on the file extension when decoding, so a FLAC
  /// payload inside a `.wav` file is not safe there. Keep the feature off on
  /// iOS; Android (ffmpeg-kit / ExoPlayer) and desktop (ffmpeg / mpv) sniff
  /// the container from file content.
  bool get isPlatformSupported =>
      Platform.isAndroid ||
      Platform.isWindows ||
      Platform.isLinux ||
      Platform.isMacOS;

  bool? _desktopFfmpegAvailable;

  /// Whether the encoder backend is usable on the current platform.
  Future<bool> isAvailable() async {
    if (!isPlatformSupported) return false;
    if (Platform.isAndroid) return true;
    final cached = _desktopFfmpegAvailable;
    if (cached != null) return cached;
    try {
      final result = await Process.run(
        Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg',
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
          '8',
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
      final encodeError = Platform.isAndroid
          ? await _encodeAndroid(
              input: filePath,
              output: tempPath,
              format: format,
              inputLength: originalSize,
              onProgress: onProgress,
            )
          : await _encodeDesktop(
              input: filePath,
              output: tempPath,
              format: format,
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
        p.join(source.parent.path, '.zakoflu_orig_${stamp}.bak'),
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
        Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg',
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
