import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/channel_swap_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.meteor.kikoeruflutter/channel_swap');

  test(
    'forwards channel swap changes to Android and deduplicates them',
    () async {
      final calls = <Map<dynamic, dynamic>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(Map<dynamic, dynamic>.from(call.arguments as Map));
            return true;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        ChannelSwapService.debugIsAndroidOverride = null;
        ChannelSwapService.instance.resetForTest();
      });

      ChannelSwapService.debugIsAndroidOverride = true;
      await ChannelSwapService.instance.setEnabled(true);
      await ChannelSwapService.instance.setEnabled(true);
      await ChannelSwapService.instance.setEnabled(false);

      expect(calls.map((call) => call['enabled']).toList(), [true, false]);
    },
  );

  test('does not call the platform channel outside Android', () async {
    var called = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          called = true;
          return true;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      ChannelSwapService.debugIsAndroidOverride = null;
      ChannelSwapService.instance.resetForTest();
    });

    ChannelSwapService.debugIsAndroidOverride = false;
    await ChannelSwapService.instance.setEnabled(true);

    expect(called, isFalse);
  });
}
