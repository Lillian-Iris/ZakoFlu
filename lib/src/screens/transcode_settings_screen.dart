import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/app_localizations.dart';
import '../models/pending_transcode.dart';
import '../models/transcode_format.dart';
import '../models/transcode_task.dart';
import '../providers/transcode_provider.dart';
import '../services/audio_transcode_service.dart';
import '../services/transcode_task_manager.dart';
import '../utils/transcode_format_label.dart';
import '../utils/ui_tokens.dart';
import '../widgets/radio_option_group.dart';
import '../widgets/settings_section.dart';

/// Settings page that combines the auto-transcode format choice with the live
/// and failed transcode task lists.
class TranscodeSettingsScreen extends ConsumerStatefulWidget {
  const TranscodeSettingsScreen({super.key});

  @override
  ConsumerState<TranscodeSettingsScreen> createState() =>
      _TranscodeSettingsScreenState();
}

class _TranscodeSettingsScreenState
    extends ConsumerState<TranscodeSettingsScreen> {
  TranscodeTaskManager get _manager => ref.read(transcodeTaskManagerProvider);

  @override
  void initState() {
    super.initState();
    unawaited(_manager.ensureFailuresLoaded());
  }

  @override
  Widget build(BuildContext context) {
    final l10n = S.of(context);
    final format = ref.watch(transcodeAfterDownloadProvider);
    final supported = AudioTranscodeService.instance.isPlatformSupported;

    return SettingsSubpageScaffold(
      title: l10n.transcodeAfterDownload,
      body: ListenableBuilder(
        listenable: _manager,
        builder: (context, _) {
          final activeTasks = _manager.activeTasks;
          final failedTasks = _manager.failedTasks;

          return ListView(
            padding: const EdgeInsets.only(bottom: UiSpacing.xLarge),
            children: [
              if (!supported)
                SettingsInfoCard(
                  icon: Icons.warning_amber_rounded,
                  margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                  child: Text(
                    l10n.transcodeUnsupportedPlatform,
                    style: UiTextStyles.supporting,
                  ),
                ),
              _buildFormatSection(context, l10n, format),
              _buildSectionHeader(
                context,
                title: l10n.transcodeActiveTasks,
                count: activeTasks.length,
              ),
              if (activeTasks.isEmpty)
                _buildEmptyCard(context, l10n.transcodeActiveTasksEmpty)
              else
                for (final task in activeTasks)
                  _buildActiveTaskCard(context, l10n, task),
              _buildSectionHeader(
                context,
                title: l10n.transcodeFailedTasks,
                count: failedTasks.length,
              ),
              if (!_manager.failuresLoaded)
                _buildLoadingCard(context)
              else if (failedTasks.isEmpty)
                _buildEmptyCard(context, l10n.transcodeFailedTasksEmpty)
              else
                for (final failure in failedTasks)
                  _buildFailedTaskCard(context, l10n, failure),
            ],
          );
        },
      ),
    );
  }

  Widget _buildFormatSection(
    BuildContext context,
    S l10n,
    TranscodeFormat format,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    return SettingsSectionCard(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.transcodeTargetFormat,
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            Text(
              l10n.transcodeAfterDownloadSubtitle,
              style: UiTextStyles.supporting.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            RadioOptionGroup<TranscodeFormat>(
              groupValue: format,
              dense: true,
              contentPadding: EdgeInsets.zero,
              options: [
                RadioOption<TranscodeFormat>(
                  value: TranscodeFormat.none,
                  title: Text(l10n.transcodeKeepWav),
                ),
                for (final target in TranscodeFormat.targets)
                  RadioOption<TranscodeFormat>(
                    value: target,
                    title: Text(transcodeFormatOptionLabel(l10n, target)),
                  ),
              ],
              onChanged: (value) {
                unawaited(
                  ref
                      .read(transcodeAfterDownloadProvider.notifier)
                      .setFormat(value),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSectionHeader(
    BuildContext context, {
    required String title,
    required int count,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
      child: Row(
        children: [
          Text(
            title,
            style: Theme.of(
              context,
            ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
          ),
          if (count > 0) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
              decoration: BoxDecoration(
                color: colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(UiRadii.capsule),
              ),
              child: Text(
                '$count',
                style: TextStyle(
                  fontSize: 12,
                  color: colorScheme.onPrimaryContainer,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildEmptyCard(BuildContext context, String message) {
    return SettingsSectionCard(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
        child: Center(
          child: Text(
            message,
            style: UiTextStyles.supporting.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLoadingCard(BuildContext context) {
    return const SettingsSectionCard(
      margin: EdgeInsets.symmetric(horizontal: 16),
      child: Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Center(
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      ),
    );
  }

  Widget _buildActiveTaskCard(
    BuildContext context,
    S l10n,
    ActiveTranscodeTask task,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final status = task.cancelling
        ? l10n.transcodeCancelling
        : task.stage == TranscodeTaskStage.queued
        ? l10n.transcodeWaiting
        : '${(task.progress * 100).toStringAsFixed(0)}%';

    return SettingsSectionCard(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          task.fileName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        status,
                        style: UiTextStyles.supporting.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${_sourceLabel(l10n, task.source)} · '
                    '${transcodeFormatOptionLabel(l10n, task.format)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: UiTextStyles.supporting.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (_locationLabel(task.workTitle, task.relativePath)
                      case final String location) ...[
                    const SizedBox(height: 2),
                    Text(
                      location,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: UiTextStyles.supporting.copyWith(
                        color: colorScheme.onSurfaceVariant.withValues(
                          alpha: 0.8,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  LinearProgressIndicator(
                    value: task.progress,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ],
              ),
            ),
            if (task.source == PendingTranscodeSource.manual)
              Tooltip(
                message: l10n.transcodeCancelTask,
                child: TextButton(
                  onPressed: task.cancelling
                      ? null
                      : () => _manager.cancelTask(task.id),
                  child: Text(
                    task.cancelling ? l10n.transcodeCancelling : l10n.cancel,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildFailedTaskCard(
    BuildContext context,
    S l10n,
    TranscodeFailure failure,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final errorText = failure.errorDetail?.trim();
    final detail = (errorText == null || errorText.isEmpty)
        ? l10n.transcodeFailed
        : '${l10n.transcodeFailed}: $errorText';

    return SettingsSectionCard(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              failure.fileName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 2),
            Text(
              '${_sourceLabel(l10n, failure.source)} · '
              '${transcodeFormatOptionLabel(l10n, failure.format)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: UiTextStyles.supporting.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            if (_locationLabel(failure.workTitle, failure.relativePath)
                case final String location) ...[
              const SizedBox(height: 2),
              Text(
                location,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: UiTextStyles.supporting.copyWith(
                  color: colorScheme.onSurfaceVariant.withValues(alpha: 0.8),
                ),
              ),
            ],
            const SizedBox(height: 6),
            Text(
              detail,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: UiTextStyles.supporting.copyWith(color: colorScheme.error),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton.icon(
                    onPressed: () => _manager.retryFailure(failure.id),
                    icon: const Icon(Icons.refresh, size: 18),
                    label: Text(l10n.retry),
                  ),
                  TextButton.icon(
                    onPressed: () => _manager.removeFailure(failure.id),
                    icon: const Icon(Icons.close, size: 18),
                    label: Text(l10n.remove),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _sourceLabel(S l10n, PendingTranscodeSource source) =>
      switch (source) {
        PendingTranscodeSource.manual => l10n.transcodeSourceManual,
        PendingTranscodeSource.auto => l10n.transcodeSourceAuto,
      };

  String? _locationLabel(String? workTitle, String relativePath) {
    final title = workTitle?.trim();
    if (title != null && title.isNotEmpty) {
      return '$title · $relativePath';
    }
    return relativePath;
  }
}
