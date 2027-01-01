import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/usb_dac_service.dart';

/// Mirrors the native USB DAC state stream and exposes the enable switch.
class UsbDacController extends StateNotifier<UsbDacState> {
  UsbDacController({UsbDacState? initialState})
      : super(initialState ?? UsbDacService.instance.state) {
    _subscription = UsbDacService.instance.stateStream.listen((next) {
      if (mounted) state = next;
    });
  }

  StreamSubscription<UsbDacState>? _subscription;

  Future<void> setEnabled(bool enabled) {
    return UsbDacService.instance.setEnabled(enabled);
  }

  Future<void> refresh() => UsbDacService.instance.refresh();

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }
}

final usbDacProvider = StateNotifierProvider<UsbDacController, UsbDacState>(
  (ref) => UsbDacController(),
);
