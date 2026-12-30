import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:ffmpeg_kit_flutter_new_audio/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_audio/return_code.dart';
import 'package:ffmpeg_kit_flutter_new_audio/session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../models/transcode_format.dart';
import 'audio_integrity_service.dart';
import 'log_service.dart';
import 'transcode_marker_service.dart';

enum TranscodeError {
  unsupportedFormat,
  unsupportedPlatform,
  fileNotFound,
  notWavFile,
  ffmpegMissing,
  encodeFailed,
  sourceVerificationFailed,
  outputVerificationFailed,
  replaceFailed,
  markerFailed,
  cancelled,
}

/// Cooperative cancellation for a manual transcode batch.
///
/// Encoders register listeners that abort their process / native session;
/// [isCancelled] is also checked between pipeline stages.
class TranscodeCancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final listeners = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final listener in listeners) {
      try {
        listener();
      } catch (_) {
        // Abort callbacks are best-effort; the pipeline checks isCancelled at
        // the next safe point.
      }
    }
  }

  void addListener(void Function() listener) {
    if (_cancelled) {
      try {
        listener();
      } catch (_) {
        // A listener must not prevent cancellation from completing.
      }
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }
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
  }) => TranscodeResult._(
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
  }) => TranscodeResult._(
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
    this.cancelled = false,
  });

  final int total;
  final int successCount;
  final int failureCount;
  final String? lastError;
  final bool cancelled;

  bool get allSucceeded => !cancelled && failureCount == 0;
}

class _SemaphoreWaiter {
  final Completer<bool> completer = Completer<bool>();
}

/// Cancellable FIFO semaphore used to keep encoder concurrency predictable
/// across manual batches and automatic post-download transcodes.
class _AsyncSemaphore {
  _AsyncSemaphore(this.maxConcurrent);

  final int maxConcurrent;
  int _active = 0;
  final List<_SemaphoreWaiter> _waiters = [];

  /// Returns true when a slot was acquired. Returns false when [cancelToken]
  /// was cancelled before or while waiting for a slot.
  Future<bool> acquire(TranscodeCancelToken? cancelToken) async {
    if (cancelToken?.isCancelled ?? false) return false;
    if (_active < maxConcurrent) {
      _active++;
      return true;
    }
    final waiter = _SemaphoreWaiter();
    _waiters.add(waiter);
    void onCancel() {
      if (!_waiters.remove(waiter)) return;
      if (!waiter.completer.isCompleted) waiter.completer.complete(false);
    }

    cancelToken?.addListener(onCancel);
    final granted = await waiter.completer.future;
    cancelToken?.removeListener(onCancel);
    if (!granted) return false;
    if (cancelToken?.isCancelled ?? false) {
      release();
      return false;
    }
    return true;
  }

  void release() {
    while (_waiters.isNotEmpty) {
      final waiter = _waiters.removeAt(0);
      if (!waiter.completer.isCompleted) {
        waiter.completer.complete(true);
        return;
      }
    }
    if (_active > 0) _active--;
  }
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
/// Failure or cancellation at any step leaves the original WAV untouched.
class AudioTranscodeService {
  AudioTranscodeService._();

  static final AudioTranscodeService instance = AudioTranscodeService._();

  /// Stable temporary-file stem for a target file.
  ///
  /// Retries of the same file reuse this name instead of creating a new
  /// timestamped temp file, so an interrupted attempt cannot accumulate
  /// orphaned temp files.
  @visibleForTesting
  static String tempFileStem(String relativePath) {
    final digest = sha1.convert(utf8.encode(relativePath)).toString();
    return '.zakoflu_tmp_${digest.substring(0, 16)}';
  }

  /// Test seam for download-queue tests that need a controlled transcode.
  @visibleForTesting
  static Future<TranscodeResult> Function()? debugTranscodeFileOverride;

  final LogService _log = LogService.instance;
  final AudioIntegrityService _integrity = AudioIntegrityService.instance;
  static const int flacCompressionLevel = 5;
  static const int opusComplexity = 10;
  static const int opusFrameDurationMs = 20;
  static const int opusKbpsPerChannel = 96;
  static const int aacKbpsPerChannel = 128;
  static const int maxAacSampleRate = 48000;
  static const int soxrPrecisionBits = 28;
  static const int flacConcurrency = 1;
  static const int otherFormatConcurrency = 4;
  static const MethodChannel _flacChannel = MethodChannel(
    'com.meteor.kikoeruflutter/flac_encoder',
  );
  final _AsyncSemaphore _flacEncodeSlots = _AsyncSemaphore(flacConcurrency);
  final _AsyncSemaphore _otherEncodeSlots = _AsyncSemaphore(
    otherFormatConcurrency,
  );
  final Map<String, Future<void>> _fileLocks = {};

  /// FLAC encoding already uses multiple threads per file, so only one file
  /// runs at a time. Opus/AAC encoders are single-threaded, so up to four
  /// files are encoded together.
  static int maxConcurrentForFormat(TranscodeFormat format) =>
      format == TranscodeFormat.flac ? flacConcurrency : otherFormatConcurrency;

  _AsyncSemaphore _encodeSlotsFor(TranscodeFormat format) =>
      format == TranscodeFormat.flac ? _flacEncodeSlots : _otherEncodeSlots;

  /// Android (ffmpeg-kit / ExoPlayer) and Linux desktop (ffmpeg / mpv) sniff
  /// the container from file content.
  bool get isPlatformSupported => Platform.isAndroid || Platform.isLinux;

  bool? _desktopFfmpegAvailable;
  bool? _desktopFlacAvailable;
  bool? _desktopSoxrAvailable;

  /// Serializes every operation that mutates the same target file.
  ///
  /// Manual batches, automatic post-download transcodes, retries, and file
  /// deletion can otherwise overlap. The lock key is the normalized target
  /// path, so different files still run in parallel.
  Future<T> runWithFileLock<T>({
    required Directory workDir,
    required String relativePath,
    required Future<T> Function() action,
    bool cleanupStaleTemps = false,
  }) async {
    final key = p.normalize(p.join(workDir.path, relativePath));
    final previous = _fileLocks[key];
    final gate = Completer<void>();
    _fileLocks[key] = gate.future;
    try {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {
          // The previous operation already reported its own failure.
        }
      }
      final result = await action();
      if (cleanupStaleTemps) {
        if (await workDir.exists()) {
          await _deleteStaleTemps(workDir, tempFileStem(relativePath));
        }
      }
      return result;
    } finally {
      if (!gate.isCompleted) gate.complete();
      if (identical(_fileLocks[key], gate.future)) {
        _fileLocks.remove(key);
      }
    }
  }

  /// Removes this target's leftover transcode temp files.
  Future<void> discardTempFiles({
    required Directory workDir,
    required String relativePath,
  }) {
    return runWithFileLock(
      workDir: workDir,
      relativePath: relativePath,
      cleanupStaleTemps: true,
      action: () async {},
    );
  }

  /// Whether the encoder backend is usable on the current platform.
  Future<bool> isAvailable() async {
    if (!isPlatformSupported) return false;
    if (Platform.isAndroid) return true;
    final cached = _desktopFfmpegAvailable;
    if (cached != null) return cached;
    try {
      final result = await Process.run('ffmpeg', ['-version']);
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
    String output, {
    int? channels,
    int? sampleRate,
    bool useSoxr = true,
  }) {
    final resampleFilter = resampleTo48kFilter(useSoxr: useSoxr);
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
        // Legacy target: kept only for reading/marking old conversions.
        return ['-i', input, '-c:a', 'alac', '-f', 'mp4', '-y', output];
      case TranscodeFormat.opus:
        return [
          '-i',
          input,
          '-af',
          resampleFilter,
          '-c:a',
          'libopus',
          '-b:a',
          '${targetBitrateKbps(format, channels)}k',
          '-application',
          'audio',
          '-vbr',
          'on',
          '-compression_level',
          '$opusComplexity',
          '-frame_duration',
          '$opusFrameDurationMs',
          '-f',
          'ogg',
          '-y',
          output,
        ];
      case TranscodeFormat.aac:
        final needsResample =
            sampleRate != null && sampleRate > maxAacSampleRate;
        return [
          '-i',
          input,
          if (needsResample) ...['-af', resampleFilter],
          '-c:a',
          'aac',
          '-b:a',
          '${targetBitrateKbps(format, channels)}k',
          '-profile:a',
          'aac_low',
          '-f',
          'mp4',
          '-y',
          output,
        ];
      case TranscodeFormat.none:
        return const [];
    }
  }

  /// Target bitrate in kbps. Stereo and mono keep the original 192k/256k
  /// targets; multichannel sources scale proportionally so every channel gets
  /// the same generous budget instead of sharing a fixed stereo bitrate.
  static int targetBitrateKbps(TranscodeFormat format, int? channels) {
    final effectiveChannels = channels != null && channels > 2 ? channels : 2;
    return switch (format) {
      TranscodeFormat.opus => opusKbpsPerChannel * effectiveChannels,
      TranscodeFormat.aac => aacKbpsPerChannel * effectiveChannels,
      TranscodeFormat.flac || TranscodeFormat.alac || TranscodeFormat.none => 0,
    };
  }

  /// High-precision 48 kHz resampling filter shared by Opus (which requires
  /// 48 kHz) and AAC sources above 48 kHz. Falls back to the default swr
  /// resampler when the ffmpeg build lacks libsoxr.
  static String resampleTo48kFilter({bool useSoxr = true}) => useSoxr
      ? 'aresample=48000:resampler=soxr:precision=$soxrPrecisionBits:cheby=1'
      : 'aresample=48000';

  /// Parses one line of `ffmpeg -progress pipe:1` output into the elapsed
  /// output time in milliseconds. Returns null for unrelated lines.
  static int? parseFfmpegProgressLine(String line) {
    final trimmed = line.trim();
    const usPrefix = 'out_time_us=';
    const msPrefix = 'out_time_ms=';
    const timePrefix = 'out_time=';
    if (trimmed.startsWith(usPrefix)) {
      final value = int.tryParse(trimmed.substring(usPrefix.length));
      return value == null || value < 0 ? null : value ~/ 1000;
    }
    if (trimmed.startsWith(msPrefix)) {
      // ffmpeg historically reports microseconds in out_time_ms as well.
      final value = int.tryParse(trimmed.substring(msPrefix.length));
      return value == null || value < 0 ? null : value ~/ 1000;
    }
    if (trimmed.startsWith(timePrefix)) {
      final match = RegExp(
        r'^(\d+):(\d{2}):(\d{2})(?:\.(\d+))?$',
      ).firstMatch(trimmed.substring(timePrefix.length));
      if (match == null) return null;
      final hours = int.parse(match.group(1)!);
      final minutes = int.parse(match.group(2)!);
      final seconds = int.parse(match.group(3)!);
      final fraction = match.group(4);
      var millis = 0;
      if (fraction != null && fraction.isNotEmpty) {
        millis = int.parse('${fraction}000'.substring(0, 3));
      }
      return ((hours * 3600 + minutes * 60 + seconds) * 1000) + millis;
    }
    return null;
  }

  /// Parses the `Duration: HH:MM:SS.xx` field from ffmpeg stderr into
  /// milliseconds. Returns null when the field is absent or unset (`N/A`).
  static int? parseFfmpegDurationMs(String text) {
    final match = RegExp(
      r'Duration:\s*(\d+):(\d{2}):(\d{2})(?:\.(\d+))?',
    ).firstMatch(text);
    if (match == null) return null;
    final hours = int.parse(match.group(1)!);
    final minutes = int.parse(match.group(2)!);
    final seconds = int.parse(match.group(3)!);
    final fraction = match.group(4);
    var millis = 0;
    if (fraction != null && fraction.isNotEmpty) {
      millis = int.parse('${fraction}000'.substring(0, 3));
    }
    return ((hours * 3600 + minutes * 60 + seconds) * 1000) + millis;
  }

  /// Returns every `NN% complete` percentage printed by the flac CLI in
  /// [text], in order of appearance.
  static List<int> parseFlacPercents(String text) {
    final percents = <int>[];
    for (final match in RegExp(r'(\d{1,3})%\s*complete').allMatches(text)) {
      final value = int.tryParse(match.group(1)!);
      if (value != null) percents.add(value);
    }
    return percents;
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
          } else if (entity is File && name.toLowerCase().endsWith('.wav')) {
            final relative = p
                .relative(entity.path, from: workDir.path)
                .split(p.separator)
                .join('/');
            result.add(relative);
          }
        }
      } catch (e) {
        _log.warning(
          '[Transcode] 扫描 WAV 文件失败: ${dir.path} $e',
          tag: 'Transcode',
        );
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
    TranscodeCancelToken? cancelToken,
    int? originalSizeHint,
  }) {
    return runWithFileLock(
      workDir: workDir,
      relativePath: relativePath,
      action: () => _transcodeFileInPlaceUnlocked(
        workDir: workDir,
        relativePath: relativePath,
        filePath: filePath,
        format: format,
        onProgress: onProgress,
        cancelToken: cancelToken,
        originalSizeHint: originalSizeHint,
      ),
    );
  }

  Future<TranscodeResult> _transcodeFileInPlaceUnlocked({
    required Directory workDir,
    required String relativePath,
    required String filePath,
    required TranscodeFormat format,
    void Function(double progress)? onProgress,
    TranscodeCancelToken? cancelToken,
    int? originalSizeHint,
  }) async {
    if (cancelToken?.isCancelled ?? false) {
      return TranscodeResult.failure(TranscodeError.cancelled);
    }
    if (format == TranscodeFormat.none) {
      _log.warning('[Transcode] 不支持的目标格式: ${format.value}', tag: 'Transcode');
      return TranscodeResult.failure(TranscodeError.unsupportedFormat);
    }
    if (!isPlatformSupported) {
      _log.warning('[Transcode] 当前平台不支持转码', tag: 'Transcode');
      return TranscodeResult.failure(TranscodeError.unsupportedPlatform);
    }
    if (!filePath.toLowerCase().endsWith('.wav')) {
      _log.warning('[Transcode] 不是 .wav 文件: $relativePath', tag: 'Transcode');
      return TranscodeResult.failure(TranscodeError.notWavFile);
    }
    final debugOverride = debugTranscodeFileOverride;
    if (debugOverride != null) return debugOverride();

    final source = File(filePath);
    if (!await source.exists()) {
      _log.warning('[Transcode] 文件不存在: $relativePath', tag: 'Transcode');
      return TranscodeResult.failure(TranscodeError.fileNotFound);
    }

    final originalSize = await source.length();
    if (originalSize <= 0) {
      _log.warning('[Transcode] 源文件为空: $relativePath', tag: 'Transcode');
      return TranscodeResult.failure(
        TranscodeError.encodeFailed,
        detail: 'empty source file',
        originalSize: originalSize,
      );
    }

    TranscodeResult cancelledResult() => TranscodeResult.failure(
      TranscodeError.cancelled,
      originalSize: originalSize,
      format: format,
    );
    var lastProgress = -1.0;
    void reportProgress(double value) {
      final clamped = value.clamp(0.0, 1.0);
      if (clamped < lastProgress) return;
      lastProgress = clamped;
      onProgress?.call(clamped);
    }

    _log.info(
      '[Transcode] 开始处理: $relativePath -> ${format.displayName}',
      tag: 'Transcode',
    );

    final normalizedRelativePath = TranscodeMarkerService.normalizeRelativePath(
      relativePath,
    );
    final existingMarker = (await TranscodeMarkerService.instance.read(
      workDir,
    ))[normalizedRelativePath];
    final carriedOriginalSize = TranscodeMarkerService.carriedOriginalSize(
      existingMarker,
      sourceSize: originalSize,
    );
    // Work metadata is authoritative. If the caller has it, use it both for
    // the new marker and to repair a marker spoilt by an older conversion.
    final knownOriginalSize = originalSizeHint != null && originalSizeHint > 0
        ? originalSizeHint
        : carriedOriginalSize;
    if (existingMarker != null &&
        existingMarker.format == format &&
        existingMarker.size == originalSize) {
      _log.info(
        '[Transcode] 跳过已转码文件（标记匹配）: $relativePath (${format.displayName})',
        tag: 'Transcode',
      );
      if (knownOriginalSize != null &&
          knownOriginalSize != existingMarker.originalSize) {
        try {
          await TranscodeMarkerService.instance.markTranscoded(
            workDir,
            relativePath: relativePath,
            format: format,
            size: originalSize,
            originalSize: knownOriginalSize,
          );
        } catch (e) {
          _log.warning(
            '[Transcode] 修正标记原始大小失败: $relativePath ($e)',
            tag: 'Transcode',
          );
        }
      }
      reportProgress(1.0);
      return TranscodeResult.ok(
        convertedSize: originalSize,
        originalSize:
            knownOriginalSize ?? existingMarker.originalSize ?? originalSize,
        format: format,
      );
    }

    if (cancelToken?.isCancelled ?? false) return cancelledResult();

    // Some files have a .wav suffix but actually contain AAC/Opus/FLAC/MP4
    // data. Detect the real content so we neither feed non-PCM input to
    // libFLAC nor re-encode a file that is already in the target codec.
    final sourceCodec = await _integrity.detectAudioCodec(filePath);
    if (cancelToken?.isCancelled ?? false) return cancelledResult();
    if (_matchesTargetCodec(sourceCodec, format)) {
      final verify = await _integrity.verifyFile(filePath);
      if (!verify.success) {
        _log.error(
          '[Transcode] 源文件校验失败: $relativePath: ${verify.detail}',
          tag: 'Transcode',
        );
        return TranscodeResult.failure(
          TranscodeError.sourceVerificationFailed,
          detail: verify.detail,
          originalSize: originalSize,
          format: format,
        );
      }
      if (cancelToken?.isCancelled ?? false) return cancelledResult();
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
          originalSize: knownOriginalSize,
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
      reportProgress(1.0);
      return TranscodeResult.ok(
        convertedSize: originalSize,
        originalSize: knownOriginalSize ?? originalSize,
        format: format,
      );
    }

    final sourceVerify = await _integrity.verifyFile(filePath);
    if (!sourceVerify.success) {
      _log.error(
        '[Transcode] 源文件校验失败: $relativePath: ${sourceVerify.detail}',
        tag: 'Transcode',
      );
      return TranscodeResult.failure(
        TranscodeError.sourceVerificationFailed,
        detail: sourceVerify.detail,
        originalSize: originalSize,
        format: format,
      );
    }
    if (cancelToken?.isCancelled ?? false) return cancelledResult();

    if (!await isAvailable()) {
      return TranscodeResult.failure(
        TranscodeError.ffmpegMissing,
        originalSize: originalSize,
      );
    }

    final probe = await _integrity.probeAudio(filePath);
    final durationSeconds = probe?.duration;
    final durationMs = durationSeconds != null && durationSeconds > 0
        ? (durationSeconds * 1000).round()
        : null;
    if (cancelToken?.isCancelled ?? false) return cancelledResult();

    final extension = switch (format) {
      TranscodeFormat.flac => 'flac',
      TranscodeFormat.alac => 'm4a',
      TranscodeFormat.opus => 'opus',
      TranscodeFormat.aac => 'm4a',
      TranscodeFormat.none => 'tmp',
    };
    final tempStem = tempFileStem(relativePath);
    final tempPath = p.join(source.parent.path, '${tempStem}_$extension');
    final tempFile = File(tempPath);
    await _deleteStaleTemps(source.parent, tempStem);

    try {
      final encodeError = await _encodeWithBestBackend(
        input: filePath,
        output: tempPath,
        format: format,
        durationMs: durationMs,
        sourceCodec: sourceCodec,
        sampleRate: probe?.sampleRate,
        channels: probe?.channels,
        onProgress: reportProgress,
        cancelToken: cancelToken,
      );

      if (cancelToken?.isCancelled ?? false) {
        await _deleteQuietly(tempFile);
        _log.info('[Transcode] 已取消转码: $relativePath', tag: 'Transcode');
        return cancelledResult();
      }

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

      if (cancelToken?.isCancelled ?? false) {
        await _deleteQuietly(tempFile);
        return cancelledResult();
      }

      // Encoding itself is done; the verification below has no finer progress
      // to report, so mark the file complete before it runs.
      reportProgress(1.0);

      final outputVerify = await _integrity.verifyFile(tempPath);
      if (cancelToken?.isCancelled ?? false) {
        await _deleteQuietly(tempFile);
        return cancelledResult();
      }
      if (!outputVerify.success) {
        await _deleteQuietly(tempFile);
        _log.error(
          '[Transcode] 输出文件校验失败: $relativePath '
          '(${format.displayName}): ${outputVerify.detail}',
          tag: 'Transcode',
        );
        return TranscodeResult.failure(
          TranscodeError.outputVerificationFailed,
          detail: outputVerify.detail,
          originalSize: originalSize,
          format: format,
        );
      }

      // Replace the original in place: keep the exact same file path / suffix.
      if (cancelToken?.isCancelled ?? false) {
        await _deleteQuietly(tempFile);
        return cancelledResult();
      }
      final stamp = DateTime.now().microsecondsSinceEpoch;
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

      if (cancelToken?.isCancelled ?? false) {
        await _restoreOriginal(backup, source);
        _log.info('[Transcode] 取消转码，已恢复原文件: $relativePath', tag: 'Transcode');
        return cancelledResult();
      }

      final convertedSize = await replaced.length();
      await _deleteQuietly(backup);

      try {
        await TranscodeMarkerService.instance.markTranscoded(
          workDir,
          relativePath: relativePath,
          format: format,
          size: convertedSize,
          originalSize: knownOriginalSize ?? originalSize,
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

      reportProgress(1.0);
      _log.info(
        '[Transcode] 转码完成: $relativePath WAV($originalSize B) -> '
        '${format.displayName}($convertedSize B)，文件名保持不变',
        tag: 'Transcode',
      );
      return TranscodeResult.ok(
        convertedSize: convertedSize,
        originalSize: knownOriginalSize ?? originalSize,
        format: format,
      );
    } catch (e) {
      await _deleteQuietly(tempFile);
      if (cancelToken?.isCancelled ?? false) {
        return cancelledResult();
      }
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
    required int? durationMs,
    required String? sourceCodec,
    required int? sampleRate,
    required int? channels,
    void Function(double progress)? onProgress,
    TranscodeCancelToken? cancelToken,
  }) async {
    final slots = _encodeSlotsFor(format);
    if (!await slots.acquire(cancelToken)) return 'cancelled';
    try {
      return await _encodeWithBestBackendUnlocked(
        input: input,
        output: output,
        format: format,
        durationMs: durationMs,
        sourceCodec: sourceCodec,
        sampleRate: sampleRate,
        channels: channels,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
    } finally {
      slots.release();
    }
  }

  Future<String?> _encodeWithBestBackendUnlocked({
    required String input,
    required String output,
    required TranscodeFormat format,
    required int? durationMs,
    required String? sourceCodec,
    required int? sampleRate,
    required int? channels,
    void Function(double progress)? onProgress,
    TranscodeCancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled ?? false) return 'cancelled';
    if (format == TranscodeFormat.flac && _isPcmSourceCodec(sourceCodec)) {
      if (Platform.isAndroid) {
        final nativeError = await _encodeAndroidLibFlac(
          input: input,
          output: output,
          onProgress: onProgress,
          cancelToken: cancelToken,
        );
        if (nativeError == null) return null;
        if (cancelToken?.isCancelled ?? false) return 'cancelled';
        await _deleteQuietly(File(output));
        _log.warning(
          '[Transcode] libFLAC 失败，回退 ffmpeg-kit: $input: $nativeError',
          tag: 'Transcode',
        );
      } else if (Platform.isLinux && await _isDesktopFlacAvailable()) {
        final flacError = await _encodeDesktopFlac(
          input: input,
          output: output,
          onProgress: onProgress,
          cancelToken: cancelToken,
        );
        if (flacError == null) return null;
        if (cancelToken?.isCancelled ?? false) return 'cancelled';
        await _deleteQuietly(File(output));
        _log.warning(
          '[Transcode] flac CLI 失败，回退 ffmpeg: $input: $flacError',
          tag: 'Transcode',
        );
      }
    }
    if (cancelToken?.isCancelled ?? false) return 'cancelled';
    final needsResample =
        format == TranscodeFormat.opus ||
        (format == TranscodeFormat.aac &&
            sampleRate != null &&
            sampleRate > maxAacSampleRate);
    final useSoxr = needsResample
        ? (Platform.isAndroid ? true : await _isDesktopSoxrAvailable())
        : false;
    if (Platform.isAndroid) {
      return _encodeAndroid(
        input: input,
        output: output,
        format: format,
        durationMs: durationMs,
        channels: channels,
        sampleRate: sampleRate,
        useSoxr: useSoxr,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
    }
    return _encodeDesktop(
      input: input,
      output: output,
      format: format,
      durationMs: durationMs,
      channels: channels,
      sampleRate: sampleRate,
      useSoxr: useSoxr,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
  }

  Future<String?> _encodeAndroidLibFlac({
    required String input,
    required String output,
    void Function(double progress)? onProgress,
    TranscodeCancelToken? cancelToken,
  }) async {
    final progressToken = DateTime.now().microsecondsSinceEpoch;
    if (cancelToken?.isCancelled ?? false) return 'libFLAC cancelled';
    Timer? progressTimer;
    var pollInFlight = false;
    if (onProgress != null) {
      progressTimer = Timer.periodic(const Duration(milliseconds: 200), (
        _,
      ) async {
        if (pollInFlight) return;
        pollInFlight = true;
        try {
          final value = await _flacChannel.invokeMethod<num>(
            'getEncodeProgress',
            {'token': progressToken},
          );
          final progress = value?.toDouble() ?? -1;
          if (progress >= 0) {
            onProgress(progress.clamp(0.0, 1.0));
          }
        } catch (_) {
          // Progress polling is best-effort; encode completion still reports
          // 100% from the caller.
        } finally {
          pollInFlight = false;
        }
      });
    }
    void abort() {
      unawaited(
        _flacChannel
            .invokeMethod<void>('cancelEncode', {'token': progressToken})
            .catchError((_) {}),
      );
    }

    cancelToken?.addListener(abort);
    try {
      final threads = math.max(1, math.min(4, Platform.numberOfProcessors));
      final result = await _flacChannel.invokeMethod<int>('encodeFlac', {
        'input': input,
        'output': output,
        'compressionLevel': flacCompressionLevel,
        'threads': threads,
        'token': progressToken,
      });
      if (result == 3 || (cancelToken?.isCancelled ?? false)) {
        return 'libFLAC cancelled';
      }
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
      cancelToken?.removeListener(abort);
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

  Future<bool> _isDesktopSoxrAvailable() async {
    final cached = _desktopSoxrAvailable;
    if (cached != null) return cached;
    try {
      final result = await Process.run('ffmpeg', [
        '-hide_banner',
        '-h',
        'filter=aresample',
      ]);
      final output = '${result.stdout}\n${result.stderr}'.toLowerCase();
      _desktopSoxrAvailable = result.exitCode == 0 && output.contains('soxr');
    } catch (_) {
      _desktopSoxrAvailable = false;
    }
    return _desktopSoxrAvailable!;
  }

  Future<String?> _encodeDesktopFlac({
    required String input,
    required String output,
    void Function(double progress)? onProgress,
    TranscodeCancelToken? cancelToken,
  }) async {
    try {
      if (cancelToken?.isCancelled ?? false) return 'cancelled';
      final threads = math.max(1, math.min(4, Platform.numberOfProcessors));
      final args = [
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
      void abort() {
        try {
          process.kill();
        } catch (_) {
          // The process may have exited between start and cancellation.
        }
      }

      cancelToken?.addListener(abort);
      try {
        final stderrBuffer = StringBuffer();
        final stdoutDone = process.stdout.drain<void>();
        var progressTail = '';
        var lastReportedPercent = -1;
        final stderrDone = process.stderr
            .transform(const SystemEncoding().decoder)
            .listen((chunk) {
              stderrBuffer.write(chunk);
              if (onProgress == null) return;
              final text = progressTail + chunk;
              for (final percent in parseFlacPercents(text)) {
                if (percent == lastReportedPercent) continue;
                lastReportedPercent = percent;
                onProgress((percent / 100).clamp(0.0, 1.0));
              }
              progressTail = text.length > 64
                  ? text.substring(text.length - 64)
                  : text;
            })
            .asFuture<void>();
        final exitCode = await process.exitCode;
        await stdoutDone;
        try {
          await stderrDone;
        } catch (_) {
          // stderr may already be closed after the process exits.
        }
        if (cancelToken?.isCancelled ?? false) return 'cancelled';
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
      } finally {
        cancelToken?.removeListener(abort);
      }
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
      TranscodeFormat.opus => codec == 'opus',
      TranscodeFormat.aac => codec == 'aac',
      TranscodeFormat.none => false,
    };
  }

  Future<String?> _encodeDesktop({
    required String input,
    required String output,
    required TranscodeFormat format,
    int? durationMs,
    int? channels,
    int? sampleRate,
    bool useSoxr = true,
    void Function(double progress)? onProgress,
    TranscodeCancelToken? cancelToken,
  }) async {
    try {
      if (cancelToken?.isCancelled ?? false) return 'cancelled';
      final args = [
        '-hide_banner',
        '-nostdin',
        '-nostats',
        '-progress',
        'pipe:1',
        ...buildFfmpegArgs(
          format,
          input,
          output,
          channels: channels,
          sampleRate: sampleRate,
          useSoxr: useSoxr,
        ),
      ];
      _log.info('[Transcode] ffmpeg ${args.join(' ')}', tag: 'Transcode');
      final process = await Process.start('ffmpeg', args);
      void abort() {
        try {
          process.kill();
        } catch (_) {
          // The process may have exited between start and cancellation.
        }
      }

      cancelToken?.addListener(abort);
      try {
        final stderrBuffer = StringBuffer();
        var totalMs = durationMs;
        final stdoutDone = process.stdout
            .transform(const SystemEncoding().decoder)
            .transform(const LineSplitter())
            .listen((line) {
              if (onProgress == null) return;
              final total =
                  totalMs ?? parseFfmpegDurationMs(stderrBuffer.toString());
              if (total == null || total <= 0) return;
              totalMs = total;
              final elapsedMs = parseFfmpegProgressLine(line);
              if (elapsedMs == null) return;
              onProgress((elapsedMs / total).clamp(0.0, 1.0));
            })
            .asFuture<void>();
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
        if (cancelToken?.isCancelled ?? false) return 'cancelled';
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
      } finally {
        cancelToken?.removeListener(abort);
      }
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
    int? durationMs,
    int? channels,
    int? sampleRate,
    bool useSoxr = true,
    void Function(double progress)? onProgress,
    TranscodeCancelToken? cancelToken,
  }) async {
    try {
      if (cancelToken?.isCancelled ?? false) return 'cancelled';
      final command = buildFfmpegArgs(
        format,
        input,
        output,
        channels: channels,
        sampleRate: sampleRate,
        useSoxr: useSoxr,
      ).map(_quotePath).join(' ');
      _log.info('[Transcode] ffmpeg-kit $command', tag: 'Transcode');
      final completer = Completer<Session>();
      final sessionFuture = FFmpegKit.executeAsync(
        command,
        (session) {
          if (!completer.isCompleted) completer.complete(session);
        },
        (log) {},
        (statistics) {
          if (onProgress == null) return;
          if (durationMs != null && durationMs > 0) {
            final elapsedMs = statistics.getTime();
            if (elapsedMs > 0) {
              onProgress((elapsedMs / durationMs).clamp(0.0, 1.0));
            }
          }
        },
      );
      void abort() {
        unawaited(
          sessionFuture.then((session) => session.cancel()).catchError((_) {}),
        );
      }

      cancelToken?.addListener(abort);
      try {
        final session = await completer.future;
        final returnCode = await session.getReturnCode();
        if (cancelToken?.isCancelled ?? false) return 'cancelled';
        final outputFile = File(output);
        if (ReturnCode.isSuccess(returnCode) &&
            await outputFile.exists() &&
            await outputFile.length() > 0) {
          return null;
        }
        return 'ffmpeg-kit failed (return code: $returnCode)';
      } finally {
        cancelToken?.removeListener(abort);
      }
    } catch (e) {
      if (cancelToken?.isCancelled ?? false) return 'cancelled';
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
      _log.error('[Transcode] 恢复原文件失败: ${original.path}: $e', tag: 'Transcode');
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Best-effort cleanup of a temporary output.
    }
  }

  /// Removes only this target's own earlier temp files (any output format).
  ///
  /// The task manager serializes transcodes of the same file, so these files
  /// are always stale attempts rather than another active encode.
  Future<void> _deleteStaleTemps(Directory directory, String stem) async {
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is File && p.basename(entity.path).startsWith('${stem}_')) {
        await _deleteQuietly(entity);
      }
    }
  }
}
