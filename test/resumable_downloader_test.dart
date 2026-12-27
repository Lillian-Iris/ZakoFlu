import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/resumable_downloader.dart';
import 'package:path/path.dart' as p;

const _lastModified = 'Fri, 18 Dec 2026 18:53:35 GMT';
const oldDateForTest = 'Thu, 01 Jan 2026 00:00:00 GMT';

Uint8List _makeData(int length, {int seed = 1}) {
  return Uint8List.fromList(
    List<int>.generate(length, (i) => (i * 31 + seed) & 0xFF),
  );
}

ResumableDownloader _newDownloader() => ResumableDownloader(
  maxAttempts: 4,
  retryBaseDelay: const Duration(milliseconds: 5),
  retryMaxDelay: const Duration(milliseconds: 50),
);

Future<void> _writePartMeta(
  String filePath, {
  required String url,
  required int? totalBytes,
  String? lastModified,
}) async {
  final part = File(ResumableDownloader.partFilePath(filePath));
  final meta = File(ResumableDownloader.metaFilePath(filePath));
  await part.writeAsBytes(const []);
  await meta.writeAsString(
    jsonEncode({
      'version': 1,
      'url': url,
      'totalBytes': totalBytes,
      'lastModified': lastModified,
    }),
  );
}

void main() {
  late Directory tmp;
  late String filePath;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('resume-download-');
    filePath = p.join(tmp.path, 'track.wav');
  });

  tearDown(() async {
    if (await tmp.exists()) {
      await tmp.delete(recursive: true);
    }
  });

  test('downloads full file and cleans part/meta', () async {
    final data = _makeData(128 * 1024);
    final ranges = <String?>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      ranges.add(req.headers.value('range'));
      req.response.statusCode = 200;
      req.response.headers.set('last-modified', _lastModified);
      req.response.headers.set('content-length', data.length);
      req.response.add(data);
      await req.response.close();
    });

    final progress = <int>[];
    final url = 'http://127.0.0.1:${server.port}/a';
    final result = await _newDownloader().download(
      url: url,
      filePath: filePath,
      cancelToken: CancelToken(),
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
    expect(ranges, [null]);
    expect(progress, isNotEmpty);
    expect(progress.last, data.length);
  });

  test(
    'resumes from existing part with Range only (206) and no If-Range for Last-Modified',
    () async {
      final data = _makeData(150 * 1024);
      const resumeAt = 60 * 1024;
      const url = 'http://127.0.0.1:0/a';

      await _writePartMeta(
        filePath,
        url: url,
        totalBytes: data.length,
        lastModified: _lastModified,
      );
      await File(
        ResumableDownloader.partFilePath(filePath),
      ).writeAsBytes(data.sublist(0, resumeAt), flush: true);

      final seen = <Map<String, String?>>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        seen.add({
          'range': req.headers.value('range'),
          'if-range': req.headers.value('if-range'),
        });
        req.response.statusCode = 206;
        req.response.headers.set('last-modified', _lastModified);
        req.response.headers.set(
          'content-range',
          'bytes $resumeAt-${data.length - 1}/${data.length}',
        );
        req.response.headers.set('content-length', data.length - resumeAt);
        req.response.add(data.sublist(resumeAt));
        await req.response.close();
      });

      final realUrl = url.replaceFirst(
        '127.0.0.1:0',
        '127.0.0.1:${server.port}',
      );
      // Rewrite meta url to the real server URL
      await _writePartMeta(
        filePath,
        url: realUrl,
        totalBytes: data.length,
        lastModified: _lastModified,
      );
      await File(
        ResumableDownloader.partFilePath(filePath),
      ).writeAsBytes(data.sublist(0, resumeAt), flush: true);

      final result = await _newDownloader().download(
        url: realUrl,
        filePath: filePath,
        cancelToken: CancelToken(),
      );

      expect(result.bytes, data.length);
      expect(result.resumedFrom, resumeAt);
      expect(await File(filePath).readAsBytes(), data);
      expect(seen.length, 1);
      expect(seen.single['range'], 'bytes=$resumeAt-');
      // Last-Modified is not used as If-Range: Cloudflare 206 omits it and
      // edge PoPs disagree, answering 200 full when If-Range is sent.
      expect(seen.single['if-range'], isNull);
    },
  );

  test('truncated response is retried and resumed with Range', () async {
    final data = _makeData(120 * 1024);
    var requestCount = 0;
    final ranges = <String?>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      requestCount++;
      ranges.add(req.headers.value('range'));
      if (requestCount == 1) {
        // Write a partial response on the raw socket and close early to
        // simulate the CDN dropping the connection mid-body.
        final socket = await req.response.detachSocket(writeHeaders: false);
        socket.write(
          'HTTP/1.1 200 OK\r\n'
          'Content-Length: ${data.length}\r\n'
          'Last-Modified: $_lastModified\r\n'
          'Connection: close\r\n\r\n',
        );
        socket.add(data.sublist(0, 50 * 1024));
        await socket.flush();
        socket.destroy();
        return;
      }
      final range = req.headers.value('range') ?? 'bytes=0-';
      final start = int.parse(
        RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!,
      );
      req.response.statusCode = 206;
      req.response.headers.set('last-modified', _lastModified);
      req.response.headers.set(
        'content-range',
        'bytes $start-${data.length - 1}/${data.length}',
      );
      req.response.headers.set('content-length', data.length - start);
      req.response.add(data.sublist(start));
      await req.response.close();
    });

    final url = 'http://127.0.0.1:${server.port}/a';
    final result = await _newDownloader().download(
      url: url,
      filePath: filePath,
      cancelToken: CancelToken(),
      expectedTotalBytes: data.length,
    );

    expect(requestCount, 2);
    expect(ranges[0], isNull);
    expect(ranges[1], 'bytes=${50 * 1024}-');
    expect(result.resumedFrom, 50 * 1024);
    expect(await File(filePath).readAsBytes(), data);
  });

  test(
    '200 response when server ignores Range restarts and overwrites part',
    () async {
      final oldData = _makeData(100 * 1024, seed: 7);
      final newData = _makeData(120 * 1024, seed: 99);
      const oldDate = 'Thu, 01 Jan 2026 00:00:00 GMT';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        expect(req.headers.value('range'), isNotNull);
        req.response.statusCode = 200;
        req.response.headers.set('last-modified', _lastModified);
        req.response.headers.set('content-length', newData.length);
        req.response.add(newData);
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/a';
      // Partial download from an older revision of the file.
      await _writePartMeta(
        filePath,
        url: url,
        totalBytes: oldData.length,
        lastModified: oldDate,
      );
      await File(
        ResumableDownloader.partFilePath(filePath),
      ).writeAsBytes(oldData.sublist(0, 40 * 1024), flush: true);

      final result = await _newDownloader().download(
        url: url,
        filePath: filePath,
        cancelToken: CancelToken(),
      );

      expect(result.resumedFrom, 0);
      expect(result.bytes, newData.length);
      expect(await File(filePath).readAsBytes(), newData);
    },
  );

  test('strong ETag in sidecar is sent as If-Range', () async {
    final data = _makeData(48 * 1024);
    const resumeAt = 16 * 1024;
    String? seenIfRange;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      seenIfRange = req.headers.value('if-range');
      req.response.statusCode = 206;
      req.response.headers.set(
        'content-range',
        'bytes $resumeAt-${data.length - 1}/${data.length}',
      );
      req.response.headers.set('content-length', data.length - resumeAt);
      req.response.add(data.sublist(resumeAt));
      await req.response.close();
    });

    final url = 'http://127.0.0.1:${server.port}/a';
    await File(
      ResumableDownloader.partFilePath(filePath),
    ).writeAsBytes(data.sublist(0, resumeAt), flush: true);
    await File(ResumableDownloader.metaFilePath(filePath)).writeAsString(
      jsonEncode({
        'version': 1,
        'url': url,
        'totalBytes': data.length,
        'lastModified': oldDateForTest,
        'etag': '"strong-etag"',
      }),
    );

    final result = await _newDownloader().download(
      url: url,
      filePath: filePath,
      cancelToken: CancelToken(),
    );

    expect(seenIfRange, '"strong-etag"');
    expect(result.resumedFrom, resumeAt);
    expect(await File(filePath).readAsBytes(), data);
  });

  test('retries 503 responses with backoff then succeeds', () async {
    final data = _makeData(32 * 1024);
    var count = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      count++;
      if (count <= 2) {
        req.response.statusCode = 503;
        req.response.headers.set('retry-after', '0');
        await req.response.close();
        return;
      }
      req.response.statusCode = 200;
      req.response.headers.set('content-length', data.length);
      req.response.add(data);
      await req.response.close();
    });

    final url = 'http://127.0.0.1:${server.port}/a';
    final result = await _newDownloader().download(
      url: url,
      filePath: filePath,
      cancelToken: CancelToken(),
    );

    expect(count, 3);
    expect(result.bytes, data.length);
    expect(await File(filePath).readAsBytes(), data);
  });

  test('refreshes URL once on 403 and retries with the new link', () async {
    final data = _makeData(48 * 1024);
    final paths = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      paths.add(req.uri.path);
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
    String? changedTo;
    final result = await _newDownloader().download(
      url: oldUrl,
      filePath: filePath,
      cancelToken: CancelToken(),
      urlRefresher: () async => newUrl,
      onUrlChanged: (url) => changedTo = url,
    );

    expect(paths, ['/old', '/new']);
    expect(changedTo, newUrl);
    expect(result.url, newUrl);
    expect(await File(filePath).readAsBytes(), data);
  });

  test('404 without a refreshed URL fails without retrying', () async {
    var count = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      count++;
      req.response.statusCode = 404;
      await req.response.close();
    });

    await expectLater(
      _newDownloader().download(
        url: 'http://127.0.0.1:${server.port}/missing',
        filePath: filePath,
        cancelToken: CancelToken(),
      ),
      throwsA(
        isA<DownloadFailedException>().having(
          (e) => e.statusCode,
          'status',
          404,
        ),
      ),
    );
    expect(count, 1);
  });

  test('416 with oversized stale part restarts and downloads fresh', () async {
    final data = _makeData(24 * 1024);
    final ranges = <String?>[];
    var count = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      count++;
      ranges.add(req.headers.value('range'));
      if (count == 1) {
        req.response.statusCode = 416;
        req.response.headers.set('content-range', 'bytes */${data.length}');
        await req.response.close();
        return;
      }
      req.response.statusCode = 200;
      req.response.headers.set('content-length', data.length);
      req.response.add(data);
      await req.response.close();
    });

    final url = 'http://127.0.0.1:${server.port}/a';
    await _writePartMeta(filePath, url: url, totalBytes: null);
    await File(
      ResumableDownloader.partFilePath(filePath),
    ).writeAsBytes(_makeData(40 * 1024, seed: 5), flush: true);

    final result = await _newDownloader().download(
      url: url,
      filePath: filePath,
      cancelToken: CancelToken(),
    );

    expect(ranges, ['bytes=${40 * 1024}-', null]);
    expect(result.bytes, data.length);
    expect(await File(filePath).readAsBytes(), data);
  });

  test('cancellation keeps part/meta and a later call resumes', () async {
    final data = _makeData(256 * 1024);
    var fast = false;
    final ranges = <String?>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      ranges.add(req.headers.value('range'));
      final range = req.headers.value('range');
      if (range != null) {
        final start = int.parse(
          RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!,
        );
        req.response.statusCode = 206;
        req.response.headers.set('last-modified', _lastModified);
        req.response.headers.set(
          'content-range',
          'bytes $start-${data.length - 1}/${data.length}',
        );
        req.response.headers.set('content-length', data.length - start);
        req.response.add(data.sublist(start));
        await req.response.close();
        return;
      }
      req.response.statusCode = 200;
      req.response.headers.set('last-modified', _lastModified);
      req.response.headers.set('content-length', data.length);
      if (fast) {
        req.response.add(data);
        await req.response.close();
        return;
      }
      // Slow stream so the client can cancel mid-transfer.
      for (var offset = 0; offset < data.length; offset += 16 * 1024) {
        final end = (offset + 16 * 1024).clamp(0, data.length);
        req.response.add(data.sublist(offset, end));
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await req.response.close();
    });

    final url = 'http://127.0.0.1:${server.port}/a';
    final token = CancelToken();
    await expectLater(
      _newDownloader().download(
        url: url,
        filePath: filePath,
        cancelToken: token,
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
    final savedSize = await part.length();
    expect(savedSize, greaterThan(0));
    expect(savedSize, lessThan(data.length));

    fast = true;
    final result = await _newDownloader().download(
      url: url,
      filePath: filePath,
      cancelToken: CancelToken(),
    );
    expect(ranges.last, 'bytes=$savedSize-');
    expect(result.resumedFrom, savedSize);
    expect(await File(filePath).readAsBytes(), data);
    expect(await meta.exists(), isFalse);
  });

  test('part without sidecar is discarded instead of appended', () async {
    final data = _makeData(40 * 1024);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final ranges = <String?>[];
    server.listen((req) async {
      ranges.add(req.headers.value('range'));
      req.response.statusCode = 200;
      req.response.headers.set('content-length', data.length);
      req.response.add(data);
      await req.response.close();
    });

    await File(
      ResumableDownloader.partFilePath(filePath),
    ).writeAsBytes(_makeData(10 * 1024, seed: 3), flush: true);

    final result = await _newDownloader().download(
      url: 'http://127.0.0.1:${server.port}/a',
      filePath: filePath,
      cancelToken: CancelToken(),
    );

    expect(ranges, [null]);
    expect(result.resumedFrom, 0);
    expect(await File(filePath).readAsBytes(), data);
  });
}
