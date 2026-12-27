import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/transcode_format.dart';
import 'log_service.dart';

/// A single transcoded file record stored in the work marker file.
class TranscodeMarkerEntry {
  const TranscodeMarkerEntry({
    required this.codec,
    required this.size,
    this.originalSize,
    required this.convertedAt,
  });

  /// Actual codec of the file content (flac / opus / aac).
  final String codec;

  /// File size after conversion. Used to detect a modified / replaced file.
  final int size;

  /// Best known original file size, preserved across re-conversions when a
  /// matching marker already exists.
  final int? originalSize;

  final DateTime convertedAt;

  TranscodeFormat get format => TranscodeFormat.fromValue(codec);

  Map<String, dynamic> toJson() => {
    'codec': codec,
    'size': size,
    if (originalSize != null) 'originalSize': originalSize,
    'convertedAt': convertedAt.toIso8601String(),
  };

  static TranscodeMarkerEntry? fromJson(dynamic json) {
    if (json is! Map) return null;
    final codec = json['codec'];
    final size = json['size'];
    final convertedAt = json['convertedAt'];
    if (codec is! String || codec.isEmpty || size is! int) return null;
    final parsedTime = convertedAt is String
        ? DateTime.tryParse(convertedAt)
        : null;
    return TranscodeMarkerEntry(
      codec: codec,
      size: size,
      originalSize: json['originalSize'] is int
          ? json['originalSize'] as int
          : null,
      convertedAt: parsedTime ?? DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}

/// Reads and writes `<workDir>/.zakoflu_transcode.json`.
///
/// The marker lives in the work directory root and starts with a dot, so the
/// existing metadata/file scanners (`LocalWorkMetadataService` skips dot
/// files, including `OfflineLocalFileScanner` and `_syncFileTreeWithDisk`)
/// ignore it automatically. Recognition logic never needs to learn about it.
class TranscodeMarkerService {
  TranscodeMarkerService._();

  static final TranscodeMarkerService instance = TranscodeMarkerService._();

  static const String markerFileName = '.zakoflu_transcode.json';
  static const int _schemaVersion = 1;

  final LogService _log = LogService.instance;
  Future<void> _writeTail = Future<void>.value();

  Future<T> _serializeWrite<T>(Future<T> Function() action) async {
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

  File markerFile(Directory workDir) =>
      File(p.join(workDir.path, markerFileName));

  /// Normalizes a work-relative path to forward slashes for JSON keys.
  static String normalizeRelativePath(String relativePath) {
    var normalized = relativePath.replaceAll('\\', '/');
    while (normalized.startsWith('./')) {
      normalized = normalized.substring(2);
    }
    return normalized;
  }

  /// Whether every requested WAV has a marker whose recorded size still
  /// matches the file on disk.
  static bool coversAll(
    Iterable<String> relativePaths,
    Map<String, TranscodeMarkerEntry> markers,
  ) => relativePaths.every(
    (relativePath) => markers.containsKey(normalizeRelativePath(relativePath)),
  );

  /// Keeps the original WAV size when a file that already has a matching
  /// marker is converted again (for example AAC -> FLAC). A stale marker for
  /// a different file must not donate its original size.
  static int? carriedOriginalSize(
    TranscodeMarkerEntry? existing, {
    required int sourceSize,
  }) {
    if (existing == null || existing.size != sourceSize) return null;
    return existing.originalSize;
  }

  /// Reads raw entries (without validating against the disk file).
  Future<Map<String, TranscodeMarkerEntry>> read(Directory workDir) async {
    final file = markerFile(workDir);
    if (!await file.exists()) return <String, TranscodeMarkerEntry>{};
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return <String, TranscodeMarkerEntry>{};
      final entries = decoded['entries'];
      if (entries is! Map) return <String, TranscodeMarkerEntry>{};
      final result = <String, TranscodeMarkerEntry>{};
      for (final entry in entries.entries) {
        final parsed = TranscodeMarkerEntry.fromJson(entry.value);
        if (parsed == null) continue;
        result[normalizeRelativePath(entry.key.toString())] = parsed;
      }
      return result;
    } catch (e) {
      _log.warning('[TranscodeMarker] 读取标记文件失败: $e', tag: 'Transcode');
      return <String, TranscodeMarkerEntry>{};
    }
  }

  /// Reads entries and keeps only those whose on-disk file still matches the
  /// recorded size. A modified or missing file is treated as not transcoded.
  Future<Map<String, TranscodeMarkerEntry>> readValidatedEntries(
    Directory workDir,
  ) async {
    final raw = await read(workDir);
    if (raw.isEmpty) return raw;
    final result = <String, TranscodeMarkerEntry>{};
    for (final entry in raw.entries) {
      final file = File(p.joinAll([workDir.path, ...entry.key.split('/')]));
      try {
        if (!await file.exists()) continue;
        if (await file.length() != entry.value.size) continue;
        result[entry.key] = entry.value;
      } catch (_) {
        // Ignore entries that cannot be checked.
      }
    }
    return result;
  }

  /// Returns the validated marker entry for [relativePath], or null.
  Future<TranscodeMarkerEntry?> entryFor(
    Directory workDir,
    String relativePath,
  ) async {
    final normalized = normalizeRelativePath(relativePath);
    final entries = await readValidatedEntries(workDir);
    return entries[normalized];
  }

  /// Records a successful in-place conversion.
  Future<void> markTranscoded(
    Directory workDir, {
    required String relativePath,
    required TranscodeFormat format,
    required int size,
    int? originalSize,
    DateTime? convertedAt,
  }) {
    return _serializeWrite(() async {
      final normalized = normalizeRelativePath(relativePath);
      final entries = await read(workDir);
      entries[normalized] = TranscodeMarkerEntry(
        codec: format.value,
        size: size,
        originalSize: originalSize,
        convertedAt: convertedAt ?? DateTime.now(),
      );
      await _write(workDir, entries);
    });
  }

  /// Removes the marker entry for a deleted file. Deletes the marker file
  /// itself once no entries remain.
  Future<void> removeEntry(Directory workDir, String relativePath) {
    return _serializeWrite(() async {
      final normalized = normalizeRelativePath(relativePath);
      final entries = await read(workDir);
      if (entries.remove(normalized) == null) return;
      if (entries.isEmpty) {
        final file = markerFile(workDir);
        try {
          if (await file.exists()) await file.delete();
        } catch (e) {
          _log.warning('[TranscodeMarker] 删除标记文件失败: $e', tag: 'Transcode');
        }
        return;
      }
      await _write(workDir, entries);
    });
  }

  Future<void> _write(
    Directory workDir,
    Map<String, TranscodeMarkerEntry> entries,
  ) async {
    final marker = markerFile(workDir);
    final tmp = File('${marker.path}.tmp');
    final payload = jsonEncode({
      'version': _schemaVersion,
      'entries': {
        for (final entry in entries.entries) entry.key: entry.value.toJson(),
      },
    });
    await tmp.writeAsString(payload, flush: true);
    try {
      await tmp.rename(marker.path);
    } on FileSystemException {
      // Windows cannot rename over an existing file.
      try {
        if (await marker.exists()) await marker.delete();
      } catch (_) {
        // Best-effort removal before the Windows rename fallback.
      }
      await tmp.rename(marker.path);
    }
  }
}
