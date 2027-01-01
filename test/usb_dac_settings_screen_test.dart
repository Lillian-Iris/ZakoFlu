import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/l10n/app_localizations.dart';
import 'package:kikoeru_flutter/src/providers/usb_dac_provider.dart';
import 'package:kikoeru_flutter/src/screens/usb_dac_settings_screen.dart';
import 'package:kikoeru_flutter/src/services/usb_dac_service.dart';

void main() {
  testWidgets('USB DAC page shows device, parameters and output chain', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 5000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const state = UsbDacState(
      enabled: true,
      devicePresent: true,
      deviceName: 'Test DAC',
      manufacturer: 'Acme Audio',
      vendorId: 0x1234,
      productId: 0x5678,
      devicePath: '/dev/bus/usb/001/002',
      opened: true,
      streaming: true,
      status:
          'usb=1234:5678 uac2 alt=1 dac=24bit/2ch '
          'src=48000Hz/16bit/2ch streaming=1 paused=0 fatal=0 '
          'underruns=2 errors=0 frames=48000',
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          usbDacProvider.overrideWith(
            (ref) => UsbDacController(initialState: state),
          ),
        ],
        child: const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: S.localizationsDelegates,
          supportedLocales: S.supportedLocales,
          home: UsbDacSettingsScreen(),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('参数设置'), findsOneWidget);
    expect(find.text('实验性功能'), findsOneWidget);
    expect(find.text('USB DAC 独占输出 (实验性)'), findsNothing);
    expect(find.text('USB DAC 独占输出'), findsWidgets);
    expect(find.text('设备信息'), findsOneWidget);
    expect(find.text('当前输出链路'), findsOneWidget);
    expect(find.text('Test DAC'), findsOneWidget);
    expect(find.text('Acme Audio'), findsOneWidget);
    expect(find.text('UAC 2'), findsOneWidget);
    expect(find.text('0x1234 / 0x5678'), findsOneWidget);
    expect(find.text('48000 Hz / 16 bit / 2 ch'), findsOneWidget);
    expect(find.text('24 bit / 2 ch'), findsOneWidget);
  });
}
