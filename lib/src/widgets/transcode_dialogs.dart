import 'dart:io';

import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../models/transcode_format.dart';
import '../services/audio_transcode_service.dart';
import '../services/download_file_path_service.dart';

/// Lets the user pick a target transcoding format. Returns null when cancelled.
Future<TranscodeFormat?> showTranscodeFormatPickerDialog(
  BuildContext context, {
  TranscodeFormat initial = TranscodeFormat.flac,
}) {
  final selected = TranscodeFormat.targets.contains(initial)
      ? initial
      : TranscodeFormat.flac;
  return showDialog<TranscodeFormat>(
    context: context,
    builder: (dialogContext) {
      final dialogL10n = S.of(dialogContext);
      return AlertDialog(
        title: Text(dialogL10n.transcodeSelectFormat),
        contentPadding: const EdgeInsets.symmetric(vertical: 8),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final format in TranscodeFormat.targets)
              SimpleDialogOption(
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
                onPressed: () => Navigator.of(dialogContext).pop(format),
                child: Row(
                  children: [
                    Icon(
                      format == selected
                          ? Icons.radio_button_checked
                          : Icons.radio_button_unchecked,
                      size: 20,
                      color: Theme.of(dialogContext).colorScheme.primary,
                    ),
                    const SizedBox(width: 12),
                    Text(format.displayName),
                  ],
                ),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(dialogL10n.cancel),
          ),
        ],
      );
    },
  );
}

/// Runs an in-place transcoding batch inside a modal progress dialog and
/// returns the summary. The original file names never change.
class TranscodeProgressDialog extends StatefulWidget {
  const TranscodeProgressDialog({
    super.key,
    required this.workDir,
    required this.relativePaths,
    required this.format,
  });

  final Directory workDir;
  final List<String> relativePaths;
  final TranscodeFormat format;

  static Future<TranscodeBatchSummary?> show(
    BuildContext context, {
    required Directory workDir,
    required List<String> relativePaths,
    required TranscodeFormat format,
  }) {
    return showDialog<TranscodeBatchSummary>(
      context: context,
      barrierDismissible: false,
      builder: (_) => TranscodeProgressDialog(
        workDir: workDir,
        relativePaths: relativePaths,
        format: format,
      ),
    );
  }

  @override
  State<TranscodeProgressDialog> createState() =>
      _TranscodeProgressDialogState();
}

class _TranscodeProgressDialogState extends State<TranscodeProgressDialog> {
  bool _started = false;
  int _completed = 0;
  int _successCount = 0;
  int _failureCount = 0;
  String? _lastError;
  String? _currentFile;
  double? _progress;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _run() async {
    if (_started) return;
    _started = true;

    final total = widget.relativePaths.length;
    for (var index = 0; index < total; index++) {
      if (!mounted) return;
      final relativePath = widget.relativePaths[index];
      setState(() {
        _currentFile = relativePath;
        _progress = null;
      });
      final filePath = DownloadFilePathService.localPathForRelativePath(
        rootPath: widget.workDir.path,
        relativePath: relativePath,
      );
      final result = await AudioTranscodeService.instance.transcodeFileInPlace(
        workDir: widget.workDir,
        relativePath: relativePath,
        filePath: filePath,
        format: widget.format,
        onProgress: (progress) {
          if (!mounted) return;
          setState(() => _progress = progress);
        },
      );
      if (result.success) {
        _successCount++;
      } else {
        _failureCount++;
        _lastError = result.detail ?? result.error?.name;
      }
      _completed = index + 1;
      if (mounted) setState(() {});
    }

    if (!mounted) return;
    Navigator.of(context).pop(
      TranscodeBatchSummary(
        total: total,
        successCount: _successCount,
        failureCount: _failureCount,
        lastError: _lastError,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = S.of(context);
    final total = widget.relativePaths.length;
    final current = _completed < total ? _completed + 1 : total;
    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(l10n.transcodeInProgress),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${widget.format.displayName} · $current / $total'),
            const SizedBox(height: 8),
            if (_currentFile != null)
              Text(
                _currentFile!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            const SizedBox(height: 16),
            LinearProgressIndicator(value: _progress),
          ],
        ),
      ),
    );
  }
}
