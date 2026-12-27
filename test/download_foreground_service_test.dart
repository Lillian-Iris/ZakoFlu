import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/download_foreground_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('foreground service sync deduplicates start and stop', () async {
    const channel = MethodChannel(
      'com.meteor.kikoeruflutter/download_foreground',
    );
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          return true;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      DownloadForegroundService.resetForTest();
    });
    DownloadForegroundService.resetForTest();

    await DownloadForegroundService.sync(true, isAndroid: true);
    await DownloadForegroundService.sync(true, isAndroid: true);
    await DownloadForegroundService.sync(false, isAndroid: true);
    await DownloadForegroundService.sync(false, isAndroid: true);

    expect(calls, ['start', 'stop']);
  });

  test('foreground service sync is a no-op off Android', () async {
    const channel = MethodChannel(
      'com.meteor.kikoeruflutter/download_foreground',
    );
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          return true;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      DownloadForegroundService.resetForTest();
    });
    DownloadForegroundService.resetForTest();

    await DownloadForegroundService.sync(true, isAndroid: false);
    expect(calls, isEmpty);
  });
}
