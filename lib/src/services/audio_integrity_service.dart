import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:ffmpeg_kit_flutter_new_audio/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_audio/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new_audio/return_code.dart';
import 'package:ffmpeg_kit_flutter_new_audio/session.dart';
import 'package:flutter/services.dart';

import 'log_service.dart';

class AudioProbeInfo {
  const AudioProbeInfo({
    this.codec,
    this.duration,
    this.formatName,
    this.sampleRate,
    this.channels,
  });

  final String? codec;
  final double? duration;
  final String? formatName;
  final int? sampleRate;
  final int? channels;
}

class AudioVerifyResult {
  const AudioVerifyResult._({required this.success, this.codec, this.detail});

  factory AudioVerifyResult.ok({String? codec, String? detail}) =>
      AudioVerifyResult._(success: true, codec: codec, detail: detail);

  factory AudioVerifyResult.fail({String? codec, required String detail}) =>
      AudioVerifyResult._(success: false, codec: codec, detail: detail);

  final bool success;
  final String? codec;
  final String? detail;
}

class _WavStructure {
  const _WavStructure({
    required this.isWav,
    this.error,
    this.pcm = false,
    this.detail,
  });

  final bool isWav;
  final String? error;
  final bool pcm;
  final String? detail;

  bool get ok => isWav && error == null;
}

/// Lightweight content probing and playability verification for downloaded
/// audio files.
///
/// Checks are intentionally tiered:
/// - PCM WAV: validate RIFF/fmt/data chunk lengths without decoding audio.
/// - FLAC: decode the whole stream with libFLAC and verify the STREAMINFO MD5.
/// - AAC/Opus/other containers: ffprobe header/stream check.
class AudioIntegrityService {
  AudioIntegrityService._();

  static final AudioIntegrityService instance = AudioIntegrityService._();

  final LogService _log = LogService.instance;
  static const MethodChannel _flacChannel = MethodChannel(
    'com.meteor.kikoeruflutter/flac_encoder',
  );

  /// Probes the real audio codec of [path].
  ///
  /// Fast header detection handles PCM WAV, native FLAC and ADTS AAC without
  /// spawning ffprobe; MP4/WAV-with-AAC and unknown containers fall back to
  /// ffprobe.
  Future<String?> detectAudioCodec(String path) async {
    final sniffed = await _sniffHeaderCodec(path);
    if (sniffed != null && sniffed != 'wav_other') return sniffed;
    final info = await probeAudio(path);
    return info?.codec;
  }

  /// Verifies that [path] is structurally complete and playable.
  ///
  /// If [expectedBytes] is positive, the actual file length must match it.
  Future<AudioVerifyResult> verifyFile(
    String path, {
    int? expectedBytes,
  }) async {
    final stopwatch = Stopwatch()..start();
    AudioVerifyResult result;
    try {
      final file = File(path);
      if (!await file.exists()) {
        return AudioVerifyResult.fail(detail: '文件不存在');
      }
      final length = await file.length();
      if (length <= 0) {
        return AudioVerifyResult.fail(detail: '文件为空');
      }
      if (expectedBytes != null &&
          expectedBytes > 0 &&
          length != expectedBytes) {
        return AudioVerifyResult.fail(
          detail: '文件大小不一致：期望 $expectedBytes 字节，实际 $length 字节',
        );
      }

      final sniffed = await _sniffHeaderCodec(path);
      if (sniffed == 'flac') {
        result = await _verifyFlac(path);
      } else if (sniffed == 'pcm' || sniffed == 'wav_other') {
        final wav = await _checkWavStructure(path);
        if (wav.isWav) {
          if (!wav.ok) {
            result = AudioVerifyResult.fail(
              codec: wav.pcm ? 'pcm' : null,
              detail: 'WAV 结构校验失败：${wav.error}',
            );
          } else if (wav.pcm) {
            final probed = await _verifyWithProbe(path);
            result = probed.success
                ? AudioVerifyResult.ok(
                    codec: 'pcm',
                    detail: 'WAV 块完整；${probed.detail ?? 'ffprobe 校验通过'}',
                  )
                : AudioVerifyResult.fail(
                    codec: 'pcm',
                    detail: 'WAV 块完整，但 ${probed.detail ?? 'ffprobe 校验失败'}',
                  );
          } else {
            result = await _verifyWithProbe(path);
          }
        } else {
          result = await _verifyWithProbe(path);
        }
      } else {
        result = await _verifyWithProbe(path);
      }
    } catch (e) {
      result = AudioVerifyResult.fail(detail: '校验异常：$e');
    }

    if (result.success) {
      _log.info(
        '[Verify] 校验通过: $path (${result.codec ?? 'unknown'}, '
        '${stopwatch.elapsedMilliseconds} ms) ${result.detail ?? ''}',
        tag: 'Verify',
      );
    } else {
      _log.warning(
        '[Verify] 校验失败: $path (${stopwatch.elapsedMilliseconds} ms) '
        '${result.detail ?? ''}',
        tag: 'Verify',
      );
    }
    return result;
  }

  Future<AudioVerifyResult> _verifyWithProbe(String path) async {
    final info = await probeAudio(path);
    if (info == null || info.codec == null || info.codec!.isEmpty) {
      return AudioVerifyResult.fail(detail: 'ffprobe 无法解析音频流');
    }
    final codec = info.codec!.toLowerCase();
    if (codec == 'flac') {
      return _verifyFlac(path);
    }
    if (info.duration != null && info.duration! <= 0) {
      return AudioVerifyResult.fail(
        codec: codec,
        detail: 'ffprobe 报告音频时长为 ${info.duration}',
      );
    }
    return AudioVerifyResult.ok(codec: codec, detail: 'ffprobe 校验通过（$codec）');
  }

  Future<AudioVerifyResult> _verifyFlac(String path) async {
    if (Platform.isAndroid) {
      try {
        final code = await _flacChannel.invokeMethod<int>('verifyFlac', {
          'path': path,
        });
        if (code == 0) {
          return AudioVerifyResult.ok(
            codec: 'flac',
            detail: 'libFLAC 解码与 MD5 校验通过',
          );
        }
        if (code == 2) {
          return AudioVerifyResult.fail(
            codec: 'flac',
            detail: 'FLAC 解码或 MD5 校验失败',
          );
        }
        // code == 1 (not a native FLAC stream) or -98/-99: fall back to
        // ffmpeg full decode before declaring the file broken.
      } on MissingPluginException {
        // Fall through to ffmpeg decode.
      } catch (_) {
        // Fall through to ffmpeg decode.
      }
      return _verifyWithFfmpeg(path, 'flac');
    }

    if (Platform.isLinux) {
      try {
        final result = await Process.run('flac', ['-t', '-s', path]);
        if (result.exitCode == 0) {
          return AudioVerifyResult.ok(
            codec: 'flac',
            detail: 'flac -t 解码与 MD5 校验通过',
          );
        }
        final stderrText = '${result.stderr}'.trim();
        return AudioVerifyResult.fail(
          codec: 'flac',
          detail: stderrText.isEmpty
              ? 'flac -t 校验失败（退出码 ${result.exitCode}）'
              : 'flac -t 校验失败：$stderrText',
        );
      } on ProcessException {
        return _verifyWithFfmpeg(path, 'flac');
      } catch (_) {
        return _verifyWithFfmpeg(path, 'flac');
      }
    }

    return _verifyWithFfmpeg(path, 'flac');
  }

  Future<AudioVerifyResult> _verifyWithFfmpeg(String path, String codec) async {
    if (Platform.isAndroid) {
      try {
        final command = '-v error -i ${_quotePath(path)} -f null -';
        final completer = Completer<Session>();
        FFmpegKit.executeAsync(command, (session) {
          if (!completer.isCompleted) completer.complete(session);
        });
        final session = await completer.future;
        final returnCode = await session.getReturnCode();
        if (ReturnCode.isSuccess(returnCode)) {
          return AudioVerifyResult.ok(codec: codec, detail: 'ffmpeg 完整解码校验通过');
        }
        return AudioVerifyResult.fail(
          codec: codec,
          detail: 'ffmpeg 完整解码校验失败（返回码 $returnCode）',
        );
      } catch (e) {
        return AudioVerifyResult.fail(codec: codec, detail: 'ffmpeg 解码校验异常：$e');
      }
    }

    try {
      final result = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-i',
        path,
        '-f',
        'null',
        '-',
      ]);
      if (result.exitCode == 0) {
        return AudioVerifyResult.ok(codec: codec, detail: 'ffmpeg 完整解码校验通过');
      }
      final lines = '${result.stderr}'
          .trim()
          .split('\n')
          .where((line) => line.trim().isNotEmpty)
          .toList();
      final tail = lines.length > 4
          ? lines.sublist(lines.length - 4).join('\n')
          : lines.join('\n');
      return AudioVerifyResult.fail(
        codec: codec,
        detail: tail.isEmpty
            ? 'ffmpeg 解码校验失败（退出码 ${result.exitCode}）'
            : 'ffmpeg 解码校验失败：$tail',
      );
    } on ProcessException catch (e) {
      return AudioVerifyResult.fail(
        codec: codec,
        detail: 'ffmpeg 不可用：${e.message}',
      );
    } catch (e) {
      return AudioVerifyResult.fail(codec: codec, detail: 'ffmpeg 校验异常：$e');
    }
  }

  /// Parses the RIFF/WAVE chunk table using seeks only; never reads audio data.
  Future<_WavStructure> _checkWavStructure(String path) async {
    RandomAccessFile? raf;
    try {
      raf = await File(path).open();
      final fileLength = await raf.length();
      if (fileLength < 12) {
        return const _WavStructure(isWav: false);
      }
      await raf.setPosition(0);
      final header = await raf.read(12);
      if (header.length < 12 ||
          _ascii(header, 0, 4) != 'RIFF' ||
          _ascii(header, 8, 12) != 'WAVE') {
        return const _WavStructure(isWav: false);
      }

      final riffSize = _u32(header, 4);
      final declaredEnd = riffSize == 0 || riffSize == 0xFFFFFFFF
          ? null
          : 8 + riffSize;
      if (declaredEnd != null && declaredEnd > fileLength) {
        _log.info(
          '[Verify] WAV RIFF 声明长度比实际文件长 '
          '${declaredEnd - fileLength} 字节，按块结构继续校验',
          tag: 'Verify',
        );
      }

      var pos = 12;
      var formatTag = 0;
      var actualTag = 0;
      var channels = 0;
      var sampleRate = 0;
      var blockAlign = 0;
      var bitsPerSample = 0;
      var validBits = 0;
      var fmtFound = false;
      var dataFound = false;
      var dataBytes = 0;
      var dataEnd = 0;

      while (pos + 8 <= fileLength) {
        await raf.setPosition(pos);
        final chunkHeader = await raf.read(8);
        if (chunkHeader.length < 8) {
          return const _WavStructure(isWav: true, error: '块头不完整');
        }
        final id = _ascii(chunkHeader, 0, 4);
        final size = _u32(chunkHeader, 4);
        final payload = pos + 8;
        if (payload + size > fileLength) {
          return _WavStructure(
            isWav: true,
            error:
                '“$id”块声明 $size 字节，但文件只剩 '
                '${fileLength - payload} 字节',
          );
        }

        if (id == 'fmt ') {
          if (size < 16) {
            return const _WavStructure(isWav: true, error: 'fmt 块过短');
          }
          final toRead = math.min<int>(size, 40);
          await raf.setPosition(payload);
          final fmt = await raf.read(toRead);
          if (fmt.length < 16) {
            return const _WavStructure(isWav: true, error: 'fmt 块读取失败');
          }
          formatTag = _u16(fmt, 0);
          channels = _u16(fmt, 2);
          sampleRate = _u32(fmt, 4);
          blockAlign = _u16(fmt, 12);
          bitsPerSample = _u16(fmt, 14);
          validBits = bitsPerSample;
          actualTag = formatTag;
          if (formatTag == 0xFFFE) {
            if (size < 40 || fmt.length < 40) {
              return const _WavStructure(
                isWav: true,
                error: 'WAVE_FORMAT_EXTENSIBLE 信息不完整',
              );
            }
            validBits = _u16(fmt, 18);
            actualTag = _u16(fmt, 24);
          }
          fmtFound = true;
        } else if (id == 'data') {
          dataFound = true;
          dataBytes = size;
          dataEnd = math.max(dataEnd, payload + size);
        }

        final next = payload + size + (size & 1);
        if (next <= pos) {
          return const _WavStructure(isWav: true, error: '块长度异常');
        }
        pos = next;
      }

      if (!fmtFound) {
        return const _WavStructure(isWav: true, error: '缺少 fmt 块');
      }
      if (!dataFound) {
        return const _WavStructure(isWav: true, error: '缺少 data 块');
      }
      if (dataBytes <= 0) {
        return const _WavStructure(isWav: true, error: 'data 块为空');
      }
      if (declaredEnd != null && declaredEnd < dataEnd) {
        return _WavStructure(
          isWav: true,
          error:
              'RIFF 声明长度 ${declaredEnd - 8} 比 data 块结束位置 '
              '${dataEnd - 8} 短',
        );
      }

      final pcmLike =
          actualTag == 1 &&
          (bitsPerSample == 8 ||
              bitsPerSample == 16 ||
              bitsPerSample == 24 ||
              bitsPerSample == 32) &&
          (validBits == 0 || validBits == bitsPerSample) &&
          channels >= 1 &&
          channels <= 8 &&
          sampleRate > 0 &&
          blockAlign == channels * (bitsPerSample ~/ 8);
      if (pcmLike && dataBytes % blockAlign != 0) {
        return _WavStructure(
          isWav: true,
          pcm: true,
          error:
              'data 块长度 $dataBytes 不是帧对齐'
              '（blockAlign=$blockAlign）',
        );
      }

      return _WavStructure(
        isWav: true,
        pcm: pcmLike,
        detail: pcmLike
            ? 'WAV 头与 data 块完整（$dataBytes 字节）'
            : 'WAV 容器结构完整（非 PCM）',
      );
    } catch (e) {
      return _WavStructure(isWav: true, error: '$e');
    } finally {
      await raf?.close();
    }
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
      if (bytes.length >= 2 && bytes[0] == 0xFF && (bytes[1] & 0xF6) == 0xF0) {
        return 'aac';
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      await raf?.close();
    }
  }

  String? _wavCodecFromHeader(List<int> bytes) {
    var pos = 12;
    while (pos + 8 <= bytes.length) {
      final id = _ascii(bytes, pos, pos + 4);
      final size = _u32(bytes, pos + 4);
      final payload = pos + 8;
      if (id == 'fmt ' && payload + 16 <= bytes.length) {
        final formatTag = _u16(bytes, payload);
        final channels = _u16(bytes, payload + 2);
        final blockAlign = _u16(bytes, payload + 12);
        final bits = _u16(bytes, payload + 14);
        var actualTag = formatTag;
        var validBits = bits;
        if (formatTag == 0xFFFE) {
          if (size < 40 || payload + 40 > bytes.length) return 'wav_other';
          validBits = _u16(bytes, payload + 18);
          actualTag = _u16(bytes, payload + 24);
        }
        final pcmLike =
            actualTag == 1 &&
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

  /// Probes first audio stream codec/duration via ffprobe.
  Future<AudioProbeInfo?> probeAudio(String path) async {
    if (Platform.isAndroid) {
      try {
        final session = await FFprobeKit.getMediaInformation(path);
        final information = session.getMediaInformation();
        if (information == null) return null;
        for (final stream in information.getStreams()) {
          if (stream.getType() == 'audio') {
            final codec = stream.getCodec();
            if (codec != null && codec.isNotEmpty) {
              return AudioProbeInfo(
                codec: codec.toLowerCase(),
                duration: double.tryParse(information.getDuration() ?? ''),
                formatName: information.getFormat(),
                sampleRate: int.tryParse(stream.getSampleRate() ?? ''),
                channels: channelCountFromLayout(stream.getChannelLayout()),
              );
            }
          }
        }
      } catch (_) {
        // Probe output is best-effort; fall back to the other probe paths.
      }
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
          'stream=codec_name,duration,sample_rate,channels:'
              'format=duration,format_name',
          '-of',
          'json',
          path,
        ]);
        if (result.exitCode == 0) {
          final decoded = jsonDecode(result.stdout.toString());
          if (decoded is Map) {
            final streams = decoded['streams'];
            if (streams is List && streams.isNotEmpty) {
              final stream = streams.first;
              if (stream is Map) {
                final codec = stream['codec_name']?.toString();
                if (codec != null && codec.isNotEmpty) {
                  final format = decoded['format'];
                  final formatDuration = format is Map
                      ? double.tryParse(format['duration']?.toString() ?? '')
                      : null;
                  final streamDuration = double.tryParse(
                    stream['duration']?.toString() ?? '',
                  );
                  return AudioProbeInfo(
                    codec: codec.toLowerCase(),
                    duration: streamDuration ?? formatDuration,
                    formatName: format is Map
                        ? format['format_name']?.toString()
                        : null,
                    sampleRate: _parseProbeInt(stream['sample_rate']),
                    channels: _parseProbeInt(stream['channels']),
                  );
                }
              }
            }
          }
        }
      } catch (_) {
        // Probe output is best-effort; fall back to the other probe paths.
      }
      return null;
    }
    return null;
  }

  /// Extracts a channel count from an ffprobe channel layout string.
  ///
  /// Handles named layouts ("mono", "stereo", "quad") and positional
  /// layouts such as "5.1", "5.1(side)" or "7.1(wide)".
  static int? channelCountFromLayout(String? layout) {
    if (layout == null) return null;
    final normalized = layout.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    final base = normalized.split(RegExp(r'[\s(]')).first;
    const named = {
      'mono': 1,
      'stereo': 2,
      'downmix': 2,
      'quad': 4,
      'hexagonal': 6,
      'octagonal': 8,
    };
    final namedCount = named[base];
    if (namedCount != null) return namedCount;
    if (RegExp(r'^\d+(\.\d+)*$').hasMatch(base)) {
      var total = 0;
      for (final part in base.split('.')) {
        total += int.parse(part);
      }
      return total > 0 ? total : null;
    }
    return null;
  }

  static int? _parseProbeInt(Object? value) {
    if (value is num) return value.toInt();
    if (value == null) return null;
    return int.tryParse(value.toString());
  }

  static int _u16(List<int> bytes, int offset) {
    return bytes[offset] | (bytes[offset + 1] << 8);
  }

  static int _u32(List<int> bytes, int offset) {
    return bytes[offset] |
        (bytes[offset + 1] << 8) |
        (bytes[offset + 2] << 16) |
        (bytes[offset + 3] << 24);
  }

  static String _ascii(List<int> bytes, int start, int end) {
    return String.fromCharCodes(bytes.sublist(start, end));
  }

  static String _quotePath(String value) =>
      value.contains(' ') ? '"$value"' : value;
}
