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

    test('parses extended device fields from native state map', () {
      final state = UsbDacState.fromMap({
        'enabled': true,
        'devicePresent': true,
        'deviceName': 'Test DAC',
        'manufacturer': 'Acme Audio',
        'vendorId': 0x1234,
        'productId': 0x5678,
        'devicePath': '/dev/bus/usb/001/002',
        'opened': true,
        'streaming': false,
        'status':
            'usb=1234:5678 uac2 alt=1 dac=24bit/2ch '
            'src=48000Hz/16bit/2ch(f) streaming=0 paused=1 fatal=0 '
            'underruns=3 errors=1 frames=96000',
      });
      expect(state.manufacturer, 'Acme Audio');
      expect(state.vendorId, 0x1234);
      expect(state.productId, 0x5678);
      expect(state.devicePath, '/dev/bus/usb/001/002');
      final info = state.statusInfo;
      expect(info, isNotNull);
      expect(info!.usbVendorId, 0x1234);
      expect(info.usbProductId, 0x5678);
      expect(info.uacVersion, 2);
      expect(info.altSetting, 1);
      expect(info.dacBits, 24);
      expect(info.dacChannels, 2);
      expect(info.sampleRate, 48000);
      expect(info.sourceBits, 16);
      expect(info.sourceChannels, 2);
      expect(info.sourceFloat, isTrue);
      expect(info.streaming, isFalse);
      expect(info.paused, isTrue);
      expect(info.fatal, isFalse);
      expect(info.underruns, 3);
      expect(info.transferErrors, 1);
      expect(info.frames, 96000);
    });

    test('status parser returns null for empty or unrelated text', () {
      expect(UsbDacStatusInfo.parse(null), isNull);
      expect(UsbDacStatusInfo.parse(''), isNull);
      expect(UsbDacStatusInfo.parse('USB 独占不可用: missing lib'), isNull);
    });
  });
}
