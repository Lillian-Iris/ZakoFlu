import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'log_service.dart';
import 'preference_persistence.dart';

/// Snapshot of the Android USB DAC exclusive output state.
class UsbDacState {
  const UsbDacState({
    this.enabled = false,
    this.devicePresent = false,
    this.deviceName = '',
    this.manufacturer = '',
    this.vendorId,
    this.productId,
    this.devicePath = '',
    this.opened = false,
    this.streaming = false,
    this.fatal = false,
    this.error,
    this.status,
  });

  final bool enabled;
  final bool devicePresent;
  final String deviceName;
  final String manufacturer;
  final int? vendorId;
  final int? productId;
  final String devicePath;
  final bool opened;
  final bool streaming;
  final bool fatal;
  final String? error;
  final String? status;

  /// Parsed native driver status line (sample rate, bit depth, underruns, ...).
  UsbDacStatusInfo? get statusInfo => UsbDacStatusInfo.parse(status);

  bool get isSupported => Platform.isAndroid;

  static int? _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  factory UsbDacState.fromMap(Map<Object?, Object?> map) {
    return UsbDacState(
      enabled: map['enabled'] == true,
      devicePresent: map['devicePresent'] == true,
      deviceName: (map['deviceName'] as String?) ?? '',
      manufacturer: (map['manufacturer'] as String?) ?? '',
      vendorId: _asInt(map['vendorId']),
      productId: _asInt(map['productId']),
      devicePath: (map['devicePath'] as String?) ?? '',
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
    String? manufacturer,
    int? vendorId,
    int? productId,
    String? devicePath,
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
      manufacturer: manufacturer ?? this.manufacturer,
      vendorId: vendorId ?? this.vendorId,
      productId: productId ?? this.productId,
      devicePath: devicePath ?? this.devicePath,
      opened: opened ?? this.opened,
      streaming: streaming ?? this.streaming,
      fatal: fatal ?? this.fatal,
      error: error ?? this.error,
      status: status ?? this.status,
    );
  }
}

/// Structured view of `UsbDacDriver::status()`.
class UsbDacStatusInfo {
  const UsbDacStatusInfo({
    this.usbVendorId,
    this.usbProductId,
    this.uacVersion,
    this.altSetting,
    this.dacBits,
    this.dacChannels,
    this.sampleRate,
    this.sourceBits,
    this.sourceChannels,
    this.sourceFloat = false,
    this.streaming = false,
    this.paused = false,
    this.fatal = false,
    this.underruns,
    this.transferErrors,
    this.frames,
  });

  final int? usbVendorId;
  final int? usbProductId;
  final int? uacVersion;
  final int? altSetting;
  final int? dacBits;
  final int? dacChannels;
  final int? sampleRate;
  final int? sourceBits;
  final int? sourceChannels;
  final bool sourceFloat;
  final bool streaming;
  final bool paused;
  final bool fatal;
  final int? underruns;
  final int? transferErrors;
  final int? frames;

  static UsbDacStatusInfo? parse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final text = raw.trim();
    String? group(String pattern) => RegExp(pattern).firstMatch(text)?.group(1);
    int? asInt(String pattern) => int.tryParse(group(pattern) ?? '');

    final usbMatch = RegExp(
      r'usb=([0-9a-fA-F]+):([0-9a-fA-F]+)',
    ).firstMatch(text);
    final info = UsbDacStatusInfo(
      usbVendorId: usbMatch == null
          ? null
          : int.tryParse(usbMatch.group(1)!, radix: 16),
      usbProductId: usbMatch == null
          ? null
          : int.tryParse(usbMatch.group(2)!, radix: 16),
      uacVersion: asInt(r'uac(\d+)'),
      altSetting: asInt(r'alt=(-?\d+)'),
      dacBits: asInt(r'dac=(\d+)bit'),
      dacChannels: asInt(r'dac=\d+bit/(\d+)ch'),
      sampleRate: asInt(r'src=(\d+)Hz'),
      sourceBits: asInt(r'src=\d+Hz/(\d+)bit'),
      sourceChannels: asInt(r'src=\d+Hz/\d+bit/(\d+)ch'),
      sourceFloat: RegExp(r'src=\d+Hz/\d+bit/\d+ch\(f\)').hasMatch(text),
      streaming: group(r'streaming=([01])') == '1',
      paused: group(r'paused=([01])') == '1',
      fatal: group(r'fatal=([01])') == '1',
      underruns: asInt(r'underruns=(\d+)'),
      transferErrors: asInt(r'errors=(\d+)'),
      frames: asInt(r'frames=(\d+)'),
    );
    // A non-empty status that doesn't contain any known token is not worth
    // presenting as structured data.
    if (info.uacVersion == null &&
        info.sampleRate == null &&
        info.dacBits == null &&
        usbMatch == null &&
        info.underruns == null &&
        info.frames == null) {
      return null;
    }
    return info;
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

  Future<bool> readEnabledPreference() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      return prefs.getBool(preferenceKey) ?? false;
    } catch (error) {
      PreferencePersistence.logReadFailure('USB DAC 独占输出', error);
      return false;
    }
  }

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
      final enabled = await readEnabledPreference();
      // Without the background-running (battery unrestricted) permission the
      // USB stream is frozen when the screen turns off, so do not restore the
      // switch automatically in that state. The user can re-enable it from the
      // USB DAC settings page after granting the permission.
      final allowed = !enabled || await isBackgroundUnrestricted();
      await _channel.invokeMethod('setEnabled', {
        'enabled': enabled && allowed,
      });
      final map = await _channel.invokeMethod<Map>('getState');
      if (map != null) {
        _emit(UsbDacState.fromMap(map));
      }
    } catch (_) {
      // Native side unavailable (e.g. tests); keep defaults.
    }
  }

  /// Checks whether Android allows this app to run unrestricted in the
  /// background (ignore battery optimizations and not background-restricted).
  Future<bool> isBackgroundUnrestricted() async {
    if (!Platform.isAndroid) return true;
    try {
      final allowed = await _channel.invokeMethod<bool>(
        'isBackgroundUnrestricted',
      );
      return allowed ?? false;
    } catch (_) {
      // Native side unavailable (e.g. tests): don't block the toggle.
      return true;
    }
  }

  /// Opens the system screen where the user can allow unrestricted background
  /// running / ignore battery optimization for this app.
  Future<void> openBackgroundSettings() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('openBackgroundSettings');
    } catch (_) {}
  }

  Future<bool> setEnabled(bool value) async {
    if (value && !await isBackgroundUnrestricted()) {
      return false;
    }
    await PreferencePersistence.write(
      preferenceKey,
      (prefs) => prefs.setBool(preferenceKey, value),
    );
    if (!Platform.isAndroid) return true;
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
    return true;
  }

  Future<void> refresh() async {
    if (!Platform.isAndroid || !_initialized) return;
    try {
      final map = await _channel.invokeMethod<Map>('refresh');
      if (map != null) _emit(UsbDacState.fromMap(map));
    } catch (_) {}
  }

  Future<String> readLog() async {
    if (!Platform.isAndroid) return '';
    try {
      return await _channel.invokeMethod<String>('getLog') ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<void> clearLog() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('clearLog');
    } catch (_) {}
  }

  void _emit(UsbDacState next) {
    final previous = _state;
    _logTransition(previous, next);
    _state = next;
    if (!_controller.isClosed) _controller.add(next);
  }

  void _logTransition(UsbDacState previous, UsbDacState next) {
    if (previous.enabled != next.enabled) {
      _log('enabled=${next.enabled}');
    }
    if (previous.devicePresent != next.devicePresent) {
      _log('devicePresent=${next.devicePresent} name="${next.deviceName}"');
    }
    if (previous.opened != next.opened) {
      _log('opened=${next.opened}');
    }
    if (previous.streaming != next.streaming) {
      _log('streaming=${next.streaming}');
    }
    if (previous.fatal != next.fatal) {
      _log('fatal=${next.fatal}');
    }
    if (next.error != null &&
        next.error!.isNotEmpty &&
        next.error != previous.error) {
      _log('error: ${next.error}');
    }
    final before = previous.statusInfo;
    final after = next.statusInfo;
    if (after != null) {
      if (after.sampleRate != null &&
          (after.sampleRate != before?.sampleRate ||
              after.sourceBits != before?.sourceBits ||
              after.sourceFloat != before?.sourceFloat)) {
        _log(
          'source=${after.sampleRate}Hz/${after.sourceBits}bit/'
          '${after.sourceChannels}ch${after.sourceFloat ? " float" : ""}',
        );
      }
      if (after.underruns != null && after.underruns != before?.underruns) {
        _log('欠载次数 ${before?.underruns ?? 0} → ${after.underruns}');
      }
      if (after.transferErrors != null &&
          after.transferErrors != before?.transferErrors) {
        _log('传输错误 ${before?.transferErrors ?? 0} → ${after.transferErrors}');
      }
    }
  }

  void _log(String message) {
    LogService.instance.captureOutput('[UsbDac] $message');
  }
}
