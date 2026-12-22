import '../models/download_task.dart';
import '../services/download_file_path_service.dart';
import '../services/transcode_marker_service.dart';
import 'file_tree_utils.dart';

/// Keeps the pre-transcode size next to the actual on-disk size so an
/// in-place conversion does not look like the file simply shrank by itself.
class TranscodeSizeDisplay {
  const TranscodeSizeDisplay({
    required this.originalBytes,
    required this.currentBytes,
  });

  final int? originalBytes;
  final int? currentBytes;

  factory TranscodeSizeDisplay.forFile({
    required int? metadataBytes,
    required int? resolvedBytes,
    TranscodeMarkerEntry? marker,
  }) {
    if (marker != null) {
      final current = marker.size > 0 ? marker.size : resolvedBytes;
      // Server metadata is the authoritative original size. Only when it is
      // unavailable does the marker serve as a fallback, and an old marker
      // that recorded a compressed intermediate as "original" is ignored.
      final metadataOriginal = _positive(metadataBytes);
      final markerOriginal = _positive(marker.originalSize);
      final original =
          metadataOriginal ??
          (markerOriginal != null &&
                  (current == null || markerOriginal >= current)
              ? markerOriginal
              : current);
      return TranscodeSizeDisplay(
        originalBytes: original,
        currentBytes: current,
      );
    }
    return TranscodeSizeDisplay(
      originalBytes: resolvedBytes ?? metadataBytes,
      currentBytes: resolvedBytes ?? metadataBytes,
    );
  }

  factory TranscodeSizeDisplay.forTasks({
    required Iterable<DownloadTask> tasks,
    required Map<String, TranscodeMarkerEntry> markers,
    Map<String, dynamic>? workMetadata,
  }) {
    final metadataSizes = originalSizesFromWorkMetadata(workMetadata);
    var original = 0;
    var current = 0;
    for (final task in tasks) {
      final taskPath = DownloadFilePathService.normalizeRelativePath(
        task.fileName,
      );
      final marker =
          markers[TranscodeMarkerService.normalizeRelativePath(task.fileName)];
      if (marker != null) {
        final markerOriginal = _positive(marker.originalSize);
        original +=
            metadataSizes[taskPath] ??
            (markerOriginal != null && markerOriginal >= marker.size
                ? markerOriginal
                : marker.size);
        current += marker.size;
      } else {
        final size = task.totalBytes ?? 0;
        original += size;
        current += size;
      }
    }
    return TranscodeSizeDisplay(originalBytes: original, currentBytes: current);
  }

  /// Original server-side sizes by work-relative path, from work_metadata.
  static Map<String, int> originalSizesFromWorkMetadata(
    Map<String, dynamic>? metadata,
  ) {
    final children = metadata?['children'];
    return originalSizesFromFileTree(
      children is List ? List<dynamic>.from(children) : null,
    );
  }

  /// Original server-side sizes by work-relative path, from the original
  /// file tree saved before any local transcoding.
  static Map<String, int> originalSizesFromFileTree(List<dynamic>? items) {
    final result = <String, int>{};
    if (items == null) return result;

    void visit(List<dynamic> items, String parentPath) {
      for (final item in items) {
        if (FileTreeUtils.isFolder(item)) {
          final folderPath = DownloadFilePathService.localRelativePathForItem(
            item,
            parentPath,
          );
          final nested = FileTreeUtils.childrenOf(item);
          if (nested != null) visit(nested, folderPath);
          continue;
        }
        final size = FileTreeUtils.property(item, 'size');
        if (size is! int || size <= 0) continue;
        final relativePath = DownloadFilePathService.localRelativePathForItem(
          item,
          parentPath,
        );
        result[DownloadFilePathService.normalizeRelativePath(relativePath)] =
            size;
      }
    }

    visit(items, '');
    return result;
  }

  String label(String Function(int) format) {
    final original = originalBytes;
    final current = currentBytes;
    if (current == null || current < 0) {
      return original == null || original <= 0 ? '' : format(original);
    }
    if (original != null && original > 0 && original != current) {
      return '${format(original)} → ${format(current)}';
    }
    return format(current);
  }

  /// Space-free variant for narrow cards.
  String compactLabel(String Function(int) format) =>
      label(format).replaceAll(' ', '');
}

int? _positive(int? value) => value != null && value > 0 ? value : null;
