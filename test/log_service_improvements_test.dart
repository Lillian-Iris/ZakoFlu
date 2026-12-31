import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/log_service.dart';

void main() {
  tearDown(() {
    LogService.instance.resetForTesting();
  });

  test('captureOutput classifies Chinese failures as errors', () {
    final service = LogService.instance;
    service.captureOutput('[Transcode] 读取标记失败: oops');
    expect(service.logs.last.level, LogLevel.error);
    service.captureOutput('[Download] 中文警告');
    expect(service.logs.last.level, LogLevel.warning);
  });

  test('error entries keep stacks and long messages', () {
    final service = LogService.instance;
    final longMessage = 'x' * 1500;
    service.error(
      longMessage,
      tag: 'Test',
      exception: StateError('boom'),
      stackTrace: StackTrace.current,
    );
    final entry = service.logs.last;
    expect(entry.level, LogLevel.error);
    expect(entry.message, contains(longMessage));
    expect(entry.message, contains('boom'));
    expect(entry.message, contains('log_service_improvements_test.dart'));
    expect(entry.message, isNot(contains('截断')));
  });

  test('private content masking hides metadata but keeps common words', () {
    final hidden = LogService.redactPrivateContent(
      '播放: 秘密标题 /storage/emulated/0/music/01.wav',
    );
    expect(hidden, contains('<hidden>'));
    expect(hidden, isNot(contains('秘密标题')));
    expect(hidden, isNot(contains('01.wav')));

    final masked = LogService.redactPrivateContent(
      'work RJ123456 https://example.com/api/stream/1?token=x',
    );
    expect(masked, contains('<work-id>'));
    expect(masked, contains('<url>'));
    expect(masked, isNot(contains('RJ123456')));
    expect(masked, isNot(contains('example.com')));
  });

  test('privacy mode masks new and existing entries', () async {
    final service = LogService.instance;
    service.info('播放: 秘密标题');
    await service.setPrivacyMode(true);
    expect(service.privacyMode, isTrue);
    expect(service.logs.last.message, contains('<hidden>'));
    expect(service.logs.last.message, isNot(contains('秘密标题')));
    service.info('播放: 另一个标题');
    expect(service.logs.last.message, isNot(contains('另一个标题')));
  });

  test('export includes environment and full dates', () async {
    final service = LogService.instance;
    await service.refreshEnvironment();
    service.info('hello', tag: 'T');
    final text = service.exportAsText();
    expect(text, contains('Platform:'));
    expect(text, contains('Processors:'));
    expect(text, contains('Privacy mode: off'));
    expect(text, matches(RegExp(r'\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}')));
  });

  test('export with maskPrivate hides metadata without changing memory', () {
    final service = LogService.instance;
    service.info('播放: 秘密标题 /tmp/a.wav');
    final before = service.logs.last.message;
    final text = service.exportAsText(maskPrivate: true);
    expect(text, isNot(contains('秘密标题')));
    expect(text, isNot(contains('/tmp/a.wav')));
    expect(service.logs.last.message, before);
  });

  test('clear notifies listeners', () async {
    final service = LogService.instance;
    service.info('one');
    final change = service.changes.first;
    service.clear();
    await change.timeout(const Duration(seconds: 1));
    expect(service.logs, isEmpty);
  });

  test('forwarder receives entries and skips local storage', () {
    final service = LogService.instance;
    final forwarded = <LogEntry>[];
    service.setLogForwarder(forwarded.add);
    service.info('from isolate', tag: 'Iso');
    expect(service.logs, isEmpty);
    expect(forwarded.single.message, 'from isolate');
  });

  test('persists entries and reloads after restart', () async {
    final dir = await Directory.systemTemp.createTemp('zakoflu_log_test_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final service = LogService.instance;
    service.resetForTesting();
    await service.initStorageForTesting(dir);
    service.error('persisted failure', tag: 'Disk');
    await service.flushForTesting();
    final file = File('${dir.path}/zakoflu.log');
    expect(await file.exists(), isTrue);
    expect(await file.readAsString(), contains('persisted failure'));

    service.resetForTesting();
    await service.initStorageForTesting(dir);
    expect(service.logs, hasLength(1));
    expect(service.logs.single.message, 'persisted failure');
    expect(service.logs.single.level, LogLevel.error);
  });

  test('rotates oversized persisted log on load', () async {
    final dir = await Directory.systemTemp.createTemp('zakoflu_log_rotate_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = File('${dir.path}/zakoflu.log');
    final line = jsonEncode({
      't': DateTime(2026, 12, 31, 19).toIso8601String(),
      'l': 1,
      'm': 'x' * 200,
      'g': 'T',
    });
    final count = (1024 * 1024 ~/ (line.length + 1)) + 10;
    await file.writeAsString(List.filled(count, line).join('\n'));
    final service = LogService.instance;
    service.resetForTesting();
    await service.initStorageForTesting(dir);
    expect(await File('${file.path}.1').exists(), isTrue);
  });
}
