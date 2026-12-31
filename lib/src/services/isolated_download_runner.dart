import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart';

import 'log_service.dart';
import 'proxy_config.dart';
import 'resumable_downloader.dart';

typedef _RefreshResponse = ({String? url, Map<String, dynamic>? headers});

/// Runs one download task in its own background isolate so HTTPS
/// decryption, stream parsing and file writes can use a separate Dart event
/// loop and CPU core instead of competing with the Flutter UI isolate.
Future<DownloadResult> runIsolatedDownload({
  required String url,
  required String filePath,
  required CancelToken cancelToken,
  required Map<String, dynamic> headers,
  int? expectedTotalBytes,
  required void Function(int downloadedBytes, int? totalBytes) onProgress,
  required Future<String?> Function() urlRefresher,
  Future<Map<String, dynamic>> Function(String newUrl)? headersRefresher,
  required void Function(String newUrl) onUrlChanged,
  int maxSegmentsPerFile = ResumableDownloader.defaultMaxSegmentsPerFile,
}) async {
  if (cancelToken.isCancelled) {
    throw const DownloadCancelledException();
  }

  final receivePort = ReceivePort();
  final errorPort = ReceivePort();
  final exitPort = ReceivePort();
  final completer = Completer<DownloadResult>();
  SendPort? commandPort;
  var cancelRequested = false;
  var cancelSent = false;
  var cleaned = false;
  StreamSubscription<dynamic>? mainSub;
  StreamSubscription<dynamic>? errorSub;
  StreamSubscription<dynamic>? exitSub;
  Isolate? isolate;

  void cleanup() {
    if (cleaned) return;
    cleaned = true;
    unawaited(mainSub?.cancel());
    unawaited(errorSub?.cancel());
    unawaited(exitSub?.cancel());
    receivePort.close();
    errorPort.close();
    exitPort.close();
  }

  void maybeSendCancel() {
    if (!cancelRequested || cancelSent || commandPort == null) return;
    cancelSent = true;
    commandPort!.send({'type': 'cancel'});
  }

  cancelToken.whenCancel.then((_) {
    cancelRequested = true;
    maybeSendCancel();
  });

  final request = <String, dynamic>{
    'url': url,
    'filePath': filePath,
    'headers': Map<String, dynamic>.from(headers),
    'expectedTotalBytes': expectedTotalBytes,
    'proxyState': ProxyConfig.exportState(),
    'mainSendPort': receivePort.sendPort,
    'maxSegmentsPerFile': maxSegmentsPerFile,
  };

  try {
    isolate = await Isolate.spawn<Map<String, dynamic>>(
      _downloadIsolateEntry,
      request,
      onError: errorPort.sendPort,
      onExit: exitPort.sendPort,
      debugName: 'zakoflu-download',
    );
  } catch (e) {
    cleanup();
    throw DownloadFailedException('无法启动下载线程: $e');
  }

  errorSub = errorPort.listen((message) {
    if (completer.isCompleted) return;
    final detail = message is List && message.isNotEmpty
        ? message.first.toString()
        : message.toString();
    if (cancelToken.isCancelled) {
      LogService.instance.info('下载线程已取消', tag: 'Download');
    } else {
      LogService.instance.error(
        '下载线程未捕获异常',
        tag: 'Download',
        exception: detail,
        stackTrace: message is List && message.length > 1
            ? StackTrace.fromString(message[1].toString())
            : null,
      );
    }
    completer.completeError(
      cancelToken.isCancelled
          ? const DownloadCancelledException()
          : DownloadFailedException('下载线程异常: $detail'),
    );
    cleanup();
  });

  exitSub = exitPort.listen((_) {
    // Result/error messages sent just before exit might still be queued on
    // another port, so give them a brief window to arrive first.
    Future<void>.delayed(const Duration(milliseconds: 50), () {
      if (completer.isCompleted || cleaned) return;
      completer.completeError(
        cancelToken.isCancelled
            ? const DownloadCancelledException()
            : const DownloadFailedException('下载线程异常退出'),
      );
      cleanup();
    });
  });

  mainSub = receivePort.listen((message) {
    if (message is! Map) return;
    final type = message['type'];
    switch (type) {
      case 'ready':
        commandPort = message['sendPort'] as SendPort?;
        if (cancelToken.isCancelled) {
          cancelRequested = true;
        }
        maybeSendCancel();
        break;
      case 'progress':
        if (!completer.isCompleted) {
          onProgress(
            (message['downloaded'] as num).toInt(),
            (message['total'] as num?)?.toInt(),
          );
        }
        break;
      case 'refresh':
        final requestId = message['requestId'];
        unawaited(() async {
          String? newUrl;
          Map<String, dynamic>? newHeaders;
          try {
            newUrl = await urlRefresher();
            if (newUrl != null && newUrl.isNotEmpty) {
              newHeaders = await headersRefresher?.call(newUrl);
            }
          } catch (_) {
            newUrl = null;
          }
          if (!completer.isCompleted) {
            commandPort?.send({
              'type': 'refreshResult',
              'requestId': requestId,
              'url': newUrl,
              'headers': newHeaders,
            });
          }
        }());
        break;
      case 'urlChanged':
        if (!completer.isCompleted) {
          onUrlChanged(message['url'] as String);
        }
        break;
      case 'log':
        final text = message['message']?.toString();
        if (text != null && text.isNotEmpty) {
          LogService.instance.acceptForwardedLog(
            message['level']?.toString() ?? 'info',
            text,
            tag: message['tag']?.toString(),
          );
        }
        break;
      case 'result':
        if (!completer.isCompleted) {
          completer.complete(
            DownloadResult(
              filePath: message['filePath'] as String,
              bytes: (message['bytes'] as num).toInt(),
              url: message['url'] as String,
              resumedFrom: (message['resumedFrom'] as num?)?.toInt() ?? 0,
            ),
          );
        }
        cleanup();
        break;
      case 'error':
        if (!completer.isCompleted) {
          completer.completeError(
            cancelToken.isCancelled
                ? const DownloadCancelledException()
                : _decodeError(message),
          );
        }
        cleanup();
        break;
    }
  });

  try {
    return await completer.future;
  } finally {
    isolate.kill(priority: Isolate.immediate);
    cleanup();
  }
}

Object _decodeError(Map<dynamic, dynamic> message) {
  final kind = message['kind'];
  final text = message['message']?.toString() ?? '下载失败';
  switch (kind) {
    case 'cancelled':
      return const DownloadCancelledException();
    case 'failed':
      return DownloadFailedException(
        text,
        statusCode: (message['statusCode'] as num?)?.toInt(),
      );
    case 'fileSystem':
      return FileSystemException(text);
    default:
      return Exception(text);
  }
}

@pragma('vm:entry-point')
void _downloadIsolateEntry(Map<String, dynamic> request) {
  runZonedGuarded(
    () => unawaited(_runDownloadInIsolate(request)),
    (error, stack) {
      LogService.instance.error(
        '下载线程未捕获异常',
        tag: 'Download',
        exception: error,
        stackTrace: stack,
      );
      final port = request['mainSendPort'];
      if (port is SendPort) {
        port.send({
          'type': 'error',
          'kind': 'other',
          'message': error.toString(),
        });
      }
    },
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) {
        LogService.instance.captureOutput(line);
      },
    ),
  );
}

Future<void> _runDownloadInIsolate(Map<String, dynamic> request) async {
  final mainSendPort = request['mainSendPort'] as SendPort;
  final commands = ReceivePort();
  mainSendPort.send({'type': 'ready', 'sendPort': commands.sendPort});
  LogService.instance.setLogForwarder((entry) {
    mainSendPort.send({
      'type': 'log',
      'level': entry.level.name,
      'message': entry.message,
      'tag': entry.tag,
    });
  });

  final cancelToken = CancelToken();
  final pendingRefreshes = <int, Completer<_RefreshResponse>>{};
  var nextRefreshId = 0;
  Map<String, dynamic>? lastRefreshHeaders;

  commands.listen((message) {
    if (message is! Map) return;
    if (message['type'] == 'cancel') {
      if (!cancelToken.isCancelled) cancelToken.cancel('cancelled');
      for (final pending in pendingRefreshes.values.toList()) {
        if (!pending.isCompleted) {
          pending.complete((url: null, headers: null));
        }
      }
      pendingRefreshes.clear();
      return;
    }
    if (message['type'] == 'refreshResult') {
      final id = (message['requestId'] as num).toInt();
      final pending = pendingRefreshes.remove(id);
      if (pending != null && !pending.isCompleted) {
        final rawHeaders = message['headers'];
        pending.complete((
          url: message['url'] as String?,
          headers: rawHeaders is Map
              ? Map<String, dynamic>.from(rawHeaders)
              : null,
        ));
      }
    }
  });

  try {
    ProxyConfig.importState(
      Map<Object?, Object?>.from(request['proxyState'] as Map),
    );
    HttpOverrides.global = ZakoFluHttpOverrides();

    final maxSegments =
        (request['maxSegmentsPerFile'] as num?)?.toInt() ??
        ResumableDownloader.defaultMaxSegmentsPerFile;
    final dio = ResumableDownloader.createDio(
      maxConnectionsPerHost: maxSegments,
    );
    try {
      final result =
          await ResumableDownloader(
            dio: dio,
            maxSegmentsPerFile: maxSegments,
          ).download(
            url: request['url'] as String,
            filePath: request['filePath'] as String,
            cancelToken: cancelToken,
            headers: Map<String, dynamic>.from(request['headers'] as Map),
            expectedTotalBytes: (request['expectedTotalBytes'] as num?)
                ?.toInt(),
            onProgress: (downloaded, total) {
              mainSendPort.send({
                'type': 'progress',
                'downloaded': downloaded,
                'total': total,
              });
            },
            urlRefresher: () async {
              final id = nextRefreshId++;
              final pending = Completer<_RefreshResponse>();
              pendingRefreshes[id] = pending;
              mainSendPort.send({'type': 'refresh', 'requestId': id});
              final response = await pending.future;
              lastRefreshHeaders = response.headers;
              return response.url;
            },
            headersRefresher: (newUrl) async {
              final headers = lastRefreshHeaders;
              lastRefreshHeaders = null;
              return headers ?? <String, dynamic>{};
            },
            onUrlChanged: (newUrl) {
              mainSendPort.send({'type': 'urlChanged', 'url': newUrl});
            },
          );
      mainSendPort.send({
        'type': 'result',
        'filePath': result.filePath,
        'bytes': result.bytes,
        'url': result.url,
        'resumedFrom': result.resumedFrom,
      });
    } finally {
      dio.close();
    }
  } on DownloadCancelledException {
    LogService.instance.info('下载已取消', tag: 'Download');
    mainSendPort.send({'type': 'error', 'kind': 'cancelled'});
  } on DownloadFailedException catch (e) {
    LogService.instance.error('下载失败: ${e.message}', tag: 'Download');
    mainSendPort.send({
      'type': 'error',
      'kind': 'failed',
      'message': e.message,
      'statusCode': e.statusCode,
    });
  } on FileSystemException catch (e) {
    LogService.instance.error('下载文件系统错误: ${e.message}', tag: 'Download');
    mainSendPort.send({
      'type': 'error',
      'kind': 'fileSystem',
      'message': e.message,
    });
  } catch (e, stack) {
    LogService.instance.error(
      '下载异常',
      tag: 'Download',
      exception: e,
      stackTrace: stack,
    );
    mainSendPort.send({
      'type': 'error',
      'kind': 'other',
      'message': e.toString(),
    });
  } finally {
    for (final pending in pendingRefreshes.values) {
      if (!pending.isCompleted) {
        pending.complete((url: null, headers: null));
      }
    }
    pendingRefreshes.clear();
    LogService.instance.setLogForwarder(null);
    commands.close();
  }
}
