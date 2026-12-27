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
  test(
    'a slow segment reconnects and its tail is taken by an idle worker',
    () async {
      final data = _makeData(128 * 1024);
      final ranges = <({int start, int end})>[];
      var slowStarted = false;
      var slowCompleted = false;
      var tailTakenWhileSlow = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final range = _parseRange(req.headers.value('range'), data.length);
        if (range == null) {
          req.response.statusCode = 200;
          req.response.headers.set('content-length', data.length);
          req.response.add(data);
          await req.response.close();
          return;
        }
        ranges.add(range);

        if (!slowStarted && range.start == 0 && range.end == 32767) {
          slowStarted = true;
          req.response.statusCode = 206;
          req.response.headers.set(
            'content-range',
            'bytes ${range.start}-${range.end}/${data.length}',
          );
          req.response.headers.set(
            'content-length',
            range.end - range.start + 1,
          );
          try {
            req.response.add(data.sublist(range.start, range.start + 4096));
            await req.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 300));
            slowCompleted = true;
            req.response.add(data.sublist(range.start + 4096, range.end + 1));
            await req.response.close();
          } catch (_) {
            // The client cancels this deliberately slow connection.
          }
          return;
        }

        if (!slowCompleted &&
            range.end == 32767 &&
            range.start > 0 &&
            range.start < 32768) {
          tailTakenWhileSlow = true;
        }
        await _sendRange(req, data, range);
      });

      final tmp = await Directory.systemTemp.createTemp('segmented-rebalance-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final filePath = p.join(tmp.path, 'track.bin');

      final downloader = ResumableDownloader(
        maxAttempts: 4,
        retryBaseDelay: const Duration(milliseconds: 5),
        retryMaxDelay: const Duration(milliseconds: 50),
        segmentThresholdBytes: 64 * 1024,
        minSegmentBytes: 16 * 1024,
        maxSegmentsPerFile: 4,
        chunkSizeBytes: 32 * 1024,
        maxInitialSegmentsPerFile: 16,
        slowSegmentWindow: const Duration(milliseconds: 80),
        slowSegmentMinBytesPerSecond: 64 * 1024,
        maxSlowSegmentReconnects: 2,
        slowSegmentSplitMinBytes: 4 * 1024,
      );
      final result = await downloader.download(
        url: 'http://127.0.0.1:${server.port}/track.bin',
        filePath: filePath,
        cancelToken: CancelToken(),
        expectedTotalBytes: data.length,
      );

      expect(result.bytes, data.length);
      expect(await File(filePath).readAsBytes(), data);
      expect(
        ranges.any(
          (range) =>
              range.end == 32767 && range.start > 0 && range.start < 32768,
        ),
        isTrue,
        reason:
            'the slow segment should have been split and its tail requested',
      );
      expect(
        tailTakenWhileSlow,
        isTrue,
        reason:
            'an idle worker should take the split tail before the slow '
            'connection finishes',
      );
      expect(ranges.length, greaterThan(5));
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );
}
