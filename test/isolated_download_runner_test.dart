import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/isolated_download_runner.dart';
import 'package:kikoeru_flutter/src/services/resumable_downloader.dart';

Uint8List _makeData(int length, {int seed = 1}) {
  return Uint8List.fromList(
    List<int>.generate(length, (i) => (i * 31 + seed) & 0xFF),
  );
}

void main() {
  test('cancelling immediately after starting stops the worker', () async {
    final tmp = await Directory.systemTemp.createTemp('isolate-cancel-');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final filePath = '${tmp.path}/track.bin';
    final data = _makeData(64 * 1024);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      try {
        req.response.statusCode = 200;
        req.response.headers.set('content-length', data.length);
        for (var offset = 0; offset < data.length; offset += 1024) {
          req.response.add(data.sublist(offset, offset + 1024));
          await req.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        await req.response.close();
      } catch (_) {}
    });

    final token = CancelToken();
    final future = runIsolatedDownload(
      url: 'http://127.0.0.1:${server.port}/track.bin',
      filePath: filePath,
      cancelToken: token,
      headers: const {},
      expectedTotalBytes: data.length,
      onProgress: (_, __) {},
      urlRefresher: () async => null,
      onUrlChanged: (_) {},
    );
    token.cancel('test');
    await expectLater(
      future.timeout(const Duration(seconds: 5)),
      throwsA(isA<DownloadCancelledException>()),
    );
    expect(await File(filePath).exists(), isFalse);
    expect(
      await File(ResumableDownloader.partFilePath(filePath)).exists(),
      isFalse,
    );
  });

  test('refreshes an expired URL through the worker', () async {
    final tmp = await Directory.systemTemp.createTemp('isolate-refresh-');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final filePath = '${tmp.path}/track.bin';
    final data = _makeData(48 * 1024, seed: 5);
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
    var refreshCalls = 0;
    String? changedTo;
    final result = await runIsolatedDownload(
      url: oldUrl,
      filePath: filePath,
      cancelToken: CancelToken(),
      headers: const {},
      expectedTotalBytes: data.length,
      onProgress: (_, __) {},
      urlRefresher: () async {
        refreshCalls++;
        return newUrl;
      },
      onUrlChanged: (url) => changedTo = url,
    );

    expect(refreshCalls, 1);
    expect(changedTo, newUrl);
    expect(result.url, newUrl);
    expect(await File(filePath).readAsBytes(), data);
    expect(paths, ['/old', '/new']);
  });

  test('propagates HTTP failure from the worker', () async {
    final tmp = await Directory.systemTemp.createTemp('isolate-error-');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final filePath = '${tmp.path}/track.bin';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.statusCode = 404;
      await req.response.close();
    });

    await expectLater(
      runIsolatedDownload(
        url: 'http://127.0.0.1:${server.port}/missing',
        filePath: filePath,
        cancelToken: CancelToken(),
        headers: const {},
        expectedTotalBytes: 1024,
        onProgress: (_, __) {},
        urlRefresher: () async => null,
        onUrlChanged: (_) {},
      ),
      throwsA(
        isA<DownloadFailedException>().having(
          (e) => e.statusCode,
          'statusCode',
          404,
        ),
      ),
    );
  });

  test('cancelling while waiting for a refreshed URL stops promptly', () async {
    final tmp = await Directory.systemTemp.createTemp(
      'isolate-refresh-cancel-',
    );
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final filePath = '${tmp.path}/track.bin';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.statusCode = 403;
      await req.response.close();
    });

    final refreshStarted = Completer<void>();
    final refreshGate = Completer<String?>();
    final token = CancelToken();
    final future = runIsolatedDownload(
      url: 'http://127.0.0.1:${server.port}/old',
      filePath: filePath,
      cancelToken: token,
      headers: const {},
      expectedTotalBytes: 4096,
      onProgress: (_, __) {},
      urlRefresher: () {
        if (!refreshStarted.isCompleted) refreshStarted.complete();
        return refreshGate.future;
      },
      onUrlChanged: (_) {},
    );
    await refreshStarted.future.timeout(const Duration(seconds: 5));
    token.cancel('test');
    await expectLater(
      future.timeout(const Duration(seconds: 5)),
      throwsA(isA<DownloadCancelledException>()),
    );
    if (!refreshGate.isCompleted) refreshGate.complete(null);
  });
}
