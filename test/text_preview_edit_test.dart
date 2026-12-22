import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/l10n/app_localizations.dart';
import 'package:kikoeru_flutter/src/utils/local_file_url.dart';
import 'package:kikoeru_flutter/src/widgets/text_preview_screen.dart';

Widget _testApp(String filePath) {
  return MaterialApp(
    locale: const Locale('en'),
    localizationsDelegates: S.localizationsDelegates,
    supportedLocales: S.supportedLocales,
    home: TextPreviewScreen(
      textUrl: LocalFileUrl.fromPath(filePath),
      title: 'track01.srt',
    ),
  );
}

void main() {
  testWidgets('edited subtitle stays visible after returning to preview', (
    tester,
  ) async {
    final tempDir = Directory.systemTemp.createTempSync('text_preview_edit_');
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
    });

    final subtitle = File('${tempDir.path}/track01.srt');
    subtitle.writeAsStringSync('Original subtitle\n');

    await tester.pumpWidget(_testApp(subtitle.path));
    final editAction = find.byIcon(Icons.edit);
    for (
      var attempt = 0;
      attempt < 40 && editAction.evaluate().isEmpty;
      attempt++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(editAction, findsOneWidget);

    await tester.tap(editAction);
    await tester.pump();
    final editor = find.byType(TextField);
    expect(editor, findsOneWidget);
    await tester.enterText(editor, 'Original subtitle\nEdited line\n');
    await tester.pump();

    await tester.tap(find.byIcon(Icons.visibility));
    await tester.pump();

    final preview = tester.widget<SelectableText>(
      find.byKey(const ValueKey('text-preview-content')),
    );
    expect(preview.data, 'Original subtitle\nEdited line\n');
  });
}
