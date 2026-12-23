import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../models/pending_transcode.dart';
import '../models/transcode_format.dart';
import '../services/audio_transcode_service.dart';
import '../services/download_file_path_service.dart';
import '../services/log_service.dart';
import '../services/pending_transcode_store.dart';
import '../utils/transcode_format_label.dart';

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
    builder: (_) => _TranscodeFormatPickerDialog(initial: selected),
  );
}

class _TranscodeFormatPickerDialog extends StatefulWidget {
  const _TranscodeFormatPickerDialog({required this.initial});

  final TranscodeFormat initial;

  @override
  State<_TranscodeFormatPickerDialog> createState() =>
      _TranscodeFormatPickerDialogState();
}

class _TranscodeFormatPickerDialogState
    extends State<_TranscodeFormatPickerDialog> {
  late TranscodeFormat _selected = widget.initial;

  @override
  Widget build(BuildContext context) {
    final dialogL10n = S.of(context);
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
              onPressed: () => setState(() => _selected = format),
              child: Row(
                children: [
                  Icon(
                    format == _selected
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                    size: 20,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(width: 12),
                  Text(transcodeFormatOptionLabel(dialogL10n, format)),
                ],
              ),
            ),
        ],
      ),
      actionsPadding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
      actions: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            FilledButton(
              onPressed: () => Navigator.of(context).pop(_selected),
              child: Text(dialogL10n.confirm),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(dialogL10n.cancel),
            ),
          ],
        ),
      ],
    );
  }
}

/// Runs an in-place transcoding batch inside a modal progress dialog and
/// returns the summary. The original file names never change.
class TranscodeProgressDialog extends StatefulWidget {
  const TranscodeProgressDialog({
    super.key,
    required this.workDir,
    required this.relativePaths,
    required this.format,
    this.originalSizes = const {},
    this.batchId,
  });

  final Directory workDir;
  final List<String> relativePaths;
  final TranscodeFormat format;
  final Map<String, int> originalSizes;
  final String? batchId;

  static Future<TranscodeBatchSummary?> show(
    BuildContext context, {
    required Directory workDir,
    required List<String> relativePaths,
    required TranscodeFormat format,
    Map<String, int> originalSizes = const {},
    String? resumeBatchId,
  }) async {
    var batchId = resumeBatchId;
    if (batchId == null && relativePaths.isNotEmpty) {
      try {
        batchId = await PendingTranscodeStore.instance.createManualBatch(
          workDir: workDir.path,
          format: format,
          relativePaths: relativePaths,
          originalSizes: originalSizes,
        );
        LogService.instance.info(
          '[Transcode] 已保存待转任务: ${relativePaths.length} 个文件 -> '
          '${format.displayName}',
          tag: 'Transcode',
        );
      } catch (e) {
        LogService.instance.warning(
          '[Transcode] 保存待转任务失败: $e',
          tag: 'Transcode',
        );
      }
    }
    if (!context.mounted) return null;
    return showDialog<TranscodeBatchSummary>(
      context: context,
      barrierDismissible: false,
      builder: (_) => TranscodeProgressDialog(
        workDir: workDir,
        relativePaths: relativePaths,
        format: format,
        originalSizes: originalSizes,
        batchId: batchId,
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
  final Map<String, double> _inFlightProgress = {};
  double _progress = 0;
  final TranscodeCancelToken _cancelToken = TranscodeCancelToken();
  bool _cancelling = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _run() async {
    if (_started) return;
    _started = true;

    final total = widget.relativePaths.length;
    final concurrency =
        AudioTranscodeService.maxConcurrentForFormat(widget.format);
    final batchId = widget.batchId;
    var nextIndex = 0;
    LogService.instance.info(
      '[Transcode] 开始批量转码: ${widget.format.displayName}, '
      '$total 个文件, 并发 $concurrency',
      tag: 'Transcode',
    );

    Future<void> worker() async {
      while (mounted && !_cancelToken.isCancelled) {
        if (nextIndex >= total) return;
        final relativePath = widget.relativePaths[nextIndex++];
        if (!mounted) return;
        setState(() {
          _inFlightProgress[relativePath] = 0;
          _progress = _overallProgress(total);
        });
        final filePath = DownloadFilePathService.localPathForRelativePath(
          rootPath: widget.workDir.path,
          relativePath: relativePath,
        );
        TranscodeResult result;
        try {
          result = await AudioTranscodeService.instance.transcodeFileInPlace(
            workDir: widget.workDir,
            relativePath: relativePath,
            filePath: filePath,
            format: widget.format,
            originalSizeHint: widget.originalSizes[
                DownloadFilePathService.normalizeRelativePath(relativePath)],
            cancelToken: _cancelToken,
            onProgress: (progress) {
              if (!mounted) return;
              if (!_inFlightProgress.containsKey(relativePath)) return;
              final previous = _inFlightProgress[relativePath] ?? 0;
              final next = progress.clamp(0.0, 1.0);
              if (next <= previous) return;
              setState(() {
                _inFlightProgress[relativePath] = next;
                _progress = _overallProgress(total);
              });
            },
          );
        } catch (e) {
          // Keep the batch going even if one file hits an unexpected error.
          result = TranscodeResult.failure(
            TranscodeError.encodeFailed,
            detail: '$e',
          );
        }
        final wasCancelled =
            _cancelToken.isCancelled || result.error == TranscodeError.cancelled;
        if (batchId != null && !wasCancelled) {
          try {
            await PendingTranscodeStore.instance.updateEntryStatus(
              batchId: batchId,
              relativePath: relativePath,
              status: result.success
                  ? PendingTranscodeEntryStatus.completed
                  : PendingTranscodeEntryStatus.failed,
              error: result.success
                  ? null
                  : (result.detail ?? result.error?.name),
            );
          } catch (e) {
            LogService.instance.warning(
              '[Transcode] 更新待恢复任务状态失败: $e',
              tag: 'Transcode',
            );
          }
        }
        if (!mounted) return;
        setState(() {
          _inFlightProgress.remove(relativePath);
          if (!wasCancelled) {
            if (result.success) {
              _successCount++;
            } else {
              _failureCount++;
              _lastError = result.detail ?? result.error?.name;
            }
            _completed++;
          }
          _progress = _overallProgress(total);
        });
        if (wasCancelled) return;
      }
    }

    final workerCount = math.min(concurrency, total);
    await Future.wait([
      for (var i = 0; i < workerCount; i++) worker(),
    ]);
    if (!mounted) return;

    final cancelled = _cancelToken.isCancelled;
    if (batchId != null) {
      try {
        await PendingTranscodeStore.instance.removeBatch(batchId);
      } catch (e) {
        LogService.instance.warning(
          '[Transcode] 清除待恢复任务失败: $e',
          tag: 'Transcode',
        );
      }
    }
    LogService.instance.info(
      cancelled
          ? '[Transcode] 批量转码已取消: 成功 $_successCount, 失败 $_failureCount'
          : '[Transcode] 批量转码完成: 总 $total, 成功 $_successCount, '
              '失败 $_failureCount'
              '${_lastError == null ? '' : ', 最后错误: $_lastError'}',
      tag: 'Transcode',
    );
    if (!mounted) return;
    Navigator.of(context).pop(
      TranscodeBatchSummary(
        total: total,
        successCount: _successCount,
        failureCount: _failureCount,
        lastError: _lastError,
        cancelled: _cancelToken.isCancelled,
      ),
    );
  }

  /// Batch progress: finished files count as 1, in-flight files contribute
  /// their own encoder progress. The value only moves forward.
  double _overallProgress(int total) {
    if (total <= 0) return 1;
    var value = _completed.toDouble();
    for (final progress in _inFlightProgress.values) {
      value += progress.clamp(0.0, 1.0);
    }
    final overall = value / total;
    if (overall < _progress) return _progress;
    return overall.clamp(0.0, 1.0);
  }

  void _requestCancel() {
    if (_cancelling) return;
    setState(() => _cancelling = true);
    LogService.instance.info('[Transcode] 用户取消批量转码', tag: 'Transcode');
    _cancelToken.cancel();
    final batchId = widget.batchId;
    if (batchId != null) {
      unawaited(
        PendingTranscodeStore.instance.removeBatch(batchId).catchError((Object e) {
          LogService.instance.warning(
            '[Transcode] 清除取消任务失败: $e',
            tag: 'Transcode',
          );
        }),
      );
    }
  }

  @override
  void dispose() {
    _cancelToken.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = S.of(context);
    final total = widget.relativePaths.length;
    final activeProgress = _inFlightProgress.entries.toList();
    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(l10n.transcodeInProgress),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${widget.format.displayName} · $_completed / $total'),
            const SizedBox(height: 8),
            for (final entry in activeProgress) ...[
              Text(
                '${(entry.value * 100).toStringAsFixed(0)}%  ${entry.key}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 4),
              LinearProgressIndicator(
                value: entry.value,
                borderRadius: BorderRadius.circular(4),
              ),
              const SizedBox(height: 10),
            ],
            const SizedBox(height: 16),
            Text(
              l10n.transcodeOverallProgress,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: _progress,
              borderRadius: BorderRadius.circular(4),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: _cancelling ? null : _requestCancel,
            child: Text(
              _cancelling ? l10n.transcodeCancelling : l10n.cancel,
            ),
          ),
        ],
      ),
    );
  }
}
