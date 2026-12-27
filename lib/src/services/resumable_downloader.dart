import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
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
  const _RetryableDownloadException(
    this.message, {
    this.retryAfter,
    this.sharedCooldown = false,
  });

  final String message;
  final Duration? retryAfter;
  final bool sharedCooldown;

  @override
  String toString() => message;
}

/// Internal signal used by segmented downloads to discard local progress and
/// fall back to a fresh single-connection attempt.
class _RestartDownloadException implements Exception {
  const _RestartDownloadException(this.message);

  final String message;

  @override
  String toString() => message;
}

class _Segment {
  _Segment({required this.start, required this.end, this.downloaded = 0});

  final int start;
  int end;
  int downloaded;
  int slowReconnects = 0;

  int get length => end - start + 1;
  int get remaining => length - downloaded;
  bool get isComplete => downloaded >= length;

  Map<String, dynamic> toJson() => {
    'start': start,
    'end': end,
    'downloaded': downloaded,
  };

  static _Segment? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final start = (raw['start'] as num?)?.toInt();
    final end = (raw['end'] as num?)?.toInt();
    final downloaded = (raw['downloaded'] as num?)?.toInt();
    if (start == null ||
        end == null ||
        downloaded == null ||
        start < 0 ||
        end < start ||
        downloaded < 0 ||
        downloaded > end - start + 1) {
      return null;
    }
    return _Segment(start: start, end: end, downloaded: downloaded);
  }
}

class _PartMeta {
  _PartMeta({
    required this.url,
    this.totalBytes,
    this.lastModified,
    this.etag,
    List<_Segment>? segments,
  }) : segments = segments ?? const [];

  final String url;
  final int? totalBytes;
  final String? lastModified;
  final String? etag;
  final List<_Segment> segments;

  bool get isSegmented => segments.isNotEmpty;
  int get totalDownloaded =>
      segments.fold<int>(0, (sum, segment) => sum + segment.downloaded);
  bool get allSegmentsComplete =>
      segments.isNotEmpty && segments.every((segment) => segment.isComplete);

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
    'version': isSegmented ? 2 : 1,
    'url': url,
    'totalBytes': totalBytes,
    'lastModified': lastModified,
    'etag': etag,
    if (isSegmented)
      'segments': segments.map((segment) => segment.toJson()).toList(),
    'updatedAt': DateTime.now().toUtc().toIso8601String(),
  };

  factory _PartMeta.fromJson(Map<String, dynamic> json) {
    List<_Segment>? segments;
    final rawSegments = json['segments'];
    if (rawSegments is List) {
      segments = <_Segment>[];
      for (final raw in rawSegments) {
        final segment = _Segment.fromJson(raw);
        if (segment == null) {
          throw const FormatException('Invalid segment metadata');
        }
        segments.add(segment);
      }
    }
    if (json['version'] == 2 && (segments == null || segments.isEmpty)) {
      throw const FormatException('Missing segment metadata');
    }
    return _PartMeta(
      url: json['url'] as String? ?? '',
      totalBytes: (json['totalBytes'] as num?)?.toInt(),
      lastModified: json['lastModified'] as String?,
      etag: json['etag'] as String?,
      segments: segments,
    );
  }

  _PartMeta copyWithUrl(String newUrl) {
    return _PartMeta(
      url: newUrl,
      totalBytes: totalBytes,
      lastModified: lastModified,
      etag: etag,
      segments: [
        for (final segment in segments)
          _Segment(
            start: segment.start,
            end: segment.end,
            downloaded: segment.downloaded,
          ),
      ],
    );
  }
}

/// Tracks one file's live segment speeds relative to its own peak and peers.
class _DownloadSpeedMonitor {
  _DownloadSpeedMonitor({required this.floorBytesPerSecond});

  final double floorBytesPerSecond;
  final Map<_Segment, double> _speeds = {};
  double _peakTotalBytesPerSecond = 0;

  void update(_Segment segment, double bytesPerSecond) {
    _speeds[segment] = bytesPerSecond;
    final total = _speeds.values.fold<double>(0, (sum, speed) => sum + speed);
    if (total > _peakTotalBytesPerSecond) {
      _peakTotalBytesPerSecond = total;
    }
  }

  void remove(_Segment segment) {
    _speeds.remove(segment);
  }

  void observeTotal(int bytesSinceStart, int elapsedMs) {
    if (bytesSinceStart <= 0 || elapsedMs <= 0) return;
    final speed = bytesSinceStart * 1000 / elapsedMs;
    if (speed > _peakTotalBytesPerSecond) {
      _peakTotalBytesPerSecond = speed;
    }
  }

  bool isSlow(_Segment segment) {
    if (_peakTotalBytesPerSecond <= 0) return false;
    final speed = _speeds[segment] ?? 0;
    final peakThreshold = math.max(
      _peakTotalBytesPerSecond * 0.2,
      floorBytesPerSecond,
    );
    if (speed < peakThreshold) return true;
    var fastestPeer = 0.0;
    for (final entry in _speeds.entries) {
      if (identical(entry.key, segment)) continue;
      if (entry.value > fastestPeer) fastestPeer = entry.value;
    }
    return fastestPeer > 0 && speed < fastestPeer * 0.25;
  }
}

class _DownloadUrlController {
  _DownloadUrlController({
    required String url,
    required Map<String, dynamic> headers,
    this._refresher,
    this._headersRefresher,
    this._onUrlChanged,
  }) : currentUrl = url,
       headers = Map<String, dynamic>.from(headers);

  String currentUrl;
  Map<String, dynamic> headers;
  final Future<String?> Function()? _refresher;
  final Future<Map<String, dynamic>> Function(String newUrl)? _headersRefresher;
  final void Function(String newUrl)? _onUrlChanged;
  Future<String?>? _refreshFuture;
  bool _refreshCompleted = false;
  bool _refreshedOnce = false;

  /// Returns the refreshed URL, or null when no refresh is possible.
  Future<String?> refresh(String failedUrl) {
    if (currentUrl != failedUrl) return Future.value(currentUrl);
    if (_refreshFuture != null && !_refreshCompleted) return _refreshFuture!;
    if (_refreshedOnce) return Future.value(null);
    _refreshedOnce = true;
    final future = _doRefresh().then((value) {
      _refreshCompleted = true;
      return value;
    });
    _refreshFuture = future;
    return future;
  }

  Future<String?> _doRefresh() async {
    final refresher = _refresher;
    if (refresher == null) return null;
    String? newUrl;
    try {
      newUrl = await refresher();
    } catch (_) {
      newUrl = null;
    }
    if (newUrl == null || newUrl.isEmpty || newUrl == currentUrl) return null;
    currentUrl = newUrl;
    final headersRefresher = _headersRefresher;
    if (headersRefresher != null) {
      try {
        headers = Map<String, dynamic>.from(await headersRefresher(newUrl));
      } catch (_) {
        // Never reuse credentials for an unverified refreshed URL.
        headers = const {};
      }
    }
    _onUrlChanged?.call(newUrl);
    return newUrl;
  }
}

class _RetryGate {
  DateTime? _cooldownUntil;

  void extend(Duration duration) {
    if (duration <= Duration.zero) return;
    final until = DateTime.now().add(duration);
    final current = _cooldownUntil;
    if (current == null || until.isAfter(current)) _cooldownUntil = until;
  }

  Duration remaining() {
    final until = _cooldownUntil;
    if (until == null) return Duration.zero;
    final diff = until.difference(DateTime.now());
    return diff.isNegative ? Duration.zero : diff;
  }
}

class _AsyncMutex {
  Future<void> _tail = Future.value();

  Future<T> synchronized<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }
}

/// Resumable HTTP file downloader built for the official asmr-200 CDN.
///
/// Large files are split into a few `Range` (206) segments that write into one
/// `.downloading` part file at fixed offsets. Each task runs at most
/// [maxSegmentsPerFile] segment workers, and the dedicated HTTP client caps
/// sockets per host and closes idle sockets. Small files and old version-1
/// sidecars keep the single-stream path.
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
    this.segmentThresholdBytes = defaultSegmentThresholdBytes,
    this.minSegmentBytes = defaultMinSegmentBytes,
    this.maxSegmentsPerFile = defaultMaxSegmentsPerFile,
    this.chunkSizeBytes = defaultChunkSizeBytes,
    this.maxInitialSegmentsPerFile = defaultMaxInitialSegmentsPerFile,
    this.slowSegmentWindow = defaultSlowSegmentWindow,
    this.slowSegmentMinBytesPerSecond = defaultSlowSegmentMinBytesPerSecond,
    this.maxSlowSegmentReconnects = defaultMaxSlowSegmentReconnects,
    this.slowSegmentSplitMinBytes = defaultSlowSegmentSplitMinBytes,
    this.maxSlowReconnectsPerFile = defaultMaxSlowReconnectsPerFile,
  }) : _dio = dio ?? createDio(maxConnectionsPerHost: maxSegmentsPerFile);

  /// Builds the HTTP client used for segment downloads.
  ///
  /// A reconnect must not leave the cancelled request's keep-alive socket in
  /// the pool for long: with several parallel tasks that would silently
  /// multiply the number of connections seen by the server. The per-host cap
  /// also makes the configured segment count a hard upper bound instead of a
  /// scheduling hint, and the short idle timeout closes unused sockets quickly.
  static Dio createDio({required int maxConnectionsPerHost}) {
    return Dio()
      ..httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = HttpClient();
          client
            ..maxConnectionsPerHost = maxConnectionsPerHost
            ..idleTimeout = const Duration(seconds: 2);
          return client;
        },
      );
  }

  static const int defaultSegmentThresholdBytes = 8 * 1024 * 1024;
  static const int defaultMinSegmentBytes = 2 * 1024 * 1024;
  static const int defaultMaxSegmentsPerFile = 4;
  static const int defaultChunkSizeBytes = 8 * 1024 * 1024;
  static const int defaultMaxInitialSegmentsPerFile = 512;
  static const Duration defaultSlowSegmentWindow = Duration(seconds: 5);
  static const double defaultSlowSegmentMinBytesPerSecond = 32 * 1024;
  static const int defaultMaxSlowSegmentReconnects = 3;
  static const int defaultSlowSegmentSplitMinBytes = 512 * 1024;
  static const int defaultMaxSlowReconnectsPerFile = 8;

  final Dio _dio;
  final int maxAttempts;
  final Duration retryBaseDelay;
  final Duration retryMaxDelay;
  final int segmentThresholdBytes;
  final int minSegmentBytes;
  final int maxSegmentsPerFile;
  final int chunkSizeBytes;
  final int maxInitialSegmentsPerFile;
  final Duration slowSegmentWindow;
  final double slowSegmentMinBytesPerSecond;
  final int maxSlowSegmentReconnects;
  final int slowSegmentSplitMinBytes;
  final int maxSlowReconnectsPerFile;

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
    final metaPath = metaFilePath(filePath);
    await _deleteIfExists(File(metaPath));
    await _deleteIfExists(File('$metaPath.tmp'));
  }

  /// Bytes that are safely resumable for [filePath].
  ///
  /// Segmented downloads keep per-segment progress in the sidecar because a
  /// sparse part file can be nearly full-sized even when only a few bytes of
  /// each segment have arrived.
  static Future<int> downloadedBytes(String filePath) async {
    final meta = await _readMeta(File(metaFilePath(filePath)));
    if (meta != null && meta.isSegmented) {
      return meta.totalDownloaded;
    }
    final part = File(partFilePath(filePath));
    return await part.exists() ? await part.length() : 0;
  }

  Future<DownloadResult> download({
    required String url,
    required String filePath,
    required CancelToken cancelToken,
    Map<String, dynamic> headers = const {},
    int? expectedTotalBytes,
    void Function(int downloadedBytes, int? totalBytes)? onProgress,
    Future<String?> Function()? urlRefresher,
    Future<Map<String, dynamic>> Function(String newUrl)? headersRefresher,
    void Function(String newUrl)? onUrlChanged,
  }) async {
    final part = File(partFilePath(filePath));
    final metaFile = File(metaFilePath(filePath));

    final urlController = _DownloadUrlController(
      url: url,
      headers: headers,
      refresher: urlRefresher,
      headersRefresher: headersRefresher,
      onUrlChanged: onUrlChanged,
    );
    _PartMeta? meta = await _readMeta(metaFile);

    var existingSize = await part.exists() ? await part.length() : 0;
    if (meta != null && meta.isSegmented) {
      final valid = await _isValidSegmentedMeta(
        meta,
        part,
        expectedTotalBytes: expectedTotalBytes,
      );
      if (!valid) {
        await cleanup(filePath);
        existingSize = 0;
        meta = null;
      } else {
        final total = meta.totalBytes!;
        if (meta.allSegmentsComplete) {
          if (existingSize == total) {
            final resumedFrom = meta.totalDownloaded;
            await _finalize(part, filePath, metaFile);
            return DownloadResult(
              filePath: filePath,
              bytes: total,
              url: urlController.currentUrl,
              resumedFrom: resumedFrom,
            );
          }
          await cleanup(filePath);
          existingSize = 0;
          meta = null;
        } else {
          try {
            return await _runSegmented(
              filePath: filePath,
              part: part,
              metaFile: metaFile,
              meta: meta,
              cancelToken: cancelToken,
              onProgress: onProgress,
              urlController: urlController,
            );
          } on _RestartDownloadException {
            await cleanup(filePath);
            existingSize = 0;
            meta = null;
          }
        }
      }
    }

    if (existingSize > 0) {
      final stale =
          meta == null ||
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
              url: urlController.currentUrl,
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

    if (existingSize == 0 &&
        meta == null &&
        expectedTotalBytes != null &&
        expectedTotalBytes >= segmentThresholdBytes) {
      try {
        final segmented = await _trySegmentedFresh(
          filePath: filePath,
          part: part,
          metaFile: metaFile,
          expectedTotalBytes: expectedTotalBytes,
          cancelToken: cancelToken,
          onProgress: onProgress,
          urlController: urlController,
        );
        if (segmented != null) return segmented;
      } on _RestartDownloadException {
        await cleanup(filePath);
        existingSize = 0;
        meta = null;
      }
    }

    String? lastFailure;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (cancelToken.isCancelled) {
        throw const DownloadCancelledException();
      }

      final requestHeaders = <String, dynamic>{
        ...urlController.headers,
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
          urlController.currentUrl,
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
        final lastModified = respHeaders.value(HttpHeaders.lastModifiedHeader);
        final etagRaw = respHeaders.value(HttpHeaders.etagHeader);
        final etag =
            (etagRaw != null && etagRaw.isNotEmpty && !etagRaw.startsWith('W/'))
            ? etagRaw
            : null;

        if (status == 200) {
          final total =
              int.tryParse(respHeaders.value('content-length') ?? '') ??
              expectedTotalBytes;
          meta = _PartMeta(
            url: urlController.currentUrl,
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
            throw _RetryableDownloadException('下载中断 ($received/$total 字节)');
          }
          await _finalize(part, filePath, metaFile);
          return DownloadResult(
            filePath: filePath,
            bytes: received,
            url: urlController.currentUrl,
            resumedFrom: 0,
          );
        }

        if (status == 206) {
          final range = _parseContentRange(respHeaders.value('content-range'));
          if (range == null || range.start != existingSize) {
            await _discardResponse(response);
            await cleanup(filePath);
            existingSize = 0;
            meta = null;
            throw const _RetryableDownloadException('range 响应与本地进度不一致，重新下载');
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
            throw const _RetryableDownloadException('远端文件大小已变化，重新下载');
          }
          meta = _PartMeta(
            url: urlController.currentUrl,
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
            throw _RetryableDownloadException('续传中断 ($newSize/$total 字节)');
          }
          await _finalize(part, filePath, metaFile);
          return DownloadResult(
            filePath: filePath,
            bytes: newSize,
            url: urlController.currentUrl,
            resumedFrom: existingSize,
          );
        }

        if (status == 416) {
          final total = _parseUnsatisfiedRange(
            respHeaders.value('content-range'),
          );
          await _discardResponse(response);
          if (existingSize > 0 && total != null && existingSize == total) {
            await _finalize(part, filePath, metaFile);
            return DownloadResult(
              filePath: filePath,
              bytes: existingSize,
              url: urlController.currentUrl,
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
          final newUrl = await urlController.refresh(urlController.currentUrl);
          if (newUrl != null) {
            if (meta != null) {
              meta = meta.copyWithUrl(newUrl);
              await _writeMeta(metaFile, meta);
            }
            throw _RetryableDownloadException('HTTP $status，已刷新下载链接');
          }
          throw DownloadFailedException(
            'HTTP $status：下载链接不可用',
            statusCode: status,
          );
        }

        if (status == 408 || status == 429 || status >= 500) {
          final retryAfter = _parseRetryAfter(respHeaders.value('retry-after'));
          await _discardResponse(response);
          throw _RetryableDownloadException(
            'HTTP $status',
            retryAfter: retryAfter,
          );
        }

        await _discardResponse(response);
        throw DownloadFailedException('HTTP $status', statusCode: status);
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
        } catch (_) {
          // Resume offset is best-effort; the next attempt re-reads the part.
        }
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

  Future<bool> _isValidSegmentedMeta(
    _PartMeta meta,
    File part, {
    int? expectedTotalBytes,
  }) async {
    final total = meta.totalBytes;
    if (total == null || total <= 0 || meta.segments.isEmpty) return false;
    if (expectedTotalBytes != null &&
        expectedTotalBytes > 0 &&
        total != expectedTotalBytes) {
      return false;
    }
    if (!await part.exists()) return false;
    final partLength = await part.length();
    if (partLength > total) return false;
    var nextStart = 0;
    for (final segment in meta.segments) {
      if (segment.start != nextStart ||
          segment.end < segment.start ||
          segment.end >= total) {
        return false;
      }
      if (segment.downloaded < 0 || segment.downloaded > segment.length) {
        return false;
      }
      if (segment.isComplete && partLength < segment.end + 1) return false;
      nextStart = segment.end + 1;
    }
    return nextStart == total;
  }

  List<_Segment> _buildSegments(int total) {
    final maxSegments = math.max(1, maxSegmentsPerFile);
    final minBytes = math.max(1, minSegmentBytes);
    final chunkBytes = math.max(minBytes, chunkSizeBytes);
    final bySize = math.max(1, total ~/ minBytes);
    final byChunk = (total + chunkBytes - 1) ~/ chunkBytes;
    final target = math.max(maxSegments, byChunk);
    final maxInitial = math.max(maxSegments, maxInitialSegmentsPerFile);
    final count = math.min(
      total,
      math.min(bySize, math.min(maxInitial, target)),
    );
    final base = total ~/ count;
    final remainder = total % count;
    final segments = <_Segment>[];
    var start = 0;
    for (var i = 0; i < count; i++) {
      final length = base + (i < remainder ? 1 : 0);
      if (length <= 0) continue;
      segments.add(_Segment(start: start, end: start + length - 1));
      start += length;
    }
    return segments;
  }

  Future<DownloadResult?> _trySegmentedFresh({
    required String filePath,
    required File part,
    required File metaFile,
    required int expectedTotalBytes,
    required CancelToken cancelToken,
    required void Function(int downloadedBytes, int? totalBytes)? onProgress,
    required _DownloadUrlController urlController,
  }) async {
    String? lastFailure;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (cancelToken.isCancelled) {
        throw const DownloadCancelledException();
      }
      try {
        final requestHeaders = <String, dynamic>{
          ...urlController.headers,
          'Accept-Encoding': 'identity',
          'Range': 'bytes=0-0',
        };
        final response = await _dio.get<ResponseBody>(
          urlController.currentUrl,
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
        final lastModified = respHeaders.value(HttpHeaders.lastModifiedHeader);
        final etagRaw = respHeaders.value(HttpHeaders.etagHeader);
        final etag =
            (etagRaw != null && etagRaw.isNotEmpty && !etagRaw.startsWith('W/'))
            ? etagRaw
            : null;

        if (status == 206) {
          final range = _parseContentRange(respHeaders.value('content-range'));
          await _discardResponse(response);
          final total = range?.total;
          if (range == null ||
              range.start != 0 ||
              total == null ||
              total <= 0 ||
              total < segmentThresholdBytes) {
            return null;
          }
          final segments = _buildSegments(total);
          if (segments.length <= 1) return null;
          final meta = _PartMeta(
            url: urlController.currentUrl,
            totalBytes: total,
            lastModified: lastModified,
            etag: etag,
            segments: segments,
          );
          await _writeMeta(metaFile, meta);
          return await _runSegmented(
            filePath: filePath,
            part: part,
            metaFile: metaFile,
            meta: meta,
            cancelToken: cancelToken,
            onProgress: onProgress,
            urlController: urlController,
          );
        }

        if (status == 200 || status == 416) {
          await _discardResponse(response);
          return null;
        }

        if (status == 403 || status == 404 || status == 410) {
          await _discardResponse(response);
          final newUrl = await urlController.refresh(urlController.currentUrl);
          if (newUrl != null) {
            throw _RetryableDownloadException('HTTP $status，已刷新下载链接');
          }
          throw DownloadFailedException(
            'HTTP $status：下载链接不可用',
            statusCode: status,
          );
        }

        if (status == 408 || status == 429 || status >= 500) {
          final retryAfter = _parseRetryAfter(respHeaders.value('retry-after'));
          await _discardResponse(response);
          throw _RetryableDownloadException(
            'HTTP $status',
            retryAfter: retryAfter,
            sharedCooldown: status == 429 || status >= 500,
          );
        }

        await _discardResponse(response);
        throw DownloadFailedException('HTTP $status', statusCode: status);
      } on _RestartDownloadException {
        if (cancelToken.isCancelled) {
          throw const DownloadCancelledException();
        }
        rethrow;
      } on DownloadFailedException {
        if (cancelToken.isCancelled) {
          throw const DownloadCancelledException();
        }
        rethrow;
      } on FileSystemException {
        if (cancelToken.isCancelled) {
          throw const DownloadCancelledException();
        }
        rethrow;
      } catch (e) {
        if (e is DownloadCancelledException) rethrow;
        if (cancelToken.isCancelled) {
          throw const DownloadCancelledException();
        }
        final retryable = _asRetryable(e);
        if (retryable == null) {
          throw DownloadFailedException(e.toString());
        }
        lastFailure = retryable.message;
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

  Future<DownloadResult> _runSegmented({
    required String filePath,
    required File part,
    required File metaFile,
    required _PartMeta meta,
    required CancelToken cancelToken,
    required void Function(int downloadedBytes, int? totalBytes)? onProgress,
    required _DownloadUrlController urlController,
  }) async {
    final total = meta.totalBytes!;
    final segments = meta.segments;
    final resumedFrom = meta.totalDownloaded;
    final speedMonitor = _DownloadSpeedMonitor(
      floorBytesPerSecond: slowSegmentMinBytesPerSecond,
    );
    final fileSpeedWatch = Stopwatch()..start();
    var slowReconnectCount = 0;
    if (meta.allSegmentsComplete) {
      if (await part.exists() && await part.length() == total) {
        await _finalize(part, filePath, metaFile);
        return DownloadResult(
          filePath: filePath,
          bytes: total,
          url: urlController.currentUrl,
          resumedFrom: resumedFrom,
        );
      }
      throw const _RestartDownloadException('分片下载状态不一致');
    }

    final segmentTokens = <_Segment, CancelToken>{};
    CancelToken tokenFor(_Segment segment) {
      final existing = segmentTokens[segment];
      if (existing != null && !existing.isCancelled) return existing;
      final token = CancelToken();
      if (cancelToken.isCancelled) token.cancel('aborted');
      segmentTokens[segment] = token;
      return token;
    }

    void cancelAllSegments() {
      for (final token in segmentTokens.values) {
        if (!token.isCancelled) token.cancel('aborted');
      }
    }

    if (cancelToken.isCancelled) {
      throw const DownloadCancelledException();
    }
    cancelToken.whenCancel.then((_) => cancelAllSegments());

    final raf = await part.open(mode: FileMode.append);
    final metaLock = _AsyncMutex();
    final progressWatch = Stopwatch()..start();
    var lastProgressMs = -1000;
    var lastPersistMs = -1000;
    var totalReceived = resumedFrom;
    var pendingBuffered = 0;
    final gate = _RetryGate();
    final validator = meta.validator;
    Object? firstFailure;
    StackTrace? firstStack;
    final pendingSegments = Queue<_Segment>.from(
      segments.where((segment) => !segment.isComplete),
    );
    final maxTotalSegments = math.min(
      math.max(maxSegmentsPerFile, maxInitialSegmentsPerFile),
      math.max(segments.length * 2, maxSegmentsPerFile * 2),
    );
    var activeSegments = 0;
    Completer<void>? workAvailable;

    void notifyWorkers() {
      final waiter = workAvailable;
      workAvailable = null;
      if (waiter != null && !waiter.isCompleted) waiter.complete();
    }

    Future<_Segment?> takeSegment() async {
      while (true) {
        if (cancelToken.isCancelled || firstFailure != null) return null;
        if (pendingSegments.isNotEmpty) {
          final segment = pendingSegments.removeFirst();
          activeSegments++;
          return segment;
        }
        if (activeSegments == 0) return null;
        final waiter = workAvailable ??= Completer<void>();
        await waiter.future;
      }
    }

    void reportProgress({bool force = false}) {
      final nowMs = progressWatch.elapsedMilliseconds;
      if (force || nowMs - lastProgressMs >= 120) {
        lastProgressMs = nowMs;
        onProgress?.call(totalReceived + pendingBuffered, total);
      }
    }

    Future<void> persistMeta() {
      return metaLock.synchronized(() async {
        await _writeMeta(
          metaFile,
          _PartMeta(
            url: urlController.currentUrl,
            totalBytes: meta.totalBytes,
            lastModified: meta.lastModified,
            etag: meta.etag,
            segments: segments,
          ),
        );
      });
    }

    void recordFailure(Object error, StackTrace stackTrace) {
      if (firstFailure == null) {
        firstFailure = error;
        firstStack = stackTrace;
      }
      cancelAllSegments();
      notifyWorkers();
    }

    bool splitSegmentForReconnect(_Segment segment) {
      if (segments.length >= maxTotalSegments) return false;
      final remaining = segment.remaining;
      if (remaining < slowSegmentSplitMinBytes * 2) return false;
      final tailLength = remaining ~/ 2;
      if (tailLength <= 0) return false;
      final oldEnd = segment.end;
      final firstLength = remaining - tailLength;
      segment.end = segment.start + segment.downloaded + firstLength - 1;
      final tail = _Segment(start: segment.end + 1, end: oldEnd);
      final index = segments.indexOf(segment);
      if (index < 0) {
        segments.add(tail);
      } else {
        segments.insert(index + 1, tail);
      }
      pendingSegments.add(tail);
      notifyWorkers();
      return true;
    }

    Future<void> runSegment(_Segment segment) async {
      var token = tokenFor(segment);
      String? lastFailure;
      var attempt = 0;
      while (!segment.isComplete) {
        if (cancelToken.isCancelled) {
          throw const DownloadCancelledException();
        }
        token = tokenFor(segment);
        if (token.isCancelled) {
          throw const DownloadCancelledException();
        }
        var slowReconnectRequested = false;
        Timer? speedTimer;
        try {
          await _delayOrCancel(gate.remaining(), token);
          try {
            final requestHeaders = <String, dynamic>{
              ...urlController.headers,
              'Accept-Encoding': 'identity',
              'Range':
                  'bytes=${segment.start + segment.downloaded}-${segment.end}',
            };
            if (validator != null && validator.isNotEmpty) {
              requestHeaders['If-Range'] = validator;
            }
            final response = await _dio.get<ResponseBody>(
              urlController.currentUrl,
              options: Options(
                responseType: ResponseType.stream,
                headers: requestHeaders,
                validateStatus: (status) => status != null,
                sendTimeout: const Duration(seconds: 15),
                receiveTimeout: const Duration(seconds: 30),
              ),
              cancelToken: token,
            );
            final status = response.statusCode ?? 0;
            final respHeaders = response.headers;

            if (status == 206) {
              final range = _parseContentRange(
                respHeaders.value('content-range'),
              );
              if (range == null ||
                  range.start != segment.start + segment.downloaded ||
                  range.end == null ||
                  range.end! > segment.end) {
                await _discardResponse(response);
                throw const _RestartDownloadException('range 响应与本地进度不一致');
              }
              if (range.total != null && range.total != total) {
                await _discardResponse(response);
                throw const _RestartDownloadException('远端文件大小已变化');
              }
              final body = response.data;
              if (body == null) {
                throw const _RetryableDownloadException('响应为空');
              }
              const writeBufferBytes = 512 * 1024;
              final buffer = BytesBuilder(copy: false);
              var streamedBytes = 0;
              final speedWatch = Stopwatch()..start();
              var windowStartMs = 0;
              var windowStartStreamed = 0;
              if (slowSegmentWindow > Duration.zero) {
                final checkIntervalMs = math.max(
                  10,
                  math.min(1000, slowSegmentWindow.inMilliseconds ~/ 4),
                );
                speedTimer = Timer.periodic(
                  Duration(milliseconds: checkIntervalMs),
                  (_) {
                    if (slowReconnectRequested ||
                        segment.isComplete ||
                        cancelToken.isCancelled ||
                        token.isCancelled) {
                      return;
                    }
                    final totalDownloaded = segments.fold<int>(
                      0,
                      (sum, item) => sum + item.downloaded,
                    );
                    speedMonitor.observeTotal(
                      totalDownloaded - resumedFrom,
                      fileSpeedWatch.elapsedMilliseconds,
                    );
                    final elapsedMs = speedWatch.elapsedMilliseconds;
                    final windowMs = elapsedMs - windowStartMs;
                    if (windowMs < slowSegmentWindow.inMilliseconds) return;
                    final bytes = streamedBytes - windowStartStreamed;
                    final bytesPerSecond = bytes * 1000 / windowMs;
                    windowStartMs = elapsedMs;
                    windowStartStreamed = streamedBytes;
                    speedMonitor.update(segment, bytesPerSecond);
                    if (speedMonitor.isSlow(segment) &&
                        segment.slowReconnects < maxSlowSegmentReconnects &&
                        slowReconnectCount < maxSlowReconnectsPerFile) {
                      slowReconnectCount++;
                      slowReconnectRequested = true;
                      speedTimer?.cancel();
                      token.cancel('slow segment');
                    }
                  },
                );
              }
              Future<void> flushBuffer() async {
                if (buffer.isEmpty) return;
                final bytes = buffer.takeBytes();
                final writeOffset = segment.start + segment.downloaded;
                try {
                  // Buffered synchronous writes avoid thousands of async file
                  // worker operations while still only blocking the isolate
                  // for a short multi-hundred-KiB write.
                  raf.setPositionSync(writeOffset);
                  raf.writeFromSync(bytes);
                } catch (_) {
                  pendingBuffered -= bytes.length;
                  rethrow;
                }
                pendingBuffered -= bytes.length;
                segment.downloaded += bytes.length;
                totalReceived += bytes.length;
                reportProgress();
                final nowMs = progressWatch.elapsedMilliseconds;
                if (nowMs - lastPersistMs >= 1000) {
                  lastPersistMs = nowMs;
                  await persistMeta();
                }
              }

              try {
                await for (final chunk in body.stream) {
                  if (cancelToken.isCancelled || token.isCancelled) {
                    throw const DownloadCancelledException();
                  }
                  if (chunk.isEmpty) continue;
                  final remaining =
                      segment.length - segment.downloaded - buffer.length;
                  if (remaining <= 0) break;
                  final allowed = chunk.length <= remaining
                      ? chunk.length
                      : remaining;
                  if (allowed == chunk.length) {
                    buffer.add(chunk);
                  } else {
                    buffer.add(chunk.sublist(0, allowed));
                  }
                  pendingBuffered += allowed;
                  streamedBytes += allowed;
                  reportProgress();
                  if (buffer.length >= writeBufferBytes ||
                      segment.downloaded + buffer.length >= segment.length) {
                    await flushBuffer();
                  }
                  if (segment.isComplete) break;
                }
                await flushBuffer();
              } catch (_) {
                try {
                  await flushBuffer();
                } catch (_) {
                  // Flushing is best-effort here; rethrow the real failure.
                }
                rethrow;
              }
              if (!segment.isComplete) {
                throw _RetryableDownloadException(
                  '分片中断 (${segment.downloaded}/${segment.length} 字节)',
                );
              }
              await persistMeta();
              return;
            }

            if (status == 200) {
              await _discardResponse(response);
              throw const _RestartDownloadException('服务器不再支持 Range，改为单连接下载');
            }

            if (status == 416) {
              await _discardResponse(response);
              throw const _RestartDownloadException('HTTP 416，重新开始下载');
            }

            if (status == 403 || status == 404 || status == 410) {
              await _discardResponse(response);
              final newUrl = await urlController.refresh(
                urlController.currentUrl,
              );
              if (newUrl != null) {
                throw _RetryableDownloadException('HTTP $status，已刷新下载链接');
              }
              throw DownloadFailedException(
                'HTTP $status：下载链接不可用',
                statusCode: status,
              );
            }

            if (status == 408 || status == 429 || status >= 500) {
              final retryAfter = _parseRetryAfter(
                respHeaders.value('retry-after'),
              );
              await _discardResponse(response);
              throw _RetryableDownloadException(
                'HTTP $status',
                retryAfter: retryAfter,
                sharedCooldown: status == 429 || status >= 500,
              );
            }

            await _discardResponse(response);
            throw DownloadFailedException('HTTP $status', statusCode: status);
          } finally {
            speedTimer?.cancel();
            speedMonitor.remove(segment);
          }
        } catch (e) {
          if (slowReconnectRequested && !cancelToken.isCancelled) {
            segment.slowReconnects++;
            splitSegmentForReconnect(segment);
            await persistMeta();
            final nextToken = CancelToken();
            segmentTokens[segment] = nextToken;
            token = nextToken;
            await _delayOrCancel(const Duration(milliseconds: 150), token);
            continue;
          }
          if (e is DownloadCancelledException) rethrow;
          if (cancelToken.isCancelled) {
            throw const DownloadCancelledException();
          }
          if (token.isCancelled) {
            throw const DownloadCancelledException();
          }
          if (e is DownloadFailedException ||
              e is FileSystemException ||
              e is _RestartDownloadException) {
            if (e is FileSystemException || e is _RestartDownloadException) {
              await persistMeta();
            }
            rethrow;
          }
          final retryable = _asRetryable(e);
          if (retryable == null) {
            throw DownloadFailedException(e.toString());
          }
          lastFailure = retryable.message;
          await persistMeta();
          if (attempt >= maxAttempts - 1) {
            throw DownloadFailedException(retryable.message);
          }
          final delay = _computeDelay(attempt, retryable.retryAfter);
          attempt++;
          if (retryable.sharedCooldown) gate.extend(delay);
          final wait = gate.remaining() > delay ? gate.remaining() : delay;
          await _delayOrCancel(wait, token);
        }
      }
      throw DownloadFailedException(lastFailure ?? '分片下载失败');
    }

    Future<void> worker() async {
      while (true) {
        final segment = await takeSegment();
        if (segment == null) return;
        try {
          await runSegment(segment);
        } on DownloadCancelledException catch (e, stackTrace) {
          if (cancelToken.isCancelled) {
            recordFailure(e, stackTrace);
          }
        } catch (e, stackTrace) {
          recordFailure(e, stackTrace);
        } finally {
          activeSegments--;
          notifyWorkers();
        }
      }
    }

    final workerCount = math.min(
      math.max(1, maxSegmentsPerFile),
      math.max(1, segments.length),
    );
    final tasks = <Future<void>>[
      for (var i = 0; i < workerCount; i++) worker(),
    ];
    try {
      await Future.wait(tasks);
      await raf.flush();
    } finally {
      await raf.close();
    }

    if (firstFailure != null || cancelToken.isCancelled) {
      await persistMeta();
    }
    if (cancelToken.isCancelled) {
      throw const DownloadCancelledException();
    }
    if (firstFailure != null) {
      Error.throwWithStackTrace(
        firstFailure!,
        firstStack ?? StackTrace.current,
      );
    }
    if (!segments.every((segment) => segment.isComplete)) {
      await persistMeta();
      throw const DownloadFailedException('分片下载不完整');
    }
    if (await part.length() != total) {
      throw const _RestartDownloadException('分片文件大小不一致');
    }
    reportProgress(force: true);
    await _finalize(part, filePath, metaFile);
    return DownloadResult(
      filePath: filePath,
      bytes: total,
      url: urlController.currentUrl,
      resumedFrom: resumedFrom,
    );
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
    final sink = await part.open(
      mode: append ? FileMode.append : FileMode.write,
    );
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
    } catch (_) {
      // The response is already complete; discarding the body is best-effort.
    }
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
    } catch (_) {
      // Best-effort removal of the sidecar after finalizing the file.
    }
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
    final tmp = File('${file.path}.tmp');
    try {
      final parent = file.parent;
      if (!await parent.exists()) await parent.create(recursive: true);
      await tmp.writeAsString(jsonEncode(meta.toJson()), flush: true);
      await tmp.rename(file.path);
    } catch (_) {
      await _deleteIfExists(tmp);
    }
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
