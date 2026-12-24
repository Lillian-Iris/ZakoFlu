import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../models/pending_transcode.dart';
import '../models/transcode_format.dart';
import '../models/transcode_task.dart';
import 'audio_transcode_service.dart';
import 'download_file_path_service.dart';
import 'failed_transcode_store.dart';
import 'log_service.dart';
import 'pending_transcode_store.dart';

typedef TranscodeFileExecutor =
    Future<TranscodeResult> Function({
      required Directory workDir,
      required String relativePath,
      required String filePath,
      required TranscodeFormat format,
      void Function(double progress)? onProgress,
      TranscodeCancelToken? cancelToken,
      int? originalSizeHint,
    });

/// Summary of a manual batch after all of its workers have finished.
class TranscodeBatchHandle {
  const TranscodeBatchHandle({required this.batchId, required this.completion});

  final String batchId;
  final Future<TranscodeBatchSummary> completion;
}

/// Live snapshot of a batch, used by the progress dialog.
class TranscodeBatchInfo {
  const TranscodeBatchInfo({
    required this.batchId,
    required this.total,
    required this.finished,
    required this.cancelling,
    required this.tasks,
  });

  final String batchId;
  final int total;
  final int finished;
  final bool cancelling;
  final List<ActiveTranscodeTask> tasks;
}

/// Session for a transcode started outside the manager (download auto
/// transcodes). The caller owns the actual encoder and reports progress and
/// the final result through this session.
class TranscodeTaskSession {
  TranscodeTaskSession._(this._manager, this.task);

  final TranscodeTaskManager _manager;
  final ActiveTranscodeTask task;

  String get taskId => task.id;

  void updateProgress(double progress) {
    _manager._updateTaskProgress(task.id, progress);
  }

  Future<void> markCompleted() => _manager._completeSession(task);

  Future<void> markFailed({
    String? detail,
    String? code,
    bool recordFailure = true,
  }) {
    return _manager._failSession(
      task,
      detail: detail,
      code: code,
      saveFailure: recordFailure,
    );
  }

  /// Removes the live entry without recording success or failure.
  void discard() => _manager._discardSession(task.id);
}

/// Coordinates manual and automatic transcoding so work can continue after
/// the progress dialog is hidden and can be inspected from settings.
class TranscodeTaskManager extends ChangeNotifier {
  TranscodeTaskManager._({
    FailedTranscodeStore? failureStore,
    TranscodeFileExecutor? transcodeFile,
  }) : _failureStore = failureStore ?? FailedTranscodeStore.instance,
       _transcodeFile =
           transcodeFile ?? AudioTranscodeService.instance.transcodeFileInPlace;

  static final TranscodeTaskManager instance = TranscodeTaskManager._();

  @visibleForTesting
  factory TranscodeTaskManager.test({
    FailedTranscodeStore? failureStore,
    TranscodeFileExecutor? transcodeFile,
  }) => TranscodeTaskManager._(
    failureStore: failureStore,
    transcodeFile: transcodeFile,
  );

  final FailedTranscodeStore _failureStore;
  final TranscodeFileExecutor _transcodeFile;
  final Map<String, ActiveTranscodeTask> _activeTasks = {};
  final Map<String, TranscodeCancelToken> _cancelTokens = {};
  final Map<String, _BatchRun> _batches = {};
  final List<TranscodeFailure> _failures = [];
  final StreamController<void> _completionController =
      StreamController<void>.broadcast();

  bool _failuresLoaded = false;
  Future<void>? _failuresLoading;
  int _idCounter = 0;

  /// Invoked when a retried automatic task finishes successfully. Download
  /// service uses this to keep its completed task byte counts in sync.
  void Function(String downloadTaskId, int newSize)? onAutoTaskConverted;

  Stream<void> get completionStream => _completionController.stream;

  bool get failuresLoaded => _failuresLoaded;

  List<ActiveTranscodeTask> get activeTasks {
    final tasks = _activeTasks.values.toList();
    tasks.sort((a, b) {
      final byTime = a.createdAt.compareTo(b.createdAt);
      return byTime != 0 ? byTime : a.id.compareTo(b.id);
    });
    return List.unmodifiable(tasks);
  }

  List<TranscodeFailure> get failedTasks {
    final failures = List<TranscodeFailure>.of(_failures);
    failures.sort((a, b) => b.failedAt.compareTo(a.failedAt));
    return List.unmodifiable(failures);
  }

  int get activeCount => _activeTasks.length;

  TranscodeBatchInfo? batchInfo(String batchId) {
    final run = _batches[batchId];
    if (run == null) return null;
    final tasks =
        _activeTasks.values.where((task) => task.batchId == batchId).toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return TranscodeBatchInfo(
      batchId: batchId,
      total: run.total,
      finished: run.finished,
      cancelling: run.cancelRequested,
      tasks: List.unmodifiable(tasks),
    );
  }

  Future<void> ensureFailuresLoaded() {
    if (_failuresLoaded) return Future<void>.value();
    return _failuresLoading ??= _loadFailures();
  }

  Future<void> _loadFailures() async {
    try {
      final loaded = await _failureStore.load();
      _failures
        ..clear()
        ..addAll(loaded);
    } catch (e) {
      LogService.instance.warning(
        '[Transcode] 加载失败转码任务失败: $e',
        tag: 'Transcode',
      );
    } finally {
      _failuresLoaded = true;
      _failuresLoading = null;
      notifyListeners();
    }
  }

  Future<void> _persistFailures() async {
    try {
      await _failureStore.save(List<TranscodeFailure>.of(_failures));
    } catch (e) {
      LogService.instance.warning(
        '[Transcode] 保存失败转码任务失败: $e',
        tag: 'Transcode',
      );
    }
  }

  /// Adds or updates a failed transcode record. The same file is kept as one
  /// entry instead of accumulating duplicates.
  Future<void> recordFailure({
    required PendingTranscodeSource source,
    required String workDir,
    required String relativePath,
    required TranscodeFormat format,
    required DateTime failedAt,
    int? originalSize,
    String? downloadTaskId,
    String? workTitle,
    String? detail,
    String? code,
  }) async {
    await ensureFailuresLoaded();
    final normalized = _normalize(relativePath);
    final existingIndex = _failures.indexWhere(
      (failure) =>
          failure.workDir == workDir &&
          _normalize(failure.relativePath) == normalized,
    );
    final failure = TranscodeFailure(
      id: existingIndex >= 0
          ? _failures[existingIndex].id
          : _generateId('failure'),
      source: source,
      workDir: workDir,
      relativePath: normalized,
      format: format,
      failedAt: failedAt,
      originalSize: originalSize,
      downloadTaskId: downloadTaskId,
      workTitle: workTitle,
      errorCode: code,
      errorDetail: detail,
    );
    if (existingIndex >= 0) {
      _failures[existingIndex] = failure;
    } else {
      _failures.add(failure);
    }
    notifyListeners();
    await _persistFailures();
  }

  Future<void> removeFailure(String failureId) async {
    await ensureFailuresLoaded();
    final previousLength = _failures.length;
    _failures.removeWhere((failure) => failure.id == failureId);
    if (_failures.length == previousLength) return;
    notifyListeners();
    await _persistFailures();
  }

  /// Starts a manual batch. The returned handle completes when the batch has
  /// finished, independently from whether the progress dialog is still open.
  Future<TranscodeBatchHandle> startManualBatch({
    required Directory workDir,
    required List<String> relativePaths,
    required TranscodeFormat format,
    Map<String, int> originalSizes = const {},
    String? resumeBatchId,
  }) async {
    if (relativePaths.isEmpty) {
      return TranscodeBatchHandle(
        batchId: resumeBatchId ?? _generateId('manual'),
        completion: Future.value(
          const TranscodeBatchSummary(
            total: 0,
            successCount: 0,
            failureCount: 0,
          ),
        ),
      );
    }

    final normalizedPaths = <String>[];
    final seen = <String>{};
    for (final path in relativePaths) {
      final normalized = _normalize(path);
      if (normalized.isEmpty || !seen.add(normalized)) continue;
      normalizedPaths.add(normalized);
    }
    if (normalizedPaths.isEmpty) {
      return startManualBatch(
        workDir: workDir,
        relativePaths: const [],
        format: format,
      );
    }

    await ensureFailuresLoaded();
    await _clearFailuresForPaths(workDir.path, normalizedPaths);

    final normalizedSizes = <String, int>{};
    originalSizes.forEach((key, value) {
      final normalized = _normalize(key);
      if (normalized.isNotEmpty) normalizedSizes[normalized] = value;
    });

    String? pendingBatchId = resumeBatchId;
    if (pendingBatchId == null) {
      try {
        pendingBatchId = await PendingTranscodeStore.instance.createManualBatch(
          workDir: workDir.path,
          format: format,
          relativePaths: normalizedPaths,
          originalSizes: normalizedSizes,
        );
      } catch (e) {
        LogService.instance.warning(
          '[Transcode] 保存待转任务失败: $e',
          tag: 'Transcode',
        );
      }
    }

    final batchId = pendingBatchId ?? _generateId('manual');
    return _launchBatch(
      batchId: batchId,
      workDir: workDir.path,
      relativePaths: normalizedPaths,
      format: format,
      originalSizes: normalizedSizes,
      source: PendingTranscodeSource.manual,
      persisted: pendingBatchId != null,
      workTitles: const {},
    );
  }

  /// Retries a failed task from the settings page.
  Future<void> retryFailure(String failureId) async {
    await ensureFailuresLoaded();
    final index = _failures.indexWhere((failure) => failure.id == failureId);
    if (index < 0) return;
    final failure = _failures.removeAt(index);
    notifyListeners();
    await _persistFailures();

    final normalized = _normalize(failure.relativePath);
    String? pendingBatchId;
    try {
      pendingBatchId = await PendingTranscodeStore.instance.createBatch(
        source: failure.source,
        format: failure.format,
        workDir: failure.workDir,
        downloadTaskId: failure.downloadTaskId,
        entries: [
          PendingTranscodeEntry(
            relativePath: normalized,
            originalSize: failure.originalSize,
          ),
        ],
      );
    } catch (e) {
      LogService.instance.warning('[Transcode] 保存重试任务失败: $e', tag: 'Transcode');
    }

    _launchBatch(
      batchId: pendingBatchId ?? _generateId('retry'),
      workDir: failure.workDir,
      relativePaths: [normalized],
      format: failure.format,
      originalSizes: {
        if (failure.originalSize != null) normalized: failure.originalSize!,
      },
      source: failure.source,
      persisted: pendingBatchId != null,
      downloadTaskId: failure.downloadTaskId,
      workTitles: {
        if (failure.workTitle != null) normalized: failure.workTitle!,
      },
    );
  }

  /// Registers an automatic post-download task. The caller must call
  /// [TranscodeTaskSession.markCompleted], markFailed, or discard when done.
  TranscodeTaskSession beginAutoTask({
    required String workDir,
    required String relativePath,
    required TranscodeFormat format,
    required String downloadTaskId,
    String? workTitle,
    int? originalSize,
    String? pendingBatchId,
  }) {
    final normalized = _normalize(relativePath);
    final batchId = pendingBatchId ?? _generateId('auto');
    var taskId = '$batchId::$normalized';
    if (_activeTasks.containsKey(taskId)) {
      taskId = '$taskId-${_generateId('task')}';
    }
    final task = ActiveTranscodeTask(
      id: taskId,
      batchId: batchId,
      source: PendingTranscodeSource.auto,
      workDir: workDir,
      relativePath: normalized,
      format: format,
      createdAt: DateTime.now(),
      originalSize: originalSize,
      downloadTaskId: downloadTaskId,
      workTitle: workTitle,
      stage: TranscodeTaskStage.running,
    );
    _activeTasks[taskId] = task;
    _cancelTokens[taskId] = TranscodeCancelToken();
    notifyListeners();
    return TranscodeTaskSession._(this, task);
  }

  /// Cancels one queued/running file. Only manual tasks can be cancelled from
  /// the task list.
  void cancelTask(String taskId) {
    final task = _activeTasks[taskId];
    if (task == null || task.source != PendingTranscodeSource.manual) return;
    final token = _cancelTokens[taskId];
    if (token == null) return;
    if (task.stage == TranscodeTaskStage.queued) {
      // A queued task has not been handed to the encoder yet. Do not wait for
      // a busy worker to reach it: remove it from the list immediately.
      _activeTasks.remove(taskId);
      _cancelTokens.remove(taskId);
      token.cancel();
      final run = _batches[task.batchId];
      if (run != null) run.finished++;
      notifyListeners();
      _removePendingEntry(task);
      return;
    }
    _activeTasks[taskId] = task.copyWith(cancelling: true);
    notifyListeners();
    token.cancel();
    _removePendingEntry(task);
  }

  void _removePendingEntry(ActiveTranscodeTask task) {
    if (task.batchId.isNotEmpty) {
      unawaited(
        PendingTranscodeStore.instance
            .removeEntry(batchId: task.batchId, relativePath: task.relativePath)
            .catchError((Object e) {
              LogService.instance.warning(
                '[Transcode] 清除已取消文件记录失败: $e',
                tag: 'Transcode',
              );
            }),
      );
    }
  }

  /// Cancels every task in a batch (used by the progress dialog).
  void cancelBatch(String batchId) {
    final run = _batches[batchId];
    if (run == null || run.cancelRequested) return;
    run.cancelRequested = true;
    for (final task in _activeTasks.values.toList()) {
      if (task.batchId != batchId) continue;
      _activeTasks[task.id] = task.copyWith(cancelling: true);
      _cancelTokens[task.id]?.cancel();
    }
    notifyListeners();
    if (run.persisted) {
      unawaited(
        PendingTranscodeStore.instance.removeBatch(batchId).catchError((
          Object e,
        ) {
          LogService.instance.warning(
            '[Transcode] 清除取消任务失败: $e',
            tag: 'Transcode',
          );
        }),
      );
    }
  }

  Future<void> _clearFailuresForPaths(
    String workDir,
    Iterable<String> relativePaths,
  ) async {
    final paths = relativePaths
        .map(_normalize)
        .where((path) => path.isNotEmpty)
        .toSet();
    if (paths.isEmpty) return;
    final previousLength = _failures.length;
    _failures.removeWhere(
      (failure) =>
          failure.workDir == workDir &&
          paths.contains(_normalize(failure.relativePath)),
    );
    if (_failures.length != previousLength) await _persistFailures();
  }

  Future<void> _clearFailureForPath(String workDir, String relativePath) async {
    await ensureFailuresLoaded();
    final normalized = _normalize(relativePath);
    final previousLength = _failures.length;
    _failures.removeWhere(
      (failure) =>
          failure.workDir == workDir &&
          _normalize(failure.relativePath) == normalized,
    );
    if (_failures.length == previousLength) return;
    notifyListeners();
    await _persistFailures();
  }

  TranscodeBatchHandle _launchBatch({
    required String batchId,
    required String workDir,
    required List<String> relativePaths,
    required TranscodeFormat format,
    required Map<String, int> originalSizes,
    required PendingTranscodeSource source,
    required bool persisted,
    String? downloadTaskId,
    Map<String, String> workTitles = const {},
  }) {
    final items = <_TaskItem>[];
    for (final relativePath in relativePaths) {
      final taskId = '$batchId::$relativePath';
      if (_activeTasks.containsKey(taskId)) continue;
      final token = TranscodeCancelToken();
      _cancelTokens[taskId] = token;
      _activeTasks[taskId] = ActiveTranscodeTask(
        id: taskId,
        batchId: batchId,
        source: source,
        workDir: workDir,
        relativePath: relativePath,
        format: format,
        createdAt: DateTime.now(),
        originalSize: originalSizes[relativePath],
        downloadTaskId: downloadTaskId,
        workTitle: workTitles[relativePath],
      );
      items.add(
        _TaskItem(
          taskId: taskId,
          relativePath: relativePath,
          filePath: DownloadFilePathService.localPathForRelativePath(
            rootPath: workDir,
            relativePath: relativePath,
          ),
          originalSize: originalSizes[relativePath],
          source: source,
          downloadTaskId: downloadTaskId,
          workTitle: workTitles[relativePath],
        ),
      );
    }

    if (items.isEmpty) {
      if (persisted) {
        unawaited(
          PendingTranscodeStore.instance.removeBatch(batchId).catchError((
            Object e,
          ) {
            LogService.instance.warning(
              '[Transcode] 清除空转码任务失败: $e',
              tag: 'Transcode',
            );
          }),
        );
      }
      return TranscodeBatchHandle(
        batchId: batchId,
        completion: Future.value(
          const TranscodeBatchSummary(
            total: 0,
            successCount: 0,
            failureCount: 0,
          ),
        ),
      );
    }

    final run = _BatchRun(
      id: batchId,
      total: items.length,
      format: format,
      persisted: persisted,
      workDir: workDir,
      cancelRequested: false,
      finished: 0,
      successCount: 0,
      failureCount: 0,
    );
    _batches[batchId] = run;
    notifyListeners();
    unawaited(_runBatch(run, items));
    return TranscodeBatchHandle(
      batchId: batchId,
      completion: run.completer.future,
    );
  }

  Future<void> _runBatch(_BatchRun run, List<_TaskItem> items) async {
    LogService.instance.info(
      '[Transcode] 开始批量转码: ${run.format.displayName}, '
      '${items.length} 个文件, 并发 '
      '${AudioTranscodeService.maxConcurrentForFormat(run.format)}',
      tag: 'Transcode',
    );

    var nextIndex = 0;
    Future<void> worker() async {
      while (!run.cancelRequested) {
        if (nextIndex >= items.length) return;
        final item = items[nextIndex++];
        final token = _cancelTokens[item.taskId];
        final active = _activeTasks[item.taskId];
        if (token == null || active == null) continue;
        if (token.isCancelled) {
          _activeTasks.remove(item.taskId);
          _cancelTokens.remove(item.taskId);
          run.finished++;
          notifyListeners();
          continue;
        }

        _activeTasks[item.taskId] = active.copyWith(
          stage: TranscodeTaskStage.running,
          progress: active.progress,
        );
        notifyListeners();

        TranscodeResult result;
        try {
          result = await _transcodeFile(
            workDir: Directory(run.workDir),
            relativePath: item.relativePath,
            filePath: item.filePath,
            format: run.format,
            originalSizeHint: item.originalSize,
            cancelToken: token,
            onProgress: (progress) {
              final latest = _activeTasks[item.taskId];
              if (latest == null) return;
              final next = progress.clamp(0.0, 1.0);
              if (next <= latest.progress) return;
              _activeTasks[item.taskId] = latest.copyWith(
                progress: next,
                stage: TranscodeTaskStage.running,
              );
              notifyListeners();
            },
          );
        } catch (e) {
          result = TranscodeResult.failure(
            TranscodeError.encodeFailed,
            detail: '$e',
          );
        }

        final succeeded = result.success;
        final cancelled =
            !succeeded &&
            (token.isCancelled ||
                run.cancelRequested ||
                result.error == TranscodeError.cancelled);
        final errorDetail = result.detail;
        final errorCode = result.error?.name;

        _activeTasks.remove(item.taskId);
        _cancelTokens.remove(item.taskId);

        if (run.persisted && !run.cancelRequested && !cancelled) {
          try {
            await PendingTranscodeStore.instance.updateEntryStatus(
              batchId: run.id,
              relativePath: item.relativePath,
              status: succeeded
                  ? PendingTranscodeEntryStatus.completed
                  : PendingTranscodeEntryStatus.failed,
              error: succeeded
                  ? null
                  : (errorDetail ?? errorCode ?? 'transcode failed'),
            );
          } catch (e) {
            LogService.instance.warning(
              '[Transcode] 更新待恢复任务状态失败: $e',
              tag: 'Transcode',
            );
          }
        }

        run.finished++;
        if (succeeded) {
          run.successCount++;
          await _clearFailureForPath(run.workDir, item.relativePath);
          if (item.source == PendingTranscodeSource.auto &&
              item.downloadTaskId != null &&
              result.convertedSize != null) {
            onAutoTaskConverted?.call(
              item.downloadTaskId!,
              result.convertedSize!,
            );
          }
          _completionController.add(null);
        } else if (cancelled) {
          LogService.instance.info(
            '[Transcode] 已取消: ${item.relativePath}',
            tag: 'Transcode',
          );
        } else {
          run.failureCount++;
          run.lastError = errorDetail ?? errorCode;
          await recordFailure(
            source: item.source,
            workDir: run.workDir,
            relativePath: item.relativePath,
            format: run.format,
            failedAt: DateTime.now(),
            originalSize: item.originalSize,
            downloadTaskId: item.downloadTaskId,
            workTitle: item.workTitle,
            detail: errorDetail,
            code: errorCode,
          );
        }
        notifyListeners();
      }
    }

    try {
      final workerCount = math.min(
        AudioTranscodeService.maxConcurrentForFormat(run.format),
        items.length,
      );
      await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
    } catch (e) {
      LogService.instance.error('[Transcode] 批量转码异常: $e', tag: 'Transcode');
    }

    // Workers exit early after a batch cancellation, leaving queued entries
    // in the active map. Clear those now.
    for (final task in _activeTasks.values.toList()) {
      if (task.batchId != run.id) continue;
      _activeTasks.remove(task.id);
      _cancelTokens.remove(task.id);
    }

    if (run.persisted) {
      try {
        await PendingTranscodeStore.instance.removeBatch(run.id);
      } catch (e) {
        LogService.instance.warning(
          '[Transcode] 清除待恢复任务失败: $e',
          tag: 'Transcode',
        );
      }
    }

    _batches.remove(run.id);
    final summary = TranscodeBatchSummary(
      total: run.total,
      successCount: run.successCount,
      failureCount: run.failureCount,
      lastError: run.lastError,
      cancelled: run.cancelRequested,
    );
    if (!run.completer.isCompleted) run.completer.complete(summary);
    LogService.instance.info(
      run.cancelRequested
          ? '[Transcode] 批量转码已取消: 成功 ${run.successCount}, 失败 ${run.failureCount}'
          : '[Transcode] 批量转码完成: 总 ${run.total}, 成功 ${run.successCount}, '
                '失败 ${run.failureCount}',
      tag: 'Transcode',
    );
    notifyListeners();
  }

  void _updateTaskProgress(String taskId, double progress) {
    final task = _activeTasks[taskId];
    if (task == null) return;
    final next = progress.clamp(0.0, 1.0);
    if (next <= task.progress) return;
    _activeTasks[taskId] = task.copyWith(
      progress: next,
      stage: TranscodeTaskStage.running,
    );
    notifyListeners();
  }

  Future<void> _completeSession(ActiveTranscodeTask task) async {
    if (_activeTasks.remove(task.id) == null) return;
    _cancelTokens.remove(task.id);
    notifyListeners();
    await _clearFailureForPath(task.workDir, task.relativePath);
    _completionController.add(null);
  }

  Future<void> _failSession(
    ActiveTranscodeTask task, {
    String? detail,
    String? code,
    required bool saveFailure,
  }) async {
    if (_activeTasks.remove(task.id) == null) return;
    _cancelTokens.remove(task.id);
    notifyListeners();
    if (saveFailure) {
      await recordFailure(
        source: task.source,
        workDir: task.workDir,
        relativePath: task.relativePath,
        format: task.format,
        failedAt: DateTime.now(),
        originalSize: task.originalSize,
        downloadTaskId: task.downloadTaskId,
        workTitle: task.workTitle,
        detail: detail,
        code: code,
      );
    }
  }

  void _discardSession(String taskId) {
    if (_activeTasks.remove(taskId) == null) return;
    _cancelTokens.remove(taskId);
    notifyListeners();
  }

  @override
  void dispose() {
    _completionController.close();
    super.dispose();
  }

  String _normalize(String path) =>
      DownloadFilePathService.normalizeRelativePath(path);

  String _generateId(String prefix) =>
      '$prefix-${DateTime.now().microsecondsSinceEpoch}-${_idCounter++}';
}

class _BatchRun {
  _BatchRun({
    required this.id,
    required this.total,
    required this.format,
    required this.persisted,
    required this.workDir,
    required this.cancelRequested,
    required this.finished,
    required this.successCount,
    required this.failureCount,
  });

  final String id;
  final int total;
  final TranscodeFormat format;
  final bool persisted;
  final String workDir;
  final Completer<TranscodeBatchSummary> completer =
      Completer<TranscodeBatchSummary>();
  bool cancelRequested;
  int finished;
  int successCount;
  int failureCount;
  String? lastError;
}

class _TaskItem {
  const _TaskItem({
    required this.taskId,
    required this.relativePath,
    required this.filePath,
    required this.originalSize,
    required this.source,
    required this.downloadTaskId,
    required this.workTitle,
  });

  final String taskId;
  final String relativePath;
  final String filePath;
  final int? originalSize;
  final PendingTranscodeSource source;
  final String? downloadTaskId;
  final String? workTitle;
}
