part of 'download_service.dart';

extension DownloadServiceLifecycle on DownloadService {
  Map<dynamic, dynamic>? _findTrackByTitle(
    List<dynamic> tracks,
    String fileName,
  ) {
    final base = p.basename(fileName);
    for (final raw in tracks) {
      if (raw is! Map) continue;
      final title = raw['title']?.toString();
      if (title == base || title == fileName) return raw;
    }
    return null;
  }

  bool _shouldAutoTranscode(String filePath) {
    if (!filePath.toLowerCase().endsWith('.wav')) return false;
    if (!AudioTranscodeService.instance.isPlatformSupported) return false;
    final format = TranscodeFormat.fromPreferenceValue(
      StorageService.getString(TranscodeFormat.preferenceKey),
    );
    return format.isEnabled;
  }

  bool _isAudioDownload(String filePath) {
    return FileIconUtils.inferFileType(p.basename(filePath)) == 'audio';
  }

  /// Verifies a downloaded file according to its real type.
  ///
  /// Audio files must pass [AudioIntegrityService.verifyFile] (container
  /// structure / full decode). Non-audio resources such as subtitles, lyrics,
  /// images, PDFs, text or video do not have an audio stream for ffprobe to
  /// find, so they only need to exist, be non-empty and match the expected
  /// byte size.
  Future<AudioVerifyResult> _verifyDownloadedFile(
    String filePath, {
    int? expectedBytes,
  }) async {
    if (_isAudioDownload(filePath)) {
      return AudioIntegrityService.instance.verifyFile(
        filePath,
        expectedBytes: expectedBytes,
      );
    }

    try {
      final file = File(filePath);
      if (!await file.exists()) {
        return AudioVerifyResult.fail(detail: '文件不存在');
      }
      final length = await file.length();
      if (length <= 0) {
        return AudioVerifyResult.fail(detail: '文件为空');
      }
      if (expectedBytes != null &&
          expectedBytes > 0 &&
          length != expectedBytes) {
        return AudioVerifyResult.fail(
          detail: '文件大小不一致：期望 $expectedBytes 字节，实际 $length 字节',
        );
      }
      _log.info('[Verify] 非音频文件校验通过: $filePath ($length 字节)', tag: 'Verify');
      return AudioVerifyResult.ok(detail: '非音频文件大小校验通过');
    } catch (e) {
      return AudioVerifyResult.fail(detail: '校验异常：$e');
    }
  }

  /// Marks a downloaded file completed and, when enabled, transcodes the WAV
  /// in place. The file name and `.wav` suffix never change, so download
  /// tasks, `work_metadata.json` and the offline file tree stay untouched.
  Future<DownloadTask> _completeDownloadedFile({
    required DownloadTask baseTask,
    required String workDir,
    required String filePath,
    TranscodeFormat? formatOverride,
    String? pendingBatchId,
    bool detachAutoTranscode = false,
  }) async {
    DownloadTask? findCurrent() => _tasks.cast<DownloadTask?>().firstWhere(
      (candidate) => candidate?.id == baseTask.id,
      orElse: () => null,
    );

    var current = findCurrent() ?? baseTask;
    final format =
        formatOverride ??
        TranscodeFormat.fromPreferenceValue(
          StorageService.getString(TranscodeFormat.preferenceKey),
        );
    if (format.isEnabled &&
        filePath.toLowerCase().endsWith('.wav') &&
        AudioTranscodeService.instance.isPlatformSupported) {
      final originalSizeHint =
          TranscodeSizeDisplay.originalSizesFromWorkMetadata(
            baseTask.workMetadata,
          )[DownloadFilePathService.normalizeRelativePath(baseTask.fileName)];
      var batchId = pendingBatchId;
      if (batchId == null) {
        try {
          batchId = await PendingTranscodeStore.instance.createAutoBatch(
            workDir: workDir,
            relativePath: baseTask.fileName,
            format: format,
            downloadTaskId: baseTask.id,
            originalSize: originalSizeHint,
          );
          _log.info(
            '[Transcode] 已保存待转任务: ${baseTask.fileName} -> '
            '${format.displayName}',
            tag: 'Transcode',
          );
        } catch (e) {
          _log.warning('[Transcode] 保存待转任务失败: $e', tag: 'Transcode');
        }
      }
      current = current.copyWith(
        status: DownloadStatus.converting,
        clearTranscodeProgress: true,
      );
      _updateTask(current, immediate: true);
      final transcodeSession = TranscodeTaskManager.instance.beginAutoTask(
        workDir: workDir,
        relativePath: baseTask.fileName,
        format: format,
        downloadTaskId: baseTask.id,
        workTitle: baseTask.workTitle,
        originalSize: originalSizeHint,
        pendingBatchId: batchId,
      );
      _log.info(
        '开始自动转码: ${baseTask.fileName} -> ${format.displayName}（原地替换，文件名保持不变）',
        tag: 'Download',
      );
      final completion = _runAutoTranscode(
        baseTask: baseTask,
        workDir: workDir,
        filePath: filePath,
        format: format,
        batchId: batchId,
        originalSizeHint: originalSizeHint,
        transcodeSession: transcodeSession,
        current: current,
      );
      if (detachAutoTranscode) {
        _trackPostDownload(
          baseTask.id,
          _runDetachedAutoTranscode(baseTask.id, completion),
        );
        return findCurrent() ?? current;
      }
      return await completion;
    } else {
      current = findCurrent() ?? current;
    }

    final verify = await _verifyDownloadedFile(
      filePath,
      expectedBytes: baseTask.totalBytes ?? current.totalBytes,
    );
    if (!verify.success) {
      _log.error(
        '下载文件校验失败，删除损坏文件并标记任务失败: ${baseTask.fileName} '
        '(${verify.detail ?? ''})',
        tag: 'Download',
      );
      return _handleCorruptDownload(
        current: current,
        workDir: workDir,
        filePath: filePath,
        detail: verify.detail ?? '可播放性校验失败',
      );
    }
    _log.info(
      '下载文件校验通过: ${baseTask.fileName} '
      '(${verify.codec ?? 'non-audio'})',
      tag: 'Download',
    );

    final completed = current.copyWith(
      status: DownloadStatus.completed,
      completedAt: current.completedAt ?? DateTime.now(),
      clearError: true,
      clearTranscodeProgress: true,
    );
    _updateTask(completed, immediate: true);
    return completed;
  }

  /// Runs the potentially long automatic transcode after the download itself
  /// has finished. When called with `detachAutoTranscode`, the caller releases
  /// its download slot as soon as this future is registered.
  Future<DownloadTask> _runAutoTranscode({
    required DownloadTask baseTask,
    required String workDir,
    required String filePath,
    required TranscodeFormat format,
    required String? batchId,
    required int? originalSizeHint,
    required TranscodeTaskSession transcodeSession,
    required DownloadTask current,
  }) async {
    DownloadTask? findCurrent() => _tasks.cast<DownloadTask?>().firstWhere(
      (candidate) => candidate?.id == baseTask.id,
      orElse: () => null,
    );

    var currentTask = current;
    var verified = false;
    TranscodeResult result;
    try {
      result = await AudioTranscodeService.instance.transcodeFileInPlace(
        workDir: Directory(workDir),
        relativePath: baseTask.fileName,
        filePath: filePath,
        format: format,
        originalSizeHint: originalSizeHint,
        onProgress: (progress) {
          transcodeSession.updateProgress(progress);
          final latest = findCurrent();
          if (latest == null || latest.status != DownloadStatus.converting) {
            return;
          }
          _updateTask(
            latest.copyWith(transcodeProgress: progress.clamp(0.0, 1.0)),
            progressOnly: true,
          );
        },
      );
    } catch (e) {
      await transcodeSession.markFailed(
        detail: '$e',
        code: TranscodeError.encodeFailed.name,
      );
      rethrow;
    }
    if (result.success) {
      await transcodeSession.markCompleted();
    } else if (result.error == TranscodeError.sourceVerificationFailed) {
      await transcodeSession.markFailed(
        detail: result.detail,
        code: result.error?.name,
        recordFailure: false,
      );
    } else if (result.error == TranscodeError.cancelled) {
      transcodeSession.discard();
    } else {
      await transcodeSession.markFailed(
        detail: result.detail,
        code: result.error?.name,
      );
    }
    if (batchId != null) {
      try {
        await PendingTranscodeStore.instance.removeBatch(batchId);
      } catch (e) {
        _log.warning('[Transcode] 清除待恢复任务失败: $e', tag: 'Transcode');
      }
    }
    final after = findCurrent() ?? currentTask;
    if (result.success) {
      final newSize = result.convertedSize;
      _log.info(
        '自动转码完成: ${baseTask.fileName} -> ${format.displayName}，'
        '大小 $newSize 字节',
        tag: 'Download',
      );
      currentTask = newSize != null
          ? after.copyWith(totalBytes: newSize, downloadedBytes: newSize)
          : after;
      verified = true;
    } else if (result.error == TranscodeError.sourceVerificationFailed) {
      _log.error(
        '下载文件校验失败，删除损坏文件并标记任务失败: ${baseTask.fileName} '
        '(${result.detail ?? ''})',
        tag: 'Download',
      );
      return _handleCorruptDownload(
        current: after,
        workDir: workDir,
        filePath: filePath,
        detail: result.detail ?? '源文件校验失败',
      );
    } else {
      _log.warning(
        '${result.error == TranscodeError.outputVerificationFailed ? '自动转码输出校验失败' : '自动转码失败'}，'
        '保留原文件: ${baseTask.fileName} '
        '(${result.error?.name}: ${result.detail ?? ''})',
        tag: 'Download',
      );
      currentTask = after;
      // transcodeFileInPlace verified the source before encoding, so the
      // untouched original is still a verified playable file.
      verified = true;
    }

    if (!verified) {
      final verify = await _verifyDownloadedFile(
        filePath,
        expectedBytes: baseTask.totalBytes ?? currentTask.totalBytes,
      );
      if (!verify.success) {
        _log.error(
          '下载文件校验失败，删除损坏文件并标记任务失败: ${baseTask.fileName} '
          '(${verify.detail ?? ''})',
          tag: 'Download',
        );
        return _handleCorruptDownload(
          current: currentTask,
          workDir: workDir,
          filePath: filePath,
          detail: verify.detail ?? '可播放性校验失败',
        );
      }
      _log.info(
        '下载文件校验通过: ${baseTask.fileName} '
        '(${verify.codec ?? 'non-audio'})',
        tag: 'Download',
      );
    }

    final completed = currentTask.copyWith(
      status: DownloadStatus.completed,
      completedAt: currentTask.completedAt ?? DateTime.now(),
      clearError: true,
      clearTranscodeProgress: true,
    );
    _updateTask(completed, immediate: true);
    return completed;
  }

  Future<void> _runDetachedAutoTranscode(
    String taskId,
    Future<DownloadTask> completion,
  ) async {
    try {
      await completion;
    } catch (e) {
      _log.error('自动转码异常: taskId=$taskId, error=$e', tag: 'Download');
      final current = _tasks.cast<DownloadTask?>().firstWhere(
        (candidate) => candidate?.id == taskId,
        orElse: () => null,
      );
      if (current != null && current.status == DownloadStatus.converting) {
        _updateTask(
          current.copyWith(
            status: DownloadStatus.failed,
            error: '自动转码失败：$e',
            clearTranscodeProgress: true,
          ),
          immediate: true,
        );
      }
    }
  }

  /// Resumes automatic post-download transcodes persisted before the app
  /// stopped unexpectedly. Manual batches are resumed by the startup UI.
  Future<void> resumePendingTranscodes(
    Iterable<PendingTranscodeBatch> batches,
  ) async {
    final futures = <Future<void>>[];
    for (final batch in batches) {
      if (batch.source != PendingTranscodeSource.auto) continue;
      futures.add(_resumePendingAutoBatch(batch));
    }
    await Future.wait(futures);
  }

  Future<void> _resumePendingAutoBatch(PendingTranscodeBatch batch) async {
    final remaining = batch.remainingEntries.toList();
    if (remaining.isEmpty) {
      await PendingTranscodeStore.instance.removeBatch(batch.id);
      return;
    }
    final entry = remaining.first;
    final filePath = DownloadFilePathService.localPathForRelativePath(
      rootPath: batch.workDir,
      relativePath: entry.relativePath,
    );
    if (!await File(filePath).exists()) {
      _log.warning(
        '[Transcode] 恢复自动转码失败，文件不存在: ${entry.relativePath}',
        tag: 'Transcode',
      );
      await PendingTranscodeStore.instance.removeBatch(batch.id);
      return;
    }
    final task = _tasks.cast<DownloadTask?>().firstWhere(
      (candidate) => candidate?.id == batch.downloadTaskId,
      orElse: () => null,
    );
    if (task != null) {
      _log.info(
        '[Transcode] 恢复自动转码: ${task.fileName} -> '
        '${batch.format.displayName}',
        tag: 'Transcode',
      );
      try {
        await _completeDownloadedFile(
          baseTask: task,
          workDir: batch.workDir,
          filePath: filePath,
          formatOverride: batch.format,
          pendingBatchId: batch.id,
        );
      } catch (e) {
        _log.error(
          '[Transcode] 恢复自动转码异常: ${task.fileName}: $e',
          tag: 'Transcode',
        );
      }
      return;
    }
    _log.info(
      '[Transcode] 恢复自动转码（下载任务已不存在）: ${entry.relativePath} -> '
      '${batch.format.displayName}',
      tag: 'Transcode',
    );
    final session = TranscodeTaskManager.instance.beginAutoTask(
      workDir: batch.workDir,
      relativePath: entry.relativePath,
      format: batch.format,
      downloadTaskId: batch.downloadTaskId ?? 'batch:${batch.id}',
      originalSize: entry.originalSize,
      pendingBatchId: batch.id,
    );
    try {
      final result = await AudioTranscodeService.instance.transcodeFileInPlace(
        workDir: Directory(batch.workDir),
        relativePath: entry.relativePath,
        filePath: filePath,
        format: batch.format,
        originalSizeHint: entry.originalSize,
        onProgress: session.updateProgress,
      );
      if (result.success) {
        await session.markCompleted();
      } else if (result.error == TranscodeError.cancelled) {
        session.discard();
      } else {
        await session.markFailed(
          detail: result.detail,
          code: result.error?.name,
        );
      }
      _log.info(
        result.success
            ? '[Transcode] 恢复自动转码完成: ${entry.relativePath}'
            : '[Transcode] 恢复自动转码失败: ${entry.relativePath}: '
                  '${result.detail ?? result.error?.name}',
        tag: 'Transcode',
      );
    } catch (e) {
      await session.markFailed(
        detail: '$e',
        code: TranscodeError.encodeFailed.name,
      );
      _log.error(
        '[Transcode] 恢复自动转码异常: ${entry.relativePath}: $e',
        tag: 'Transcode',
      );
    } finally {
      try {
        await PendingTranscodeStore.instance.removeBatch(batch.id);
      } catch (e) {
        _log.warning('[Transcode] 清除待恢复任务失败: $e', tag: 'Transcode');
      }
    }
  }

  /// Removes a corrupt downloaded file and its marker, then leaves the task in
  /// the failed state so the existing "重试" action can download it again.
  Future<DownloadTask> _handleCorruptDownload({
    required DownloadTask current,
    required String workDir,
    required String filePath,
    required String detail,
  }) async {
    try {
      await ResumableDownloader.cleanup(filePath);
    } catch (_) {
      // Cleanup of a corrupt download is best-effort; deletion is verified next.
    }
    try {
      final file = File(filePath);
      if (await file.exists()) await file.delete();
    } catch (e) {
      _log.warning('删除损坏文件失败: $filePath: $e', tag: 'Download');
    }
    try {
      await TranscodeMarkerService.instance.removeEntry(
        Directory(workDir),
        current.fileName,
      );
    } catch (e) {
      _log.warning('清理损坏文件的转码标记失败: ${current.fileName}: $e', tag: 'Download');
    }
    final failed = current.copyWith(
      status: DownloadStatus.failed,
      error: '文件校验失败，已删除损坏文件，可点击重试重新下载：$detail',
      downloadedBytes: 0,
      clearTranscodeProgress: true,
    );
    _updateTask(failed, immediate: true);
    return failed;
  }

  Future<void> _startDownload(DownloadTask task) async {
    final currentTask = _tasks.cast<DownloadTask?>().firstWhere(
      (candidate) => candidate?.id == task.id,
      orElse: () => null,
    );
    if (currentTask == null || currentTask.status != DownloadStatus.pending) {
      return;
    }
    task = currentTask;
    final options = DownloadService.downloadOptions(
      task.downloadUrl,
      owner: task.requestOwner,
    );

    _log.info(
      '开始下载: ${task.fileName} (workId: ${task.workId})',
      tag: 'Download',
    );

    _updateTask(
      task.copyWith(status: DownloadStatus.downloading),
      immediate: true,
    );

    final workDir = await _getWorkDownloadDirectory(task.workId);
    await _ensureDirectoryWritable(Directory(workDir));
    // 使用fileName中的路径信息（如果包含/）
    final filePath = DownloadFilePathService.localPathForRelativePath(
      rootPath: workDir,
      relativePath: task.fileName,
    );
    final tempFilePath = ResumableDownloader.partFilePath(filePath);
    final file = File(filePath);

    _log.debug(
      '下载路径: filePath=$filePath, tempFilePath=$tempFilePath',
      tag: 'Download',
    );

    // 确保父目录存在
    await file.parent.create(recursive: true);

    final latestTask = _tasks.cast<DownloadTask?>().firstWhere(
      (candidate) => candidate?.id == task.id,
      orElse: () => null,
    );
    if (latestTask == null || latestTask.status != DownloadStatus.downloading) {
      return;
    }

    final cancelToken = CancelToken();
    _cancelTokens[task.id] = cancelToken;

    try {
      // 先检查缓存中是否已有此文件
      if (task.hash != null && task.hash!.isNotEmpty) {
        final fileType = task.fileName.split('.').last.toLowerCase();
        final cachedPath = await CacheService.getCachedFileResource(
          workId: task.workId,
          hash: task.hash!,
          fileType: fileType,
        );

        if (cachedPath != null) {
          // 缓存存在,直接复制文件
          _log.info('从缓存复制文件: $cachedPath -> $filePath', tag: 'Download');
          final cachedFile = File(cachedPath);
          if (await cachedFile.exists()) {
            // 清掉可能残留的未完成 part/sidecar，避免覆盖后仍被扫描器隐藏
            await ResumableDownloader.cleanup(filePath);
            await cachedFile.copy(filePath);
            final copiedLength = await file.length();

            final cachedVerify = await _verifyDownloadedFile(
              filePath,
              expectedBytes: task.totalBytes,
            );
            if (!cachedVerify.success) {
              _log.warning(
                '缓存文件校验失败，改为网络下载: $cachedPath '
                '(${cachedVerify.detail ?? ''})',
                tag: 'Download',
              );
              await ResumableDownloader.cleanup(filePath);
              try {
                if (await file.exists()) await file.delete();
              } catch (_) {
                // The cached copy may already be gone; fall back to the network.
              }
            } else {
              final completedTask = await _completeDownloadedFile(
                baseTask: task.copyWith(
                  downloadedBytes: copiedLength,
                  totalBytes: copiedLength,
                ),
                workDir: workDir,
                filePath: filePath,
                detachAutoTranscode: true,
              );
              _log.debug('缓存复制完成: ${completedTask.fileName}', tag: 'Download');
              if (identical(_cancelTokens[task.id], cancelToken)) {
                _cancelTokens.remove(task.id);
              }
              return;
            }
          }
        }
      }

      // 缓存不存在，从网络下载（支持 Range 断点续传与失败重试）
      // 节流：限制进度更新频率
      int lastUpdateTime = 0;
      const updateInterval = 500; // 500ms 更新一次
      int? firstReportedTotal; // 记录首次收到的 total，用于诊断进度跳变

      void reportProgress(int downloaded, int? total) {
        final now = DateTime.now().millisecondsSinceEpoch;
        if (total == null || total <= 0) {
          if (now - lastUpdateTime <= updateInterval) return;
          lastUpdateTime = now;
          final currentTask = _tasks.cast<DownloadTask?>().firstWhere(
            (candidate) => candidate?.id == task.id,
            orElse: () => null,
          );
          if (currentTask?.status == DownloadStatus.downloading) {
            _updateTask(
              currentTask!.copyWith(downloadedBytes: downloaded),
              progressOnly: true,
            );
          }
          return;
        }

        // 诊断：检测服务器报告的总大小是否变化（可能导致进度条跳变）
        if (firstReportedTotal == null) {
          firstReportedTotal = total;
          if (task.totalBytes != null &&
              task.totalBytes! > 0 &&
              task.totalBytes != total) {
            _log.warning(
              '服务器报告的文件大小($total)与任务记录的大小(${task.totalBytes})不一致: ${task.fileName}',
              tag: 'Download',
            );
          }
        } else if (firstReportedTotal != total) {
          _log.warning(
            '下载过程中文件总大小发生变化: $firstReportedTotal -> $total (${task.fileName})',
            tag: 'Download',
          );
          firstReportedTotal = total;
        }

        if (now - lastUpdateTime > updateInterval || downloaded >= total) {
          lastUpdateTime = now;
          final currentTask = _tasks.cast<DownloadTask?>().firstWhere(
            (candidate) => candidate?.id == task.id,
            orElse: () => null,
          );
          if (currentTask?.status == DownloadStatus.downloading) {
            _updateTask(
              currentTask!.copyWith(
                downloadedBytes: downloaded,
                totalBytes: total,
              ),
              progressOnly: true,
            );
          }
        }
      }

      _log.info(
        '开始网络下载: ${task.fileName}, url=${task.downloadUrl}',
        tag: 'Download',
      );

      final result = await runIsolatedDownload(
        url: task.downloadUrl,
        filePath: filePath,
        cancelToken: cancelToken,
        headers: Map<String, dynamic>.from(options.headers ?? const {}),
        expectedTotalBytes: task.totalBytes,
        onProgress: reportProgress,
        urlRefresher: () => _refreshDownloadUrl(task),
        onUrlChanged: (newUrl) {
          final current = _tasks.cast<DownloadTask?>().firstWhere(
            (candidate) => candidate?.id == task.id,
            orElse: () => null,
          );
          if (current != null && current.downloadUrl != newUrl) {
            _log.info('下载链接已更新: ${task.fileName}', tag: 'Download');
            _updateTask(current.copyWith(downloadUrl: newUrl), immediate: true);
          }
        },
        maxSegmentsPerFile: DownloadService.segmentsPerDownloadTask(
          _maxConcurrentDownloads,
        ),
      );

      _log.info(
        '下载完成: ${task.fileName} (${result.bytes} 字节, 续传自 ${result.resumedFrom} 字节)',
        tag: 'Download',
      );

      // 从 _tasks 获取当前版本以保留进度数据，并在需要时原地转码（文件名不变）
      final latestTask = _tasks.cast<DownloadTask?>().firstWhere(
        (candidate) => candidate?.id == task.id,
        orElse: () => null,
      );
      if (latestTask != null &&
          latestTask.status == DownloadStatus.downloading) {
        _updateTask(
          latestTask.copyWith(
            downloadedBytes: result.bytes,
            totalBytes: result.bytes,
          ),
          progressOnly: true,
        );
      }
      await _completeDownloadedFile(
        baseTask: latestTask ?? task,
        workDir: workDir,
        filePath: filePath,
        detachAutoTranscode: true,
      );
      if (identical(_cancelTokens[task.id], cancelToken)) {
        _cancelTokens.remove(task.id);
      }
    } catch (e) {
      if (e is DownloadCancelledException ||
          (e is DioException && e.type == DioExceptionType.cancel)) {
        _log.info('下载已取消: ${task.fileName}', tag: 'Download');
        final currentTask = _tasks.cast<DownloadTask?>().firstWhere(
          (candidate) => candidate?.id == task.id,
          orElse: () => null,
        );
        // A pause/resume or delete may have changed the state while the
        // download was unwinding. Do not overwrite that newer state.
        if (currentTask?.status == DownloadStatus.downloading) {
          var downloaded = currentTask!.downloadedBytes;
          try {
            final part = File(ResumableDownloader.partFilePath(filePath));
            if (await part.exists()) {
              downloaded = await ResumableDownloader.downloadedBytes(filePath);
            }
          } catch (_) {
            // The part file may already be gone; keep the last known progress.
          }
          _updateTask(
            currentTask.copyWith(
              status: DownloadStatus.paused,
              downloadedBytes: downloaded,
            ),
            immediate: true,
          );
        }
      } else if (e is DownloadFailedException) {
        _log.error('下载失败: ${task.fileName}, error=$e', tag: 'Download');
        await _refreshFailedTaskProgress(task.id, filePath);
        _markTaskFailedIfCurrent(task.id, e);
      } else if (e is PathNotFoundException) {
        _log.error(
          '路径不存在: ${task.fileName}, filePath=$filePath, error=$e',
          tag: 'Download',
        );
        _markTaskFailedIfCurrent(task.id, e);
      } else if (e is FileSystemException) {
        _log.error(
          '文件系统错误: ${task.fileName}, filePath=$filePath, error=$e',
          tag: 'Download',
        );
        _markTaskFailedIfCurrent(task.id, e);
      } else if (e is DioException) {
        _log.error(
          '网络错误: ${task.fileName}, type=${e.type}, message=${e.message}, url=${task.downloadUrl}',
          tag: 'Download',
        );
        _markTaskFailedIfCurrent(task.id, e);
      } else {
        _log.error('下载失败: ${task.fileName}, error=$e', tag: 'Download');
        _markTaskFailedIfCurrent(task.id, e);
      }
      if (identical(_cancelTokens[task.id], cancelToken)) {
        _cancelTokens.remove(task.id);
      }
    }
  }

  Future<void> pauseTask(String taskId) async {
    final task = _tasks.cast<DownloadTask?>().firstWhere(
      (candidate) => candidate?.id == taskId,
      orElse: () => null,
    );
    if (task == null ||
        (task.status != DownloadStatus.downloading &&
            task.status != DownloadStatus.pending)) {
      return;
    }

    // Mark pending tasks as paused as well, otherwise the queue can start
    // them after the user has requested a pause.
    _updateTask(task.copyWith(status: DownloadStatus.paused), immediate: true);
    final token = _cancelTokens[taskId];
    if (token != null) {
      token.cancel();
    }
  }

  Future<void> pauseTasks(Iterable<String> taskIds) async {
    final ids = taskIds.toSet();
    var changed = false;
    for (final task in _tasks.where((task) => ids.contains(task.id)).toList()) {
      if (task.status != DownloadStatus.downloading &&
          task.status != DownloadStatus.pending) {
        continue;
      }

      _updateTask(task.copyWith(status: DownloadStatus.paused));
      _cancelTokens[task.id]?.cancel();
      changed = true;
    }

    if (changed) {
      _saveTimer?.cancel();
      _saveTimer = null;
      _needsSave = false;
      await _saveTasks();
    }
  }

  Future<void> resumeTask(String taskId) async {
    final initialTask = _tasks.cast<DownloadTask?>().firstWhere(
      (candidate) => candidate?.id == taskId,
      orElse: () => null,
    );
    if (initialTask == null ||
        (initialTask.status != DownloadStatus.paused &&
            initialTask.status != DownloadStatus.failed)) {
      return;
    }

    await _waitForRunningDownload(taskId);
    final task = _tasks.cast<DownloadTask?>().firstWhere(
      (candidate) => candidate?.id == taskId,
      orElse: () => null,
    );
    if (task != null &&
        (task.status == DownloadStatus.paused ||
            task.status == DownloadStatus.failed)) {
      _updateTask(
        task.copyWith(status: DownloadStatus.pending, clearError: true),
        immediate: true,
      );
      unawaited(_processQueue());
    }
  }

  Future<void> resumeTasks(Iterable<String> taskIds) async {
    final ids = taskIds.toSet();
    final resumableIds = _tasks
        .where(
          (task) =>
              ids.contains(task.id) &&
              (task.status == DownloadStatus.paused ||
                  task.status == DownloadStatus.failed),
        )
        .map((task) => task.id)
        .toSet();
    await Future.wait(resumableIds.map(_waitForRunningDownload));
    var changed = false;
    for (final task in _tasks.where((task) => ids.contains(task.id)).toList()) {
      if (task.status != DownloadStatus.paused &&
          task.status != DownloadStatus.failed) {
        continue;
      }

      _updateTask(
        task.copyWith(status: DownloadStatus.pending, clearError: true),
      );
      changed = true;
    }

    if (changed) {
      _saveTimer?.cancel();
      _saveTimer = null;
      _needsSave = false;
      await _saveTasks();
      unawaited(_processQueue());
    }
  }

  Future<void> deleteTask(String taskId) async {
    DownloadTask? findTask() => _tasks.cast<DownloadTask?>().firstWhere(
      (candidate) => candidate?.id == taskId,
      orElse: () => null,
    );

    final initialTask = findTask();
    if (initialTask == null) return;
    final workId = initialTask.workId;

    // 取消下载
    final token = _cancelTokens[taskId];
    if (token != null) {
      token.cancel();
      _cancelTokens.remove(taskId);
    }
    // Wait for the background download isolate to unwind before cleaning up
    // its part file and sidecar, otherwise a late write could recreate them.
    await _waitForRunningDownload(taskId);

    var task = findTask();
    if (task == null) return;
    if (task.status == DownloadStatus.converting) {
      // A detached auto-transcode should be tracked by the post-download
      // future above, but wait on the file lock as a second consistency
      // boundary before deciding whether the final file exists.
      try {
        final workDir = await _getWorkDownloadDirectory(workId);
        await AudioTranscodeService.instance.runWithFileLock(
          workDir: Directory(workDir),
          relativePath: task.fileName,
          action: () async {},
        );
      } catch (_) {
        // Fall through and re-read the task state below.
      }
      task = findTask();
      if (task == null) return;
    }

    if (task.status == DownloadStatus.completed) {
      // 旧任务没有保存作品目录名。多个同编号目录时不能猜测要删哪一份。
      final root = await _getDownloadDirectory();
      Directory? work;
      await for (final entry in root.list(followLinks: false)) {
        if (entry is! Directory ||
            _localMetadataService.parseWorkFolder(entry)?.id != workId) {
          continue;
        }
        if (work != null) throw StateError('存在多个同编号作品目录，请先确认文件位置');
        work = entry;
      }
      // 新下载尚未重扫时没有目录元数据，只能删除实际下载所用的数字目录。
      final recordedName =
          task.workMetadata?[LocalWorkMetadataService.localWorkDirNameKey];
      final expectedName = recordedName is String && recordedName.isNotEmpty
          ? recordedName
          : workId.toString();
      if (work == null || p.basename(work.path) != expectedName) {
        throw StateError('作品目录已变化，请重新扫描后再删除');
      }
      await deleteFile(workId, task.fileName, workDirPath: work.path);
      return;
    }

    // A failed/paused task can still have a verified final file (for example,
    // a previous download whose transcode failed). Delete the file when it
    // exists, otherwise only remove the unfinished task and its part files.
    try {
      final workDir = await _getWorkDownloadDirectory(workId);
      final filePath = DownloadFilePathService.localPathForRelativePath(
        rootPath: workDir,
        relativePath: task.fileName,
      );
      if (await File(filePath).exists()) {
        await deleteFile(workId, task.fileName, workDirPath: workDir);
        return;
      }
    } catch (_) {
      // Fall through to task-only cleanup.
    }

    _tasks.removeWhere((t) => t.id == taskId);
    // 清理未完成下载留下的 part 文件与 sidecar 元数据
    try {
      final workDir = await _getWorkDownloadDirectory(workId);
      final filePath = DownloadFilePathService.localPathForRelativePath(
        rootPath: workDir,
        relativePath: task.fileName,
      );
      await ResumableDownloader.cleanup(filePath);
    } catch (_) {
      // Deleting a task should proceed even if cleanup fails.
    }
    await _saveTasks();
    _emitTasksSnapshot(stateChanged: true);
  }

  /// 删除单个文件（用于离线详情页）
  /// 删除后会清理空文件夹并同步任务列表
  Future<void> deleteFile(
    int workId,
    String relativePath, {
    String? workDirPath,
  }) async {
    try {
      final workDir = workDirPath ?? await _getWorkDownloadDirectory(workId);
      final matchingTasks = _tasks
          .where((t) => t.workId == workId && t.fileName == relativePath)
          .toList();
      for (final task in matchingTasks) {
        if (task.status == DownloadStatus.pending) {
          // Prevent the queue from starting this file while it is being
          // deleted. The task is removed after the file is gone.
          _updateTask(
            task.copyWith(status: DownloadStatus.paused),
            immediate: true,
          );
        } else if (task.status == DownloadStatus.downloading) {
          final token = _cancelTokens[task.id];
          if (token != null) {
            token.cancel();
            _cancelTokens.remove(task.id);
          }
          await _waitForRunningDownload(task.id);
        } else if (task.status == DownloadStatus.converting) {
          await _waitForRunningDownload(task.id);
        }
      }

      await AudioTranscodeService.instance.runWithFileLock(
        workDir: Directory(workDir),
        relativePath: relativePath,
        cleanupStaleTemps: true,
        action: () async {
          final file = File(
            DownloadFilePathService.localPathForRelativePath(
              rootPath: workDir,
              relativePath: relativePath,
            ),
          );

          if (!await file.exists()) {
            throw Exception('文件不存在');
          }

          final root = await Directory(workDir).resolveSymbolicLinks();
          if (!p.isWithin(root, await file.resolveSymbolicLinks()) ||
              await FileSystemEntity.isLink(file.path)) {
            throw FileSystemException('文件不在作品目录内', file.path);
          }

          // 删除文件（以及可能残留的未完成 part/sidecar）
          await file.delete();
          await ResumableDownloader.cleanup(file.path);
          _log.info('已删除文件: $relativePath', tag: 'Download');

          // 清理该文件的转码标记，避免标记残留
          try {
            await TranscodeMarkerService.instance.removeEntry(
              Directory(workDir),
              relativePath,
            );
          } catch (e) {
            _log.warning('清理转码标记失败: $relativePath ($e)', tag: 'Download');
          }

          // 文件已删除，对应的任务无论之前处于什么状态都不应继续存在。
          _tasks.removeWhere(
            (t) => t.workId == workId && t.fileName == relativePath,
          );

          // 清理空文件夹
          await _cleanEmptyDirectories(file.parent, workDir);

          // 扫描时忽略的文件也可能属于用户或正在下载。只逐个清理应用创建的
          // 元数据，最后以非递归删除保证并发新增的文件不会被带走。
          if (!_tasks.any((t) => t.workId == workId)) {
            try {
              final dir = Directory(workDir);
              final contents = await dir.list(followLinks: false).toList();
              if (contents.every(
                (entry) =>
                    entry is File &&
                    {
                      LocalWorkMetadataService.metadataFileName,
                      'cover.jpg',
                      TranscodeMarkerService.markerFileName,
                    }.contains(p.basename(entry.path)),
              )) {
                for (final entry in contents) {
                  await entry.delete();
                }
                await dir.delete();
              }
            } on FileSystemException catch (e) {
              _log.warning('保留未清理的作品目录: $e', tag: 'Download');
            }
          }
        },
      );

      await _saveTasks();
      _emitTasksSnapshot(stateChanged: true);
    } catch (e) {
      _log.error('删除文件失败: $e', tag: 'Download');
      rethrow;
    }
  }
}
