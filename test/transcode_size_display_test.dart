import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/services/file_size_resolver.dart';
import 'package:kikoeru_flutter/src/services/transcode_marker_service.dart';
import 'package:kikoeru_flutter/src/utils/transcode_size_display.dart';

TranscodeMarkerEntry _entry({required int size, int? originalSize}) {
  return TranscodeMarkerEntry(
    codec: 'flac',
    size: size,
    originalSize: originalSize,
    convertedAt: DateTime(2024),
  );
}

DownloadTask _task(String fileName, int? totalBytes) {
  return DownloadTask(
    id: fileName,
    workId: 1,
    workTitle: 'work',
    fileName: fileName,
    downloadUrl: 'https://example.test/file',
    totalBytes: totalBytes,
    status: DownloadStatus.completed,
    createdAt: DateTime(2024),
    completedAt: DateTime(2024),
  );
}

void main() {
  test('file row shows original metadata size before the actual size', () {
    final display = TranscodeSizeDisplay.forFile(
      metadataBytes: 5 * 1024 * 1024,
      resolvedBytes: 5 * 1024 * 1024,
      marker: _entry(size: 2 * 1024 * 1024, originalSize: 5 * 1024 * 1024),
    );

    expect(display.label(FileSizeResolver.formatBytes), '5.00 MB → 2.00 MB');
  });

  test('old marker without originalSize falls back to metadata size', () {
    final display = TranscodeSizeDisplay.forFile(
      metadataBytes: 4 * 1024 * 1024,
      resolvedBytes: 4 * 1024 * 1024,
      marker: _entry(size: 1024 * 1024),
    );

    expect(display.label(FileSizeResolver.formatBytes), '4.00 MB → 1.00 MB');
  });

  test('metadata original wins over a smaller marker originalSize', () {
    final display = TranscodeSizeDisplay.forFile(
      metadataBytes: 6 * 1024 * 1024,
      resolvedBytes: 6 * 1024 * 1024,
      marker: _entry(
        size: 3 * 1024 * 1024,
        // Simulates a WAV that was previously converted to AAC and then FLAC:
        // the marker only remembers the AAC source size.
        originalSize: 1024 * 1024,
      ),
    );

    expect(display.originalBytes, 6 * 1024 * 1024);
    expect(display.currentBytes, 3 * 1024 * 1024);
    expect(display.label(FileSizeResolver.formatBytes), '6.00 MB → 3.00 MB');
    expect(
      display.compactLabel(FileSizeResolver.formatBytes),
      '6.00MB→3.00MB',
    );
  });

  test('authoritative metadata is shown even when conversion grew the file',
      () {
    final display = TranscodeSizeDisplay.forFile(
      metadataBytes: 1024 * 1024,
      resolvedBytes: 1024 * 1024,
      marker: _entry(
        size: 3 * 1024 * 1024,
        originalSize: 1024 * 1024,
      ),
    );

    expect(display.originalBytes, 1024 * 1024);
    expect(display.currentBytes, 3 * 1024 * 1024);
    expect(display.label(FileSizeResolver.formatBytes), '1.00 MB → 3.00 MB');
  });

  test('without metadata a smaller marker original is not presented as truth',
      () {
    final display = TranscodeSizeDisplay.forFile(
      metadataBytes: null,
      resolvedBytes: 3 * 1024 * 1024,
      marker: _entry(
        size: 3 * 1024 * 1024,
        originalSize: 1024 * 1024,
      ),
    );

    expect(display.originalBytes, 3 * 1024 * 1024);
    expect(display.currentBytes, 3 * 1024 * 1024);
    expect(display.label(FileSizeResolver.formatBytes), '3.00 MB');
  });

  test(
    'downloaded card totals account for manual and automatic transcodes',
    () {
      final tasks = [
        // Manual transcode: task still records the original server size.
        _task('a.wav', 5 * 1024 * 1024),
        // Auto transcode: task already records the converted size.
        _task('disc/b.wav', 2 * 1024 * 1024),
        // Untouched file.
        _task('c.wav', 1024 * 1024),
      ];
      final markers = {
        'a.wav': _entry(size: 2 * 1024 * 1024, originalSize: 5 * 1024 * 1024),
        'disc/b.wav': _entry(
          size: 2 * 1024 * 1024,
          originalSize: 8 * 1024 * 1024,
        ),
      };

      final display = TranscodeSizeDisplay.forTasks(
        tasks: tasks,
        markers: markers,
      );

      expect(display.originalBytes, 14 * 1024 * 1024);
      expect(display.currentBytes, 5 * 1024 * 1024);
      expect(display.label(FileSizeResolver.formatBytes), '14.00 MB → 5.00 MB');
    },
  );

  test('untranscoded or same-size files keep a single size', () {
    final noMarker = TranscodeSizeDisplay.forFile(
      metadataBytes: 2 * 1024 * 1024,
      resolvedBytes: 2 * 1024 * 1024,
    );
    final sameSize = TranscodeSizeDisplay.forTasks(
      tasks: [_task('a.wav', 2 * 1024 * 1024)],
      markers: {
        'a.wav': _entry(size: 2 * 1024 * 1024, originalSize: 2 * 1024 * 1024),
      },
    );

    const format = FileSizeResolver.formatBytes;
    expect(noMarker.label(format), '2.00 MB');
    expect(sameSize.label(format), '2.00 MB');
  });

  test('downloaded card uses work metadata original sizes', () {
    final display = TranscodeSizeDisplay.forTasks(
      tasks: [_task('disc/a.wav', 1024 * 1024)],
      markers: {
        'disc/a.wav': _entry(
          size: 3 * 1024 * 1024,
          originalSize: 1024 * 1024,
        ),
      },
      workMetadata: {
        'children': [
          {
            'type': 'folder',
            'title': 'disc',
            'children': [
              {
                'type': 'file',
                'title': 'a.wav',
                'localRelativePath': 'disc/a.wav',
                'size': 6 * 1024 * 1024,
              },
            ],
          },
        ],
      },
    );

    expect(display.originalBytes, 6 * 1024 * 1024);
    expect(display.currentBytes, 3 * 1024 * 1024);
    expect(display.label(FileSizeResolver.formatBytes), '6.00 MB → 3.00 MB');
  });
}
