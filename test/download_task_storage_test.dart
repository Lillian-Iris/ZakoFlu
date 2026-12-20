import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/app_state_storage.dart';
import 'package:kikoeru_flutter/src/services/download_task_storage.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late File taskFile;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('kiko-download-store-');
    debugAppStateDirectoryProvider = () async => temp;
    taskFile = File(
      p.join(temp.path, 'zakoflu_state', DownloadTaskStorage.fileName),
    );
  });

  tearDown(() async {
    debugAppStateDirectoryProvider = null;
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  test('writes and reads download tasks outside SharedPreferences', () async {
    final storage = DownloadTaskStorage();
    const payload = '[{"id":"one","workId":1}]';

    await storage.write(payload);

    expect(await taskFile.readAsString(), payload);
    expect(await storage.read(), payload);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.containsKey(DownloadTaskStorage.legacyPreferencesKey),
      isFalse,
    );
  });

  test('migrates legacy download tasks from SharedPreferences', () async {
    const payload = '[{"id":"legacy","workId":2}]';
    SharedPreferences.setMockInitialValues({
      DownloadTaskStorage.legacyPreferencesKey: payload,
    });
    final storage = DownloadTaskStorage();

    expect(await storage.read(), payload);

    expect(await taskFile.readAsString(), payload);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.containsKey(DownloadTaskStorage.legacyPreferencesKey),
      isFalse,
    );
  });

  test('ignores invalid legacy task data and removes the old key', () async {
    SharedPreferences.setMockInitialValues({
      DownloadTaskStorage.legacyPreferencesKey: jsonEncode({'not': 'a list'}),
    });
    final storage = DownloadTaskStorage();

    expect(await storage.read(), isNull);
    expect(await taskFile.exists(), isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.containsKey(DownloadTaskStorage.legacyPreferencesKey),
      isFalse,
    );
  });

  test('clear removes the task file and any legacy key', () async {
    final storage = DownloadTaskStorage();
    await storage.write('[]');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(DownloadTaskStorage.legacyPreferencesKey, '[]');

    await storage.clear();

    expect(await taskFile.exists(), isFalse);
    expect(
      prefs.containsKey(DownloadTaskStorage.legacyPreferencesKey),
      isFalse,
    );
  });
}
