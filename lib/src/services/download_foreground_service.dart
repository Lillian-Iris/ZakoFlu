import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'log_service.dart';

/// Controls the Android foreground service that keeps downloads alive while
/// the app is in the background. The transfer itself remains in Dart; this
/// service only prevents the process from being frozen.
class DownloadForegroundService {
  DownloadForegroundService._();

  static const MethodChannel _channel = MethodChannel(
    'com.meteor.kikoeruflutter/download_foreground',
  );
  static bool _active = false;

  /// Syncs the native service with whether work is currently active.
  static Future<void> sync(bool active, {bool? isAndroid}) async {
    final android = isAndroid ?? Platform.isAndroid;
    if (!android || active == _active) return;
    try {
      await _channel.invokeMethod<void>(active ? 'start' : 'stop');
      _active = active;
    } catch (e) {
      // Keep the previous state so the next task-state change retries. This is
      // best-effort background protection; downloads still run if the OS
      // rejects the foreground start.
      LogService.instance.warning(
        '[Download] 下载前台服务状态切换失败: $e',
        tag: 'Download',
      );
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _active = false;
  }
}
