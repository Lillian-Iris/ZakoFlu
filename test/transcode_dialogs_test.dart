import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/l10n/app_localizations.dart';
import 'package:kikoeru_flutter/src/models/transcode_format.dart';
import 'package:kikoeru_flutter/src/services/audio_transcode_service.dart';
import 'package:kikoeru_flutter/src/services/transcode_task_manager.dart';
import 'package:kikoeru_flutter/src/widgets/transcode_dialogs.dart';

Future<void> _pumpPicker(
  WidgetTester tester, {
  required TranscodeFormat initial,
  required void Function(TranscodeFormat?) onResult,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: S.localizationsDelegates,
      supportedLocales: S.supportedLocales,
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () async {
              final result = await showTranscodeFormatPickerDialog(
                context,
                initial: initial,
              );
              onResult(result);
            },
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('picking a format only selects until confirm is pressed',
      (tester) async {
    TranscodeFormat? result;
    await _pumpPicker(
      tester,
      initial: TranscodeFormat.flac,
      onResult: (value) => result = value,
    );

    expect(find.text('Select target format'), findsOneWidget);
    await tester.tap(find.text('Opus 192kbps'));
    await tester.pumpAndSettle();

    expect(find.text('Select target format'), findsOneWidget);
    expect(result, isNull);

    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(result, TranscodeFormat.opus);
    expect(find.text('Select target format'), findsNothing);
  });

  testWidgets('confirm returns the initial format when nothing is tapped',
      (tester) async {
    TranscodeFormat? result;
    await _pumpPicker(
      tester,
      initial: TranscodeFormat.aac,
      onResult: (value) => result = value,
    );

    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();

    expect(result, TranscodeFormat.aac);
  });

  testWidgets('cancel closes the picker with null', (tester) async {
    TranscodeFormat? result;
    await _pumpPicker(
      tester,
      initial: TranscodeFormat.flac,
      onResult: (value) => result = value,
    );

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(result, isNull);
    expect(find.text('Select target format'), findsNothing);
  });

  testWidgets('confirm sits bottom-left and cancel bottom-right',
      (tester) async {
    await _pumpPicker(
      tester,
      initial: TranscodeFormat.flac,
      onResult: (_) {},
    );

    final confirm = tester.getCenter(find.text('Confirm'));
    final cancel = tester.getCenter(find.text('Cancel'));
    final option = tester.getCenter(find.text('FLAC level 5'));

    expect(confirm.dx, lessThan(cancel.dx));
    expect(confirm.dy, greaterThan(option.dy));
    expect(cancel.dy, greaterThan(option.dy));
  });

  testWidgets('hiding the progress dialog leaves the background task alive',
      (tester) async {
    final manager = TranscodeTaskManager.test();
    addTearDown(manager.dispose);
    final session = manager.beginAutoTask(
      workDir: '/tmp/work',
      relativePath: 'background.wav',
      format: TranscodeFormat.flac,
      downloadTaskId: 'task-background',
      workTitle: 'Background work',
    );
    addTearDown(session.discard);

    TranscodeDialogResult? result;
    final neverFinishes = Completer<TranscodeBatchSummary>();
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: S.localizationsDelegates,
        supportedLocales: S.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result = await showDialog<TranscodeDialogResult>(
                  context: context,
                  barrierDismissible: false,
                  builder: (_) => TranscodeProgressDialog(
                    handle: TranscodeBatchHandle(
                      batchId: 'fake-batch',
                      completion: neverFinishes.future,
                    ),
                    format: TranscodeFormat.flac,
                    manager: manager,
                  ),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Hide'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);

    await tester.tap(find.text('Hide'));
    await tester.pumpAndSettle();

    expect(result?.hidden, isTrue);
    expect(find.byType(TranscodeProgressDialog), findsNothing);
    expect(manager.activeTasks, hasLength(1));
    expect(manager.activeTasks.single.id, session.taskId);
  });
}
