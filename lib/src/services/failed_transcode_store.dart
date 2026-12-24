import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/transcode_task.dart';
import 'app_state_storage.dart';
import 'log_service.dart';

/// Persists failed transcodes so they stay visible in settings until the user
/// retries or removes them.
class FailedTranscodeStore {
  FailedTranscodeStore();

  static final FailedTranscodeStore instance = FailedTranscodeStore();

  static const String fileName = 'failed_transcodes.json';
  static const int _schemaVersion = 1;

  final _log = LogService.instance;
  Future<void> _writeTail = Future<void>.value();

  Future<File> _file() async {
    final dir = await getZakoFluStateDirectory();
    return File(p.join(dir.path, fileName));
  }

  Future<List<TranscodeFailure>> load() async {
    try {
      final file = await _file();
      if (!await file.exists()) return <TranscodeFailure>[];
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return <TranscodeFailure>[];
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <TranscodeFailure>[];
      final rawFailures = decoded['failures'];
      if (rawFailures is! List) return <TranscodeFailure>[];
      final failures = <TranscodeFailure>[];
      for (final rawFailure in rawFailures) {
        final failure = TranscodeFailure.fromJson(rawFailure);
        if (failure != null) failures.add(failure);
      }
      return failures;
    } catch (e) {
      _log.warning('[Transcode] 读取失败转码任务失败: $e', tag: 'Transcode');
      return <TranscodeFailure>[];
    }
  }

  Future<void> save(List<TranscodeFailure> failures) {
    final previous = _writeTail;
    final completer = Completer<void>();
    _writeTail = completer.future;
    return () async {
      try {
        await previous.then<void>(
          (_) {},
          onError: (Object _, StackTrace __) {},
        );
        final file = await _file();
        final payload = jsonEncode({
          'version': _schemaVersion,
          'failures': [for (final failure in failures) failure.toJson()],
        });
        await writeTextFileAtomically(file, payload);
      } finally {
        completer.complete();
      }
    }();
  }
}
