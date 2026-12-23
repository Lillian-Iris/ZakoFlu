import 'transcode_format.dart';

enum PendingTranscodeSource { manual, auto }

enum PendingTranscodeEntryStatus { pending, completed, failed }

class PendingTranscodeEntry {
  const PendingTranscodeEntry({
    required this.relativePath,
    this.originalSize,
    this.status = PendingTranscodeEntryStatus.pending,
    this.error,
  });

  final String relativePath;
  final int? originalSize;
  final PendingTranscodeEntryStatus status;
  final String? error;

  bool get isCompleted =>
      status == PendingTranscodeEntryStatus.completed;

  PendingTranscodeEntry copyWith({
    String? relativePath,
    int? originalSize,
    PendingTranscodeEntryStatus? status,
    String? error,
    bool clearError = false,
  }) {
    return PendingTranscodeEntry(
      relativePath: relativePath ?? this.relativePath,
      originalSize: originalSize ?? this.originalSize,
      status: status ?? this.status,
      error: clearError ? null : (error ?? this.error),
    );
  }

  Map<String, dynamic> toJson() => {
        'relativePath': relativePath,
        if (originalSize != null) 'originalSize': originalSize,
        'status': status.name,
        if (error != null) 'error': error,
      };

  static PendingTranscodeEntry? fromJson(dynamic json) {
    if (json is! Map) return null;
    final relativePath = json['relativePath'];
    if (relativePath is! String || relativePath.isEmpty) return null;
    final statusValue = json['status'];
    final status = PendingTranscodeEntryStatus.values.firstWhere(
      (value) => value.name == statusValue,
      orElse: () => PendingTranscodeEntryStatus.pending,
    );
    return PendingTranscodeEntry(
      relativePath: relativePath,
      originalSize:
          json['originalSize'] is int ? json['originalSize'] as int : null,
      status: status,
      error: json['error'] is String ? json['error'] as String : null,
    );
  }
}

class PendingTranscodeBatch {
  const PendingTranscodeBatch({
    required this.id,
    required this.source,
    required this.format,
    required this.workDir,
    this.downloadTaskId,
    required this.entries,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final PendingTranscodeSource source;
  final TranscodeFormat format;
  final String workDir;

  /// Download task that owns this batch when [source] is
  /// [PendingTranscodeSource.auto].
  final String? downloadTaskId;
  final List<PendingTranscodeEntry> entries;
  final DateTime createdAt;
  final DateTime updatedAt;

  Iterable<PendingTranscodeEntry> get remainingEntries =>
      entries.where((entry) => !entry.isCompleted);

  int get remainingCount => remainingEntries.length;

  PendingTranscodeBatch copyWith({
    String? id,
    PendingTranscodeSource? source,
    TranscodeFormat? format,
    String? workDir,
    String? downloadTaskId,
    List<PendingTranscodeEntry>? entries,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return PendingTranscodeBatch(
      id: id ?? this.id,
      source: source ?? this.source,
      format: format ?? this.format,
      workDir: workDir ?? this.workDir,
      downloadTaskId: downloadTaskId ?? this.downloadTaskId,
      entries: entries ?? this.entries,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'source': source.name,
        'format': format.value,
        'workDir': workDir,
        if (downloadTaskId != null) 'downloadTaskId': downloadTaskId,
        'entries': entries.map((entry) => entry.toJson()).toList(),
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
      };

  static PendingTranscodeBatch? fromJson(dynamic json) {
    if (json is! Map) return null;
    final id = json['id'];
    final workDir = json['workDir'];
    if (id is! String || id.isEmpty || workDir is! String || workDir.isEmpty) {
      return null;
    }
    final source = PendingTranscodeSource.values.firstWhere(
      (value) => value.name == json['source'],
      orElse: () => PendingTranscodeSource.manual,
    );
    final format = TranscodeFormat.fromValue(json['format']?.toString());
    if (!format.isEnabled) return null;
    final rawEntries = json['entries'];
    if (rawEntries is! List) return null;
    final entries = <PendingTranscodeEntry>[];
    for (final raw in rawEntries) {
      final entry = PendingTranscodeEntry.fromJson(raw);
      if (entry != null) entries.add(entry);
    }
    if (entries.isEmpty) return null;
    final createdAt = DateTime.tryParse(json['createdAt']?.toString() ?? '');
    final updatedAt = DateTime.tryParse(json['updatedAt']?.toString() ?? '');
    return PendingTranscodeBatch(
      id: id,
      source: source,
      format: format,
      workDir: workDir,
      downloadTaskId: json['downloadTaskId'] is String
          ? json['downloadTaskId'] as String
          : null,
      entries: entries,
      createdAt: createdAt ?? DateTime.fromMillisecondsSinceEpoch(0),
      updatedAt: updatedAt ?? createdAt ?? DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}
