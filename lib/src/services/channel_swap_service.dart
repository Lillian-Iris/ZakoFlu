import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'log_service.dart';

/// Android playback bridge for swapping the left and right PCM channels.
class ChannelSwapService {
  ChannelSwapService._();

  static final ChannelSwapService instance = ChannelSwapService._();

  static const MethodChannel _channel = MethodChannel(
    'com.meteor.kikoeruflutter/channel_swap',
  );

  @visibleForTesting
  static bool? debugIsAndroidOverride;

  bool? _applied;

  Future<void> setEnabled(bool enabled) async {
    if (!(debugIsAndroidOverride ?? Platform.isAndroid)) return;
    if (_applied == enabled) return;
    try {
      await _channel.invokeMethod<bool>('setEnabled', {'enabled': enabled});
      _applied = enabled;
    } on MissingPluginException {
      LogService.instance.warning('声道交换通道不可用', tag: 'Audio');
    } catch (error) {
      LogService.instance.warning('设置声道交换失败: $error', tag: 'Audio');
    }
  }

  @visibleForTesting
  void resetForTest() {
    _applied = null;
  }
}
