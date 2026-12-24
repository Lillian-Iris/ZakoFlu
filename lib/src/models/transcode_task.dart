import 'package:path/path.dart' as p;

import 'pending_transcode.dart';
import 'transcode_format.dart';

enum TranscodeTaskStage { queued, running }

/// In-memory state of a transcode that is queued or currently running.
class ActiveTranscodeTask {
  const ActiveTranscodeTask({
    required this.id,
    required this.batchId,
    required this.source,
    required this.workDir,
    required this.relativePath,
    required this.format,
    required this.createdAt,
    this.originalSize,
    this.downloadTaskId,
    this.workTitle,
    this.progress = 0,
    this.stage = TranscodeTaskStage.queued,
    this.cancelling = false,
  });

  final String id;
  final String batchId;
  final PendingTranscodeSource source;
  final String workDir;
  final String relativePath;
  final TranscodeFormat format;
  final DateTime createdAt;
  final int? originalSize;
  final String? downloadTaskId;
  final String? workTitle;
  final double progress;
  final TranscodeTaskStage stage;
  final bool cancelling;

  String get fileName => p.basename(relativePath);

  ActiveTranscodeTask copyWith({
    double? progress,
    TranscodeTaskStage? stage,
    bool? cancelling,
  }) {
    return ActiveTranscodeTask(
      id: id,
      batchId: batchId,
      source: source,
      workDir: workDir,
      relativePath: relativePath,
      format: format,
      createdAt: createdAt,
      originalSize: originalSize,
      downloadTaskId: downloadTaskId,
      workTitle: workTitle,
      progress: progress ?? this.progress,
      stage: stage ?? this.stage,
      cancelling: cancelling ?? this.cancelling,
    );
  }
}

/// A failed transcode that is kept until the user retries or removes it.
class TranscodeFailure {
  const TranscodeFailure({
    required this.id,
    required this.source,
    required this.workDir,
    required this.relativePath,
    required this.format,
    required this.failedAt,
    this.originalSize,
    this.downloadTaskId,
    this.workTitle,
    this.errorCode,
    this.errorDetail,
  });

  final String id;
  final PendingTranscodeSource source;
  final String workDir;
  final String relativePath;
  final TranscodeFormat format;
  final DateTime failedAt;
  final int? originalSize;
  final String? downloadTaskId;
  final String? workTitle;
  final String? errorCode;
  final String? errorDetail;

  String get fileName => p.basename(relativePath);

  Map<String, dynamic> toJson() => {
    'id': id,
    'source': source.name,
    'workDir': workDir,
    'relativePath': relativePath,
    'format': format.value,
    'failedAt': failedAt.toIso8601String(),
    if (originalSize != null) 'originalSize': originalSize,
    if (downloadTaskId != null) 'downloadTaskId': downloadTaskId,
    if (workTitle != null) 'workTitle': workTitle,
    if (errorCode != null) 'errorCode': errorCode,
    if (errorDetail != null) 'errorDetail': errorDetail,
  };

  static TranscodeFailure? fromJson(dynamic json) {
    if (json is! Map) return null;
    final id = json['id'];
    final workDir = json['workDir'];
    final relativePath = json['relativePath'];
    if (id is! String ||
        id.isEmpty ||
        workDir is! String ||
        workDir.isEmpty ||
        relativePath is! String ||
        relativePath.isEmpty) {
      return null;
    }
    final source = PendingTranscodeSource.values.firstWhere(
      (value) => value.name == json['source'],
      orElse: () => PendingTranscodeSource.manual,
    );
    final format = TranscodeFormat.fromValue(json['format']?.toString());
    if (!format.isEnabled) return null;
    final failedAt = DateTime.tryParse(json['failedAt']?.toString() ?? '');
    return TranscodeFailure(
      id: id,
      source: source,
      workDir: workDir,
      relativePath: relativePath,
      format: format,
      failedAt: failedAt ?? DateTime.fromMillisecondsSinceEpoch(0),
      originalSize: json['originalSize'] is int
          ? json['originalSize'] as int
          : null,
      downloadTaskId: json['downloadTaskId'] is String
          ? json['downloadTaskId'] as String
          : null,
      workTitle: json['workTitle'] is String
          ? json['workTitle'] as String
          : null,
      errorCode: json['errorCode'] is String
          ? json['errorCode'] as String
          : null,
      errorDetail: json['errorDetail'] is String
          ? json['errorDetail'] as String
          : null,
    );
  }
}
