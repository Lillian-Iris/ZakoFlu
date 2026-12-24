import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:kikoeru_flutter/l10n/app_localizations.dart';
import 'package:kikoeru_flutter/src/models/pending_transcode.dart';
import 'package:kikoeru_flutter/src/models/transcode_format.dart';
import 'package:kikoeru_flutter/src/models/transcode_task.dart';
import 'package:kikoeru_flutter/src/providers/transcode_provider.dart';
import 'package:kikoeru_flutter/src/screens/transcode_settings_screen.dart';
import 'package:kikoeru_flutter/src/services/failed_transcode_store.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:kikoeru_flutter/src/services/transcode_task_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemoryFailedStore extends FailedTranscodeStore {
  final List<TranscodeFailure> failures = [];

  @override
  Future<List<TranscodeFailure>> load() async => List.of(failures);

  @override
  Future<void> save(List<TranscodeFailure> failures) async {
    this.failures
      ..clear()
      ..addAll(failures);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late TranscodeTaskManager manager;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp(
      'zakoflu_transcode_settings_test_',
    );
    Hive.init('${tempDir.path}/hive');
    SharedPreferences.setMockInitialValues({
      TranscodeFormat.preferenceKey: TranscodeFormat.flac.value,
    });
    await StorageService.init();
    manager = TranscodeTaskManager.test(failureStore: _MemoryFailedStore());
  });

  tearDown(() async {
    await Hive.close();
    manager.dispose();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  testWidgets(
    'settings page shows format options, active tasks, and failed tasks',
    (tester) async {
      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final session = manager.beginAutoTask(
        workDir: '/tmp/work',
        relativePath: '01.wav',
        format: TranscodeFormat.flac,
        downloadTaskId: 'task-active',
        workTitle: 'Active work',
      );
      addTearDown(session.discard);

      await manager.recordFailure(
        source: PendingTranscodeSource.auto,
        workDir: '/tmp/work',
        relativePath: '02.wav',
        format: TranscodeFormat.opus,
        failedAt: DateTime.utc(2026, 12, 24, 10),
        downloadTaskId: 'task-failed',
        workTitle: 'Failed work',
        detail: 'boom',
        code: 'encodeFailed',
      );

      final container = ProviderContainer(
        overrides: [transcodeTaskManagerProvider.overrideWithValue(manager)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            locale: Locale('en'),
            localizationsDelegates: S.localizationsDelegates,
            supportedLocales: S.supportedLocales,
            home: TranscodeSettingsScreen(),
          ),
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();

      expect(find.text('Keep WAV (no transcoding)'), findsOneWidget);
      expect(find.text('FLAC level 5'), findsOneWidget);
      expect(find.text('Opus 192kbps'), findsOneWidget);
      expect(find.text('AAC 256kbps'), findsOneWidget);

      expect(find.text('Transcoding now'), findsOneWidget);
      expect(find.text('01.wav'), findsOneWidget);
      expect(find.text('Unexpected failures'), findsOneWidget);
      expect(find.text('02.wav'), findsOneWidget);
      expect(find.text('Transcoding failed: boom'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
      expect(find.text('Remove'), findsOneWidget);

      await tester.tap(find.text('Opus 192kbps'));
      await tester.pump();
      expect(
        container.read(transcodeAfterDownloadProvider),
        TranscodeFormat.opus,
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString(TranscodeFormat.preferenceKey),
        TranscodeFormat.opus.value,
      );

      await tester.tap(find.text('Remove'));
      await tester.pump();

      expect(manager.failedTasks, isEmpty);
      expect(find.text('02.wav'), findsNothing);
      expect(find.text('No failed tasks'), findsOneWidget);
    },
  );

  testWidgets('settings page fits a phone-sized layout', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final session = manager.beginAutoTask(
      workDir: '/tmp/work',
      relativePath: 'disc/a-very-long-file-name-for-layout-check.wav',
      format: TranscodeFormat.flac,
      downloadTaskId: 'task-phone',
      workTitle: 'A very long work title used to check the phone layout',
    );
    addTearDown(session.discard);

    await manager.recordFailure(
      source: PendingTranscodeSource.manual,
      workDir: '/tmp/work',
      relativePath: 'another-very-long-file-name-for-layout-check.wav',
      format: TranscodeFormat.aac,
      failedAt: DateTime.utc(2026, 12, 24, 10),
      detail: 'a long error message that should be clamped to two lines',
    );

    final container = ProviderContainer(
      overrides: [transcodeTaskManagerProvider.overrideWithValue(manager)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          locale: Locale('en'),
          localizationsDelegates: S.localizationsDelegates,
          supportedLocales: S.supportedLocales,
          home: TranscodeSettingsScreen(),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.drag(find.byType(ListView), const Offset(0, -700));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Remove'), findsOneWidget);
  });
}
