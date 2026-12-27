import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/pending_transcode.dart';
import '../models/transcode_format.dart';
import 'app_state_storage.dart';
import 'download_file_path_service.dart';
import 'log_service.dart';

/// File-backed queue of interrupted transcode work.
///
/// Manual batches keep every entry and its status so a restart can continue
/// only the unfinished files. Automatic post-download transcodes store one
/// single-entry batch per download task.
class PendingTranscodeStore {
  PendingTranscodeStore._();

  static final PendingTranscodeStore instance = PendingTranscodeStore._();

  static const String fileName = 'pending_transcodes.json';
  static const int _schemaVersion = 1;

  final _log = LogService.instance;
  Future<void> _writeTail = Future<void>.value();
  int _idCounter = 0;

  Future<File> _file() async {
    final dir = await getZakoFluStateDirectory();
    return File(p.join(dir.path, fileName));
  }

  Future<T> _serialize<T>(Future<T> Function() action) async {
    final previous = _writeTail;
    final completer = Completer<void>();
    _writeTail = completer.future;
    try {
      await previous.then<void>((_) {}, onError: (Object _, StackTrace __) {});
      return await action();
    } finally {
      completer.complete();
    }
  }

  Future<List<PendingTranscodeBatch>> _readRaw() async {
    try {
      final file = await _file();
      if (!await file.exists()) return <PendingTranscodeBatch>[];
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return <PendingTranscodeBatch>[];
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <PendingTranscodeBatch>[];
      final rawBatches = decoded['batches'];
      if (rawBatches is! List) return <PendingTranscodeBatch>[];
      final batches = <PendingTranscodeBatch>[];
      for (final rawBatch in rawBatches) {
        final batch = PendingTranscodeBatch.fromJson(rawBatch);
        if (batch != null) batches.add(batch);
      }
      return batches;
    } catch (e) {
      _log.warning('[Transcode] 读取待恢复任务失败: $e', tag: 'Transcode');
      return <PendingTranscodeBatch>[];
    }
  }

  Future<void> _write(List<PendingTranscodeBatch> batches) async {
    final file = await _file();
    final payload = jsonEncode({
      'version': _schemaVersion,
      'batches': [for (final batch in batches) batch.toJson()],
    });
    await writeTextFileAtomically(file, payload);
  }

  /// Loads batches that still have unfinished entries and prunes batches that
  /// became complete just before the app stopped.
  Future<List<PendingTranscodeBatch>> loadPendingBatches() {
    return _serialize(() async {
      final batches = await _readRaw();
      final pending = batches
          .where((batch) => batch.remainingCount > 0)
          .toList(growable: false);
      if (pending.length != batches.length) {
        await _write(pending);
      }
      return pending;
    });
  }

  Future<String> createBatch({
    required PendingTranscodeSource source,
    required TranscodeFormat format,
    required String workDir,
    String? downloadTaskId,
    required List<PendingTranscodeEntry> entries,
  }) {
    return _serialize(() async {
      final batches = await _readRaw();
      final now = DateTime.now();
      final id = '${source.name}-${now.microsecondsSinceEpoch}-${_idCounter++}';
      batches.add(
        PendingTranscodeBatch(
          id: id,
          source: source,
          format: format,
          workDir: workDir,
          downloadTaskId: downloadTaskId,
          entries: entries,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await _write(batches);
      return id;
    });
  }

  Future<String> createManualBatch({
    required String workDir,
    required TranscodeFormat format,
    required List<String> relativePaths,
    Map<String, int> originalSizes = const {},
  }) {
    return createBatch(
      source: PendingTranscodeSource.manual,
      format: format,
      workDir: workDir,
      entries: [
        for (final relativePath in relativePaths)
          PendingTranscodeEntry(
            relativePath: relativePath,
            originalSize: originalSizes[relativePath],
          ),
      ],
    );
  }

  Future<String> createAutoBatch({
    required String workDir,
    required String relativePath,
    required TranscodeFormat format,
    required String downloadTaskId,
    int? originalSize,
  }) {
    return createBatch(
      source: PendingTranscodeSource.auto,
      format: format,
      workDir: workDir,
      downloadTaskId: downloadTaskId,
      entries: [
        PendingTranscodeEntry(
          relativePath: relativePath,
          originalSize: originalSize,
        ),
      ],
    );
  }

  Future<void> updateEntryStatus({
    required String batchId,
    required String relativePath,
    required PendingTranscodeEntryStatus status,
    String? error,
  }) {
    return _serialize(() async {
      final batches = await _readRaw();
      var changed = false;
      final updated = <PendingTranscodeBatch>[];
      for (final batch in batches) {
        if (batch.id != batchId) {
          updated.add(batch);
          continue;
        }
        final entries = <PendingTranscodeEntry>[];
        for (final entry in batch.entries) {
          if (entry.relativePath == relativePath) {
            changed = true;
            entries.add(
              entry.copyWith(
                status: status,
                error: error,
                clearError: error == null,
              ),
            );
          } else {
            entries.add(entry);
          }
        }
        updated.add(
          batch.copyWith(entries: entries, updatedAt: DateTime.now()),
        );
      }
      if (changed) await _write(updated);
    });
  }

  Future<void> removeBatch(String batchId) {
    return removeBatches([batchId]);
  }

  /// Removes one cancelled entry while keeping the rest of the batch.
  Future<void> removeEntry({
    required String batchId,
    required String relativePath,
  }) {
    final normalized = DownloadFilePathService.normalizeRelativePath(
      relativePath,
    );
    return _serialize(() async {
      final batches = await _readRaw();
      var changed = false;
      final updated = <PendingTranscodeBatch>[];
      for (final batch in batches) {
        if (batch.id != batchId) {
          updated.add(batch);
          continue;
        }
        final entries = batch.entries
            .where(
              (entry) =>
                  DownloadFilePathService.normalizeRelativePath(
                    entry.relativePath,
                  ) !=
                  normalized,
            )
            .toList();
        if (entries.length != batch.entries.length) changed = true;
        if (entries.isNotEmpty) {
          updated.add(
            batch.copyWith(entries: entries, updatedAt: DateTime.now()),
          );
        } else {
          changed = true;
        }
      }
      if (changed) await _write(updated);
    });
  }

  Future<void> removeBatches(Iterable<String> batchIds) {
    final ids = batchIds.toSet();
    if (ids.isEmpty) return Future<void>.value();
    return _serialize(() async {
      final batches = await _readRaw();
      final remaining = batches
          .where((batch) => !ids.contains(batch.id))
          .toList();
      if (remaining.length != batches.length) {
        await _write(remaining);
      }
    });
  }
}
