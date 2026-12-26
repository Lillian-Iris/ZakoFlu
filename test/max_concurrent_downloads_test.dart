import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/providers/settings_provider.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('max concurrent downloads defaults to 5 and clamps to 1..10',
      () async {
    SharedPreferences.setMockInitialValues({});
    final notifier = MaxConcurrentDownloadsNotifier();
    await Future<void>.delayed(Duration.zero);
    expect(notifier.state, 5);
    expect(DownloadService.defaultConcurrentDownloads, 5);
    expect(DownloadService.maxConcurrentDownloadsCap, 10);
    expect(DownloadService.minConcurrentDownloads, 1);
    expect(DownloadService.connectionLimitForConcurrentTasks(1), 4);
    expect(DownloadService.connectionLimitForConcurrentTasks(2), 8);
    expect(DownloadService.connectionLimitForConcurrentTasks(3), 12);
    expect(DownloadService.connectionLimitForConcurrentTasks(5), 20);
    expect(DownloadService.connectionLimitForConcurrentTasks(10), 32);
    expect(DownloadService.segmentsPerDownloadTask(1), 4);
    expect(DownloadService.segmentsPerDownloadTask(2), 4);
    expect(DownloadService.segmentsPerDownloadTask(5), 4);
    expect(DownloadService.segmentsPerDownloadTask(6), 4);
    expect(DownloadService.segmentsPerDownloadTask(8), 4);
    expect(DownloadService.segmentsPerDownloadTask(9), 3);
    expect(DownloadService.segmentsPerDownloadTask(10), 3);

    await notifier.setValue(99);
    expect(notifier.state, 10);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt(DownloadService.maxConcurrentDownloadsKey), 10);

    await notifier.setValue(0);
    expect(notifier.state, 1);

    await notifier.setValue(7);
    expect(notifier.state, 7);
    expect(prefs.getInt(DownloadService.maxConcurrentDownloadsKey), 7);
    notifier.dispose();
  });

  test('restores persisted max concurrent downloads value', () async {
    SharedPreferences.setMockInitialValues({
      DownloadService.maxConcurrentDownloadsKey: 8,
    });
    final notifier = MaxConcurrentDownloadsNotifier();
    await Future<void>.delayed(Duration.zero);
    expect(notifier.state, 8);
    notifier.dispose();
  });
}
