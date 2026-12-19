import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'storage_service.dart';

/// Snapshot of the Android USB DAC exclusive output state.
class UsbDacState {
  const UsbDacState({
    this.enabled = false,
    this.devicePresent = false,
    this.deviceName = '',
    this.opened = false,
    this.streaming = false,
    this.fatal = false,
    this.error,
    this.status,
  });

  final bool enabled;
  final bool devicePresent;
  final String deviceName;
  final bool opened;
  final bool streaming;
  final bool fatal;
  final String? error;
  final String? status;

  bool get isSupported => Platform.isAndroid;

  factory UsbDacState.fromMap(Map<Object?, Object?> map) {
    return UsbDacState(
      enabled: map['enabled'] == true,
      devicePresent: map['devicePresent'] == true,
      deviceName: (map['deviceName'] as String?) ?? '',
      opened: map['opened'] == true,
      streaming: map['streaming'] == true,
      fatal: map['fatal'] == true,
      error: map['error'] as String?,
      status: map['status'] as String?,
    );
  }

  UsbDacState copyWith({
    bool? enabled,
    bool? devicePresent,
    String? deviceName,
    bool? opened,
    bool? streaming,
    bool? fatal,
    String? error,
    String? status,
  }) {
    return UsbDacState(
      enabled: enabled ?? this.enabled,
      devicePresent: devicePresent ?? this.devicePresent,
      deviceName: deviceName ?? this.deviceName,
      opened: opened ?? this.opened,
      streaming: streaming ?? this.streaming,
      fatal: fatal ?? this.fatal,
      error: error ?? this.error,
      status: status ?? this.status,
    );
  }
}

/// Bridges to the Android MethodChannel that manages the USB DAC exclusive
/// output (libusb). No-op on non-Android platforms.
class UsbDacService {
  UsbDacService._();

  static final UsbDacService instance = UsbDacService._();

  static const MethodChannel _channel = MethodChannel(
    'com.meteor.kikoeruflutter/usb_dac',
  );
  static const String preferenceKey = 'usb_dac_exclusive_enabled';

  final StreamController<UsbDacState> _controller =
      StreamController<UsbDacState>.broadcast();
  UsbDacState _state = const UsbDacState();
  bool _initialized = false;

  UsbDacState get state => _state;
  Stream<UsbDacState> get stateStream => _controller.stream;
  bool get isSupported => Platform.isAndroid;

  bool get enabledPreference => StorageService.getBool(preferenceKey) ?? false;

  Future<void> initialize() async {
    if (!Platform.isAndroid || _initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onStateChanged' && call.arguments is Map) {
        _emit(UsbDacState.fromMap(call.arguments as Map));
      }
      return null;
    });
    try {
      final enabled = enabledPreference;
      await _channel.invokeMethod('setEnabled', {'enabled': enabled});
      final map = await _channel.invokeMethod<Map>('getState');
      if (map != null) {
        _emit(UsbDacState.fromMap(map));
      }
    } catch (_) {
      // Native side unavailable (e.g. tests); keep defaults.
    }
  }

  Future<void> setEnabled(bool value) async {
    await StorageService.setBool(preferenceKey, value);
    if (!Platform.isAndroid) return;
    try {
      if (!_initialized) {
        _initialized = true;
        _channel.setMethodCallHandler((call) async {
          if (call.method == 'onStateChanged' && call.arguments is Map) {
            _emit(UsbDacState.fromMap(call.arguments as Map));
          }
          return null;
        });
      }
      final map = await _channel.invokeMethod<Map>('setEnabled', {
        'enabled': value,
      });
      if (map != null) {
        _emit(UsbDacState.fromMap(map));
      } else {
        _emit(_state.copyWith(enabled: value));
      }
    } catch (_) {
      _emit(_state.copyWith(enabled: value));
    }
  }

  Future<void> refresh() async {
    if (!Platform.isAndroid || !_initialized) return;
    try {
      final map = await _channel.invokeMethod<Map>('refresh');
      if (map != null) _emit(UsbDacState.fromMap(map));
    } catch (_) {}
  }

  void _emit(UsbDacState next) {
    _state = next;
    if (!_controller.isClosed) _controller.add(next);
  }
}
