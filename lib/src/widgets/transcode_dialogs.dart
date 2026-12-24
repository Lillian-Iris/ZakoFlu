import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../models/transcode_format.dart';
import '../models/transcode_task.dart';
import '../services/audio_transcode_service.dart';
import '../services/transcode_task_manager.dart';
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
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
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

/// Result of the manual transcode dialog. [hidden] means the dialog was
/// dismissed while the batch continued in the background.
class TranscodeDialogResult {
  const TranscodeDialogResult._({required this.hidden, this.summary});

  const TranscodeDialogResult.hidden() : this._(hidden: true);

  const TranscodeDialogResult.completed(TranscodeBatchSummary summary)
    : this._(hidden: false, summary: summary);

  final bool hidden;
  final TranscodeBatchSummary? summary;
}

/// Starts a manual in-place transcode batch and shows its progress dialog.
///
/// The batch is owned by [TranscodeTaskManager], not by the dialog. Hiding the
/// dialog therefore leaves the work running in the background.
class TranscodeProgressDialog extends StatefulWidget {
  const TranscodeProgressDialog({
    super.key,
    required this.handle,
    required this.format,
    this.manager,
  });

  final TranscodeBatchHandle handle;
  final TranscodeFormat format;
  final TranscodeTaskManager? manager;

  static Future<TranscodeDialogResult> show(
    BuildContext context, {
    required Directory workDir,
    required List<String> relativePaths,
    required TranscodeFormat format,
    Map<String, int> originalSizes = const {},
    String? resumeBatchId,
    TranscodeTaskManager? manager,
  }) async {
    final tasks = manager ?? TranscodeTaskManager.instance;
    if (!context.mounted) return const TranscodeDialogResult.hidden();
    final handle = await tasks.startManualBatch(
      workDir: workDir,
      relativePaths: relativePaths,
      format: format,
      originalSizes: originalSizes,
      resumeBatchId: resumeBatchId,
    );
    if (!context.mounted) return const TranscodeDialogResult.hidden();
    final result = await showDialog<TranscodeDialogResult>(
      context: context,
      barrierDismissible: false,
      builder: (_) => TranscodeProgressDialog(
        handle: handle,
        format: format,
        manager: tasks,
      ),
    );
    return result ?? const TranscodeDialogResult.hidden();
  }

  @override
  State<TranscodeProgressDialog> createState() =>
      _TranscodeProgressDialogState();
}

class _TranscodeProgressDialogState extends State<TranscodeProgressDialog> {
  late final TranscodeTaskManager _manager =
      widget.manager ?? TranscodeTaskManager.instance;
  TranscodeBatchInfo? _lastInfo;

  @override
  void initState() {
    super.initState();
    _lastInfo = _manager.batchInfo(widget.handle.batchId);
    _manager.addListener(_onManagerChanged);
    unawaited(_watchBatch());
  }

  @override
  void dispose() {
    _manager.removeListener(_onManagerChanged);
    super.dispose();
  }

  void _onManagerChanged() {
    if (!mounted) return;
    final info = _manager.batchInfo(widget.handle.batchId);
    setState(() {
      if (info != null) _lastInfo = info;
    });
  }

  Future<void> _watchBatch() async {
    final summary = await widget.handle.completion;
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Navigator.of(context).pop(TranscodeDialogResult.completed(summary));
    });
  }

  void _requestCancel() {
    final info = _manager.batchInfo(widget.handle.batchId);
    if (info?.cancelling ?? false) return;
    _manager.cancelBatch(widget.handle.batchId);
  }

  void _hide() {
    Navigator.of(context).pop(const TranscodeDialogResult.hidden());
  }

  double _overallProgress(TranscodeBatchInfo? info) {
    if (info == null) return 0;
    if (info.total <= 0) return 1;
    var value = info.finished.toDouble();
    for (final task in info.tasks) {
      value += task.progress.clamp(0.0, 1.0);
    }
    return (value / info.total).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = S.of(context);
    final info = _manager.batchInfo(widget.handle.batchId) ?? _lastInfo;
    final total = info?.total ?? 0;
    final completed = info?.finished ?? 0;
    final activeTasks = (info?.tasks ?? const <ActiveTranscodeTask>[])
        .where((task) => task.stage == TranscodeTaskStage.running)
        .toList();
    final cancelling = info?.cancelling ?? false;

    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(l10n.transcodeInProgress),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${widget.format.displayName} · $completed / $total'),
            const SizedBox(height: 8),
            for (final task in activeTasks) ...[
              Text(
                '${(task.progress * 100).toStringAsFixed(0)}%  '
                '${task.relativePath}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 4),
              LinearProgressIndicator(
                value: task.progress,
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
              value: _overallProgress(info),
              borderRadius: BorderRadius.circular(4),
            ),
          ],
        ),
        actions: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              FilledButton(onPressed: _hide, child: Text(l10n.transcodeHide)),
              TextButton(
                onPressed: cancelling ? null : _requestCancel,
                child: Text(
                  cancelling ? l10n.transcodeCancelling : l10n.cancel,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
