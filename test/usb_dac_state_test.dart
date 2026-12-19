import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/usb_dac_service.dart';

void main() {
  group('UsbDacState', () {
    test('parses native state map', () {
      final state = UsbDacState.fromMap({
        'enabled': true,
        'devicePresent': true,
        'deviceName': 'Test DAC',
        'opened': true,
        'streaming': true,
        'fatal': false,
        'error': null,
        'status': 'streaming=1',
      });
      expect(state.enabled, isTrue);
      expect(state.devicePresent, isTrue);
      expect(state.deviceName, 'Test DAC');
      expect(state.opened, isTrue);
      expect(state.streaming, isTrue);
      expect(state.fatal, isFalse);
      expect(state.error, isNull);
      expect(state.status, 'streaming=1');
    });

    test('defaults are safe when fields are missing', () {
      final state = UsbDacState.fromMap(const {});
      expect(state.enabled, isFalse);
      expect(state.devicePresent, isFalse);
      expect(state.deviceName, isEmpty);
      expect(state.opened, isFalse);
      expect(state.streaming, isFalse);
      expect(state.fatal, isFalse);
      expect(state.error, isNull);
    });

    test('copyWith overrides only provided fields', () {
      const base = UsbDacState(
        enabled: true,
        devicePresent: true,
        deviceName: 'DAC A',
        opened: true,
        streaming: false,
      );
      final next = base.copyWith(streaming: true, error: 'lost');
      expect(next.enabled, isTrue);
      expect(next.deviceName, 'DAC A');
      expect(next.streaming, isTrue);
      expect(next.error, 'lost');
      expect(next.opened, isTrue);
    });

    test('isSupported reflects platform', () {
      const state = UsbDacState();
      expect(state.isSupported, Platform.isAndroid);
    });
  });
}
