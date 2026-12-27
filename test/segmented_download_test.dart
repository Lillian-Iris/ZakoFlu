import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/resumable_downloader.dart';
import 'package:path/path.dart' as p;

Uint8List _makeData(int length, {int seed = 1}) {
  return Uint8List.fromList(
    List<int>.generate(length, (i) => (i * 31 + seed) & 0xFF),
  );
}

ResumableDownloader _newDownloader({int maxSegmentsPerFile = 4}) {
  return ResumableDownloader(
    maxAttempts: 4,
    retryBaseDelay: const Duration(milliseconds: 5),
    retryMaxDelay: const Duration(milliseconds: 50),
    segmentThresholdBytes: 64 * 1024,
    minSegmentBytes: 16 * 1024,
    maxSegmentsPerFile: maxSegmentsPerFile,
  );
}

({int start, int end})? _parseRange(String? header, int total) {
  if (header == null) return null;
  final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(header);
  if (match == null) return null;
  final start = int.parse(match.group(1)!);
  final end = match.group(2)!.isEmpty
      ? total - 1
      : math.min(int.parse(match.group(2)!), total - 1);
  if (start < 0 || start > end || start >= total) return null;
  return (start: start, end: end);
}

Future<void> _sendRange(
  HttpRequest req,
  Uint8List data,
  ({int start, int end}) range,
) async {
  req.response.statusCode = 206;
  req.response.headers.set(
    'content-range',
    'bytes ${range.start}-${range.end}/${data.length}',
  );
  req.response.headers.set('content-length', range.end - range.start + 1);
  req.response.add(data.sublist(range.start, range.end + 1));
  await req.response.close();
}

void main() {
  late Directory tmp;
  late String filePath;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('segmented-download-');
    filePath = p.join(tmp.path, 'track.bin');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('large fresh download splits into parallel range segments', () async {
    final data = _makeData(256 * 1024);
    final ranges = <String?>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      final rangeHeader = req.headers.value('range');
      ranges.add(rangeHeader);
      final range = _parseRange(rangeHeader, data.length);
      if (range != null) {
        await _sendRange(req, data, range);
        return;
      }
      req.response.statusCode = 200;
      req.response.headers.set('content-length', data.length);
      req.response.add(data);
      await req.response.close();
    });

    final progress = <int>[];
    final result = await _newDownloader().download(
      url: 'http://127.0.0.1:${server.port}/track.bin',
      filePath: filePath,
      cancelToken: CancelToken(),
      expectedTotalBytes: data.length,
      onProgress: (downloaded, _) => progress.add(downloaded),
    );

    expect(result.bytes, data.length);
    expect(result.resumedFrom, 0);
    expect(await File(filePath).readAsBytes(), data);
    expect(
      await File(ResumableDownloader.partFilePath(filePath)).exists(),
      isFalse,
    );
    expect(
      await File(ResumableDownloader.metaFilePath(filePath)).exists(),
      isFalse,
    );
    expect(ranges.toSet(), {
      'bytes=0-0',
      'bytes=0-65535',
      'bytes=65536-131071',
      'bytes=131072-196607',
      'bytes=196608-262143',
    });
    expect(progress, isNotEmpty);
    expect(progress.last, data.length);
  });

  test('resumes a segmented sidecar from per-segment progress', () async {
    final data = _makeData(128 * 1024, seed: 7);
    final ranges = <String?>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      final rangeHeader = req.headers.value('range');
      ranges.add(rangeHeader);
      final range = _parseRange(rangeHeader, data.length);
      if (range != null) {
        await _sendRange(req, data, range);
        return;
      }
      req.response.statusCode = 200;
      req.response.headers.set('content-length', data.length);
      req.response.add(data);
      await req.response.close();
    });

    final url = 'http://127.0.0.1:${server.port}/track.bin';
    const segmentLength = 32 * 1024;
    final part = File(ResumableDownloader.partFilePath(filePath));
    final raf = await part.open(mode: FileMode.append);
    await raf.setPosition(0);
    await raf.writeFrom(data.sublist(0, segmentLength));
    await raf.setPosition(segmentLength);
    await raf.writeFrom(data.sublist(segmentLength, segmentLength + 8192));
    await raf.setPosition(3 * segmentLength);
    await raf.writeFrom(data.sublist(3 * segmentLength));
    await raf.close();

    final meta = File(ResumableDownloader.metaFilePath(filePath));
    await meta.writeAsString(
      jsonEncode({
        'version': 2,
        'url': url,
        'totalBytes': data.length,
        'segments': [
          {'start': 0, 'end': segmentLength - 1, 'downloaded': segmentLength},
          {
            'start': segmentLength,
            'end': 2 * segmentLength - 1,
            'downloaded': 8192,
          },
          {
            'start': 2 * segmentLength,
            'end': 3 * segmentLength - 1,
            'downloaded': 0,
          },
          {
            'start': 3 * segmentLength,
            'end': 4 * segmentLength - 1,
            'downloaded': segmentLength,
          },
        ],
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
      }),
    );

    expect(
      await ResumableDownloader.downloadedBytes(filePath),
      2 * segmentLength + 8192,
    );

    final result = await _newDownloader().download(
      url: url,
      filePath: filePath,
      cancelToken: CancelToken(),
      expectedTotalBytes: data.length,
    );

    expect(result.bytes, data.length);
    expect(result.resumedFrom, 2 * segmentLength + 8192);
    expect(await File(filePath).readAsBytes(), data);
    expect(ranges.toSet(), {
      'bytes=${segmentLength + 8192}-${2 * segmentLength - 1}',
      'bytes=${2 * segmentLength}-${3 * segmentLength - 1}',
    });
    expect(
      await File(ResumableDownloader.partFilePath(filePath)).exists(),
      isFalse,
    );
    expect(
      await File(ResumableDownloader.metaFilePath(filePath)).exists(),
      isFalse,
    );
  });

  test('segment worker limit caps parallel requests', () async {
    final data = _makeData(256 * 1024);
    var active = 0;
    var maxActive = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      active++;
      if (active > maxActive) maxActive = active;
      try {
        final range = _parseRange(req.headers.value('range'), data.length);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        if (range != null) {
          await _sendRange(req, data, range);
        } else {
          req.response.statusCode = 200;
          req.response.headers.set('content-length', data.length);
          req.response.add(data);
          await req.response.close();
        }
      } finally {
        active--;
      }
    });

    final result = await _newDownloader(maxSegmentsPerFile: 2).download(
      url: 'http://127.0.0.1:${server.port}/track.bin',
      filePath: filePath,
      cancelToken: CancelToken(),
      expectedTotalBytes: data.length,
    );

    expect(result.bytes, data.length);
    expect(await File(filePath).readAsBytes(), data);
    expect(maxActive, lessThanOrEqualTo(2));
    expect(maxActive, greaterThan(1));
  });

  test(
    'segmented download shares a single URL refresh across segments',
    () async {
      final data = _makeData(128 * 1024, seed: 11);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final rangeHeader = req.headers.value('range');
        final range = _parseRange(rangeHeader, data.length);
        if (req.uri.path == '/old') {
          if (rangeHeader == 'bytes=0-0' && range != null) {
            await _sendRange(req, data, range);
          } else {
            req.response.statusCode = 403;
            await req.response.close();
          }
          return;
        }
        if (range != null) {
          await _sendRange(req, data, range);
          return;
        }
        req.response.statusCode = 200;
        req.response.headers.set('content-length', data.length);
        req.response.add(data);
        await req.response.close();
      });

      final oldUrl = 'http://127.0.0.1:${server.port}/old';
      final newUrl = 'http://127.0.0.1:${server.port}/new';
      var refreshCalls = 0;
      String? changedTo;
      final result = await _newDownloader().download(
        url: oldUrl,
        filePath: filePath,
        cancelToken: CancelToken(),
        expectedTotalBytes: data.length,
        urlRefresher: () async {
          refreshCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 30));
          return newUrl;
        },
        onUrlChanged: (url) => changedTo = url,
      );

      expect(refreshCalls, 1);
      expect(changedTo, newUrl);
      expect(result.url, newUrl);
      expect(result.bytes, data.length);
      expect(await File(filePath).readAsBytes(), data);
    },
  );

  test('refreshed URL also refreshes request headers', () async {
    final data = _makeData(32 * 1024, seed: 19);
    final cookies = <String, String?>{};
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      cookies[req.uri.path] = req.headers.value('cookie');
      if (req.uri.path == '/old') {
        req.response.statusCode = 403;
        await req.response.close();
        return;
      }
      req.response.statusCode = 200;
      req.response.headers.set('content-length', data.length);
      req.response.add(data);
      await req.response.close();
    });

    final oldUrl = 'http://127.0.0.1:${server.port}/old';
    final newUrl = 'http://127.0.0.1:${server.port}/new';
    final result = await _newDownloader().download(
      url: oldUrl,
      filePath: filePath,
      cancelToken: CancelToken(),
      headers: const {'Cookie': 'old'},
      expectedTotalBytes: data.length,
      urlRefresher: () async => newUrl,
      headersRefresher: (newUrl) async => const {'Cookie': 'new'},
    );

    expect(cookies['/old'], 'old');
    expect(cookies['/new'], 'new');
    expect(result.url, newUrl);
    expect(await File(filePath).readAsBytes(), data);
  });

  test('falls back to single stream when server ignores Range', () async {
    final data = _makeData(64 * 1024, seed: 13);
    final ranges = <String?>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      ranges.add(req.headers.value('range'));
      req.response.statusCode = 200;
      req.response.headers.set('content-length', data.length);
      req.response.add(data);
      await req.response.close();
    });

    final result = await _newDownloader().download(
      url: 'http://127.0.0.1:${server.port}/track.bin',
      filePath: filePath,
      cancelToken: CancelToken(),
      expectedTotalBytes: data.length,
    );

    expect(ranges, ['bytes=0-0', null]);
    expect(result.bytes, data.length);
    expect(await File(filePath).readAsBytes(), data);
  });

  test('truncated segment retries from its own byte offset', () async {
    final data = _makeData(128 * 1024, seed: 17);
    final ranges = <String?>[];
    var truncated = false;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      final rangeHeader = req.headers.value('range');
      ranges.add(rangeHeader);
      final range = _parseRange(rangeHeader, data.length);
      if (range == null) {
        req.response.statusCode = 200;
        req.response.headers.set('content-length', data.length);
        req.response.add(data);
        await req.response.close();
        return;
      }
      if (range.start == 0 && range.end == 32 * 1024 - 1 && !truncated) {
        truncated = true;
        final socket = await req.response.detachSocket(writeHeaders: false);
        socket.write(
          'HTTP/1.1 206 Partial Content\r\n'
          'Content-Range: bytes 0-${32 * 1024 - 1}/${data.length}\r\n'
          'Content-Length: ${32 * 1024}\r\n'
          'Connection: close\r\n\r\n',
        );
        socket.add(data.sublist(0, 16 * 1024));
        await socket.flush();
        socket.destroy();
        return;
      }
      await _sendRange(req, data, range);
    });

    final result = await _newDownloader().download(
      url: 'http://127.0.0.1:${server.port}/track.bin',
      filePath: filePath,
      cancelToken: CancelToken(),
      expectedTotalBytes: data.length,
    );

    expect(result.bytes, data.length);
    expect(await File(filePath).readAsBytes(), data);
    expect(ranges, contains('bytes=${16 * 1024}-${32 * 1024 - 1}'));
    expect(
      await File(ResumableDownloader.metaFilePath(filePath)).exists(),
      isFalse,
    );
  });

  test('a failed refreshed URL does not refresh again', () async {
    final data = _makeData(128 * 1024, seed: 19);
    var refreshCalls = 0;
    var requests = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      requests++;
      req.response.statusCode = 403;
      await req.response.close();
    });

    await expectLater(
      _newDownloader().download(
        url: 'http://127.0.0.1:${server.port}/old',
        filePath: filePath,
        cancelToken: CancelToken(),
        expectedTotalBytes: data.length,
        urlRefresher: () async {
          refreshCalls++;
          return 'http://127.0.0.1:${server.port}/new';
        },
      ),
      throwsA(
        isA<DownloadFailedException>().having(
          (e) => e.statusCode,
          'statusCode',
          403,
        ),
      ),
    );

    expect(refreshCalls, 1);
    expect(requests, 2);
  });

  test('cancelling a segmented download keeps progress and resumes', () async {
    final data = _makeData(512 * 1024, seed: 23);
    var fast = false;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      final rangeHeader = req.headers.value('range');
      final range = _parseRange(rangeHeader, data.length);
      if (range == null) {
        req.response.statusCode = 200;
        req.response.headers.set('content-length', data.length);
        req.response.add(data);
        await req.response.close();
        return;
      }
      if (fast || rangeHeader == 'bytes=0-0') {
        await _sendRange(req, data, range);
        return;
      }
      req.response.statusCode = 206;
      req.response.headers.set(
        'content-range',
        'bytes ${range.start}-${range.end}/${data.length}',
      );
      req.response.headers.set('content-length', range.end - range.start + 1);
      for (var offset = range.start; offset <= range.end; offset += 8192) {
        final end = math.min(offset + 8192, range.end + 1);
        req.response.add(data.sublist(offset, end));
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      await req.response.close();
    });

    final url = 'http://127.0.0.1:${server.port}/track.bin';
    final token = CancelToken();
    await expectLater(
      _newDownloader().download(
        url: url,
        filePath: filePath,
        cancelToken: token,
        expectedTotalBytes: data.length,
        onProgress: (downloaded, _) {
          if (downloaded >= 32 * 1024) token.cancel('test');
        },
      ),
      throwsA(isA<DownloadCancelledException>()),
    );

    final part = File(ResumableDownloader.partFilePath(filePath));
    final meta = File(ResumableDownloader.metaFilePath(filePath));
    expect(await part.exists(), isTrue);
    expect(await meta.exists(), isTrue);
    final saved = await ResumableDownloader.downloadedBytes(filePath);
    expect(saved, greaterThan(0));
    expect(saved, lessThan(data.length));

    fast = true;
    final result = await _newDownloader().download(
      url: url,
      filePath: filePath,
      cancelToken: CancelToken(),
      expectedTotalBytes: data.length,
    );
    expect(result.resumedFrom, saved);
    expect(result.bytes, data.length);
    expect(await File(filePath).readAsBytes(), data);
    expect(await part.exists(), isFalse);
    expect(await meta.exists(), isFalse);
  });
}
