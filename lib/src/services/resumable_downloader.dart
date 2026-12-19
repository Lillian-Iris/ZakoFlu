import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

/// Thrown when the caller cancelled the download (pause / delete task).
class DownloadCancelledException implements Exception {
  const DownloadCancelledException();

  @override
  String toString() => 'Download cancelled';
}

/// Thrown when a download cannot continue after exhausting retries or on a
/// non-retryable HTTP / filesystem error.
class DownloadFailedException implements Exception {
  const DownloadFailedException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

class DownloadResult {
  const DownloadResult({
    required this.filePath,
    required this.bytes,
    required this.url,
    this.resumedFrom = 0,
  });

  final String filePath;
  final int bytes;
  final String url;

  /// Bytes that were already on disk and reused from a previous attempt.
  final int resumedFrom;
}

/// Internal signal for errors that are safe to retry (network hiccups,
/// truncated bodies, 5xx/408/429, range restarts, refreshed URLs).
class _RetryableDownloadException implements Exception {
  const _RetryableDownloadException(this.message, {this.retryAfter});

  final String message;
  final Duration? retryAfter;

  @override
  String toString() => message;
}

class _PartMeta {
  const _PartMeta({
    required this.url,
    this.totalBytes,
    this.lastModified,
    this.etag,
  });

  final String url;
  final int? totalBytes;
  final String? lastModified;
  final String? etag;

  /// Only a strong ETag is safe to use as an If-Range validator here.
  ///
  /// The official CDN (Cloudflare) omits Last-Modified on 206 responses and
  /// different edge PoPs can report different Last-Modified values for the
  /// same object. Sending `If-Range: <Last-Modified>` then makes Cloudflare
  /// answer 200 with the full body, defeating resume. So resume relies on a
  /// plain Range request plus the Content-Range total-size check instead.
  String? get validator {
    final e = etag;
    if (e != null && e.isNotEmpty && !e.startsWith('W/')) return e;
    return null;
  }

  Map<String, dynamic> toJson() => {
        'version': 1,
        'url': url,
        'totalBytes': totalBytes,
        'lastModified': lastModified,
        'etag': etag,
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
      };

  factory _PartMeta.fromJson(Map<String, dynamic> json) {
    return _PartMeta(
      url: json['url'] as String? ?? '',
      totalBytes: (json['totalBytes'] as num?)?.toInt(),
      lastModified: json['lastModified'] as String?,
      etag: json['etag'] as String?,
    );
  }
}

/// Resumable HTTP file downloader built for the official asmr-200 CDN.
///
/// The CDN supports `Range` (206) and `Last-Modified` but has no strong ETag,
/// so the downloader keeps a `.downloading` part file plus a dot-prefixed
/// sidecar JSON (`.‹name›.downloading.json`, ignored by the offline scanners).
/// Resuming sends `Range: bytes=<part-size>-` with `If-Range: <Last-Modified>`;
/// a 200 response (validator mismatch / server lost range support) transparently
/// restarts from byte zero, and a 416 response completes or restarts.
///
/// Retries use exponential backoff (honoring Retry-After) for network errors,
/// 408/429/5xx and truncated bodies. HTTP 403/404/410 can trigger a one-time
/// [urlRefresher] callback to re-fetch the download link.
class ResumableDownloader {
  ResumableDownloader({
    Dio? dio,
    this.maxAttempts = 4,
    this.retryBaseDelay = const Duration(seconds: 1),
    this.retryMaxDelay = const Duration(seconds: 30),
  }) : _dio = dio ?? Dio();

  final Dio _dio;
  final int maxAttempts;
  final Duration retryBaseDelay;
  final Duration retryMaxDelay;

  static String partFilePath(String filePath) => '$filePath.downloading';

  static String metaFilePath(String filePath) {
    return p.join(
      p.dirname(filePath),
      '.${p.basename(filePath)}.downloading.json',
    );
  }

  /// Removes the part file and its sidecar metadata (best-effort).
  static Future<void> cleanup(String filePath) async {
    await _deleteIfExists(File(partFilePath(filePath)));
    await _deleteIfExists(File(metaFilePath(filePath)));
  }

  Future<DownloadResult> download({
    required String url,
    required String filePath,
    required CancelToken cancelToken,
    Map<String, dynamic> headers = const {},
    int? expectedTotalBytes,
    void Function(int downloadedBytes, int? totalBytes)? onProgress,
    Future<String?> Function()? urlRefresher,
    void Function(String newUrl)? onUrlChanged,
  }) async {
    final part = File(partFilePath(filePath));
    final metaFile = File(metaFilePath(filePath));

    var currentUrl = url;
    var refreshedOnce = false;
    _PartMeta? meta = await _readMeta(metaFile);

    var existingSize = await part.exists() ? await part.length() : 0;
    if (existingSize > 0) {
      final stale = meta == null ||
          (expectedTotalBytes != null &&
              expectedTotalBytes > 0 &&
              meta.totalBytes != null &&
              meta.totalBytes != expectedTotalBytes);
      if (stale) {
        await cleanup(filePath);
        existingSize = 0;
        meta = null;
      } else {
        final knownTotal = meta.totalBytes ?? expectedTotalBytes;
        if (knownTotal != null && knownTotal > 0) {
          if (existingSize == knownTotal) {
            await _finalize(part, filePath, metaFile);
            return DownloadResult(
              filePath: filePath,
              bytes: existingSize,
              url: currentUrl,
              resumedFrom: existingSize,
            );
          }
          if (existingSize > knownTotal) {
            await cleanup(filePath);
            existingSize = 0;
            meta = null;
          }
        }
      }
    } else {
      if (meta != null) await _deleteIfExists(metaFile);
      meta = null;
    }

    String? lastFailure;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (cancelToken.isCancelled) {
        throw const DownloadCancelledException();
      }

      final requestHeaders = <String, dynamic>{
        ...headers,
        'Accept-Encoding': 'identity',
      };
      if (existingSize > 0) {
        requestHeaders['Range'] = 'bytes=$existingSize-';
        final validator = meta?.validator;
        if (validator != null && validator.isNotEmpty) {
          requestHeaders['If-Range'] = validator;
        }
      }

      try {
        final response = await _dio.get<ResponseBody>(
          currentUrl,
          options: Options(
            responseType: ResponseType.stream,
            headers: requestHeaders,
            validateStatus: (status) => status != null,
            sendTimeout: const Duration(seconds: 15),
            receiveTimeout: const Duration(seconds: 30),
          ),
          cancelToken: cancelToken,
        );

        final status = response.statusCode ?? 0;
        final respHeaders = response.headers;
        final lastModified =
            respHeaders.value(HttpHeaders.lastModifiedHeader);
        final etagRaw = respHeaders.value(HttpHeaders.etagHeader);
        final etag = (etagRaw != null &&
                etagRaw.isNotEmpty &&
                !etagRaw.startsWith('W/'))
            ? etagRaw
            : null;

        if (status == 200) {
          final total = int.tryParse(respHeaders.value('content-length') ?? '') ??
              expectedTotalBytes;
          meta = _PartMeta(
            url: currentUrl,
            totalBytes: total,
            lastModified: lastModified ?? meta?.lastModified,
            etag: etag ?? meta?.etag,
          );
          await _writeMeta(metaFile, meta);
          final received = await _streamToPart(
            response,
            part,
            append: false,
            cancelToken: cancelToken,
            baseBytes: 0,
            totalBytes: total,
            onProgress: onProgress,
          );
          if (total != null && total > 0 && received != total) {
            throw _RetryableDownloadException(
              '下载中断 ($received/$total 字节)',
            );
          }
          await _finalize(part, filePath, metaFile);
          return DownloadResult(
            filePath: filePath,
            bytes: received,
            url: currentUrl,
            resumedFrom: 0,
          );
        }

        if (status == 206) {
          final range = _parseContentRange(
            respHeaders.value('content-range'),
          );
          if (range == null || range.start != existingSize) {
            await _discardResponse(response);
            await cleanup(filePath);
            existingSize = 0;
            meta = null;
            throw const _RetryableDownloadException(
              'range 响应与本地进度不一致，重新下载',
            );
          }
          final total = range.total ?? expectedTotalBytes ?? meta?.totalBytes;
          final knownTotal = meta?.totalBytes ?? expectedTotalBytes;
          if (total != null &&
              knownTotal != null &&
              knownTotal > 0 &&
              total != knownTotal) {
            await _discardResponse(response);
            await cleanup(filePath);
            existingSize = 0;
            meta = null;
            throw const _RetryableDownloadException(
              '远端文件大小已变化，重新下载',
            );
          }
          meta = _PartMeta(
            url: currentUrl,
            totalBytes: total,
            lastModified: lastModified ?? meta?.lastModified,
            etag: etag ?? meta?.etag,
          );
          await _writeMeta(metaFile, meta);
          final received = await _streamToPart(
            response,
            part,
            append: true,
            cancelToken: cancelToken,
            baseBytes: existingSize,
            totalBytes: total,
            onProgress: onProgress,
          );
          final newSize = existingSize + received;
          if (total != null && total > 0 && newSize != total) {
            throw _RetryableDownloadException(
              '续传中断 ($newSize/$total 字节)',
            );
          }
          await _finalize(part, filePath, metaFile);
          return DownloadResult(
            filePath: filePath,
            bytes: newSize,
            url: currentUrl,
            resumedFrom: existingSize,
          );
        }

        if (status == 416) {
          final total =
              _parseUnsatisfiedRange(respHeaders.value('content-range'));
          await _discardResponse(response);
          if (existingSize > 0 && total != null && existingSize == total) {
            await _finalize(part, filePath, metaFile);
            return DownloadResult(
              filePath: filePath,
              bytes: existingSize,
              url: currentUrl,
              resumedFrom: existingSize,
            );
          }
          await cleanup(filePath);
          existingSize = 0;
          meta = null;
          throw const _RetryableDownloadException('HTTP 416，重新下载');
        }

        if (status == 403 || status == 404 || status == 410) {
          await _discardResponse(response);
          if (!refreshedOnce && urlRefresher != null) {
            refreshedOnce = true;
            String? newUrl;
            try {
              newUrl = await urlRefresher();
            } catch (_) {
              newUrl = null;
            }
            if (newUrl != null &&
                newUrl.isNotEmpty &&
                newUrl != currentUrl) {
              currentUrl = newUrl;
              onUrlChanged?.call(newUrl);
              if (meta != null) {
                meta = _PartMeta(
                  url: currentUrl,
                  totalBytes: meta.totalBytes,
                  lastModified: meta.lastModified,
                  etag: meta.etag,
                );
                await _writeMeta(metaFile, meta);
              }
              throw _RetryableDownloadException(
                'HTTP $status，已刷新下载链接',
              );
            }
          }
          throw DownloadFailedException(
            'HTTP $status：下载链接不可用',
            statusCode: status,
          );
        }

        if (status == 408 || status == 429 || status >= 500) {
          final retryAfter =
              _parseRetryAfter(respHeaders.value('retry-after'));
          await _discardResponse(response);
          throw _RetryableDownloadException(
            'HTTP $status',
            retryAfter: retryAfter,
          );
        }

        await _discardResponse(response);
        throw DownloadFailedException(
          'HTTP $status',
          statusCode: status,
        );
      } catch (e) {
        if (e is DownloadCancelledException) rethrow;
        if (cancelToken.isCancelled) {
          throw const DownloadCancelledException();
        }
        if (e is DownloadFailedException || e is FileSystemException) {
          rethrow;
        }

        final retryable = _asRetryable(e);
        if (retryable == null) {
          throw DownloadFailedException(e.toString());
        }
        lastFailure = retryable.message;

        // Pick up whatever was already written before the failure so the next
        // attempt resumes from the exact byte offset.
        try {
          existingSize = await part.exists() ? await part.length() : 0;
        } catch (_) {}
        meta = await _readMeta(metaFile) ?? meta;

        if (attempt == maxAttempts - 1) {
          throw DownloadFailedException(retryable.message);
        }
        await _delayOrCancel(
          _computeDelay(attempt, retryable.retryAfter),
          cancelToken,
        );
      }
    }

    throw DownloadFailedException(lastFailure ?? '下载失败');
  }

  // ──────────────────────────────────────────────
  // Response helpers
  // ──────────────────────────────────────────────

  Future<int> _streamToPart(
    Response<ResponseBody> response,
    File part, {
    required bool append,
    required CancelToken cancelToken,
    required int baseBytes,
    int? totalBytes,
    void Function(int downloadedBytes, int? totalBytes)? onProgress,
  }) async {
    final body = response.data;
    if (body == null) return 0;
    final sink = await part.open(mode: append ? FileMode.append : FileMode.write);
    var received = 0;
    final reportWatch = Stopwatch()..start();
    var lastReportMs = -1000;
    try {
      await for (final chunk in body.stream) {
        if (cancelToken.isCancelled) {
          throw const DownloadCancelledException();
        }
        if (chunk.isEmpty) continue;
        await sink.writeFrom(chunk);
        received += chunk.length;
        // 节流进度回调：每 120ms 最多一次，避免高并发时每个 chunk 都回到主 isolate。
        final nowMs = reportWatch.elapsedMilliseconds;
        if (nowMs - lastReportMs >= 120) {
          lastReportMs = nowMs;
          onProgress?.call(baseBytes + received, totalBytes);
        }
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    onProgress?.call(baseBytes + received, totalBytes);
    return received;
  }

  Future<void> _discardResponse(Response<ResponseBody> response) async {
    final body = response.data;
    if (body == null) return;
    try {
      final subscription = body.stream.listen((_) {}, onError: (_) {});
      await subscription.cancel();
    } catch (_) {}
  }

  static Future<void> _finalize(
    File part,
    String filePath,
    File metaFile,
  ) async {
    final target = File(filePath);
    if (await target.exists()) {
      await target.delete();
    }
    await part.rename(filePath);
    await _deleteIfExists(metaFile);
  }

  static Future<void> _deleteIfExists(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  static Future<_PartMeta?> _readMeta(File file) async {
    try {
      if (!await file.exists()) return null;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return _PartMeta.fromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeMeta(File file, _PartMeta meta) async {
    try {
      final parent = file.parent;
      if (!await parent.exists()) await parent.create(recursive: true);
      await file.writeAsString(jsonEncode(meta.toJson()), flush: true);
    } catch (_) {}
  }

  // ──────────────────────────────────────────────
  // Parsing / retry helpers
  // ──────────────────────────────────────────────

  static ({int start, int? end, int? total})? _parseContentRange(
    String? header,
  ) {
    if (header == null) return null;
    final match = RegExp(r'bytes\s+(\d+)-(\d+)/(\d+|\*)').firstMatch(header);
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final totalRaw = match.group(3)!;
    final total = totalRaw == '*' ? null : int.tryParse(totalRaw);
    if (start == null || end == null) return null;
    return (start: start, end: end, total: total);
  }

  static int? _parseUnsatisfiedRange(String? header) {
    if (header == null) return null;
    final match = RegExp(r'bytes\s+\*/(\d+)').firstMatch(header);
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  static Duration? _parseRetryAfter(String? header) {
    if (header == null || header.trim().isEmpty) return null;
    final value = header.trim();
    final seconds = int.tryParse(value);
    if (seconds != null) {
      if (seconds <= 0) return Duration.zero;
      return Duration(seconds: seconds);
    }
    try {
      final date = HttpDate.parse(value);
      final diff = date.difference(DateTime.now().toUtc());
      return diff.isNegative ? Duration.zero : diff;
    } catch (_) {
      return null;
    }
  }

  Duration _computeDelay(int attempt, Duration? retryAfter) {
    if (retryAfter != null) {
      return retryAfter > retryMaxDelay ? retryMaxDelay : retryAfter;
    }
    final multiplier = 1 << attempt.clamp(0, 10);
    final delay = retryBaseDelay * multiplier;
    return delay > retryMaxDelay ? retryMaxDelay : delay;
  }

  static _RetryableDownloadException? _asRetryable(Object error) {
    if (error is _RetryableDownloadException) return error;
    if (error is DioException) {
      switch (error.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
        case DioExceptionType.connectionError:
        case DioExceptionType.unknown:
          return _RetryableDownloadException(
            error.message ?? '网络错误 (${error.type.name})',
          );
        case DioExceptionType.cancel:
          return null;
        case DioExceptionType.badResponse:
        case DioExceptionType.badCertificate:
          return null;
      }
    }
    if (error is SocketException ||
        error is HttpException ||
        error is TimeoutException) {
      return _RetryableDownloadException(error.toString());
    }
    return null;
  }

  Future<void> _delayOrCancel(
    Duration duration,
    CancelToken cancelToken,
  ) async {
    if (cancelToken.isCancelled) {
      throw const DownloadCancelledException();
    }
    if (duration <= Duration.zero) return;
    final completer = Completer<void>();
    final timer = Timer(duration, () {
      if (!completer.isCompleted) completer.complete();
    });
    cancelToken.whenCancel.then((_) {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.completeError(const DownloadCancelledException());
      }
    });
    await completer.future;
  }
}
