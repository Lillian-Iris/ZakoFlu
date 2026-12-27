part of 'download_service.dart';

extension DownloadServiceTasks on DownloadService {
  String _taskIdentity({
    required int workId,
    required String? hash,
    required String fileName,
  }) {
    return DownloadTask.createId(
      workId: workId,
      hash: hash,
      fileName: fileName,
    );
  }

  String _taskIdentityForTask(DownloadTask task) {
    return _taskIdentity(
      workId: task.workId,
      hash: task.hash,
      fileName: task.fileName,
    );
  }

  DownloadTask? _findTask({
    required int workId,
    required String? hash,
    required String fileName,
  }) {
    final identity = _taskIdentity(
      workId: workId,
      hash: hash,
      fileName: fileName,
    );
    for (final task in _tasks) {
      if (_taskIdentityForTask(task) == identity) return task;
    }
    return null;
  }

  // 添加下载任务
  Future<DownloadTask> addTask({
    required int workId,
    required String workTitle,
    required String fileName,
    required String downloadUrl,
    required String requestOwner,
    required String? hash,
    int? totalBytes,
    Map<String, dynamic>? workMetadata,
    String? coverUrl,
    String? relativePath, // 相对路径，用于按文件树组织
  }) {
    final safeFileName = relativePath != null && relativePath.isNotEmpty
        ? '${DownloadFilePathService.safeRelativePath(relativePath)}/'
              '${DownloadFilePathService.safePathSegment(fileName)}'
        : DownloadFilePathService.safeRelativePath(fileName);

    final identity = _taskIdentity(
      workId: workId,
      hash: hash,
      fileName: safeFileName,
    );
    final inFlight = _pendingTaskAdds[identity];
    if (inFlight != null) return inFlight;

    final operation = _addTaskInternal(
      workId: workId,
      workTitle: workTitle,
      fileName: safeFileName,
      downloadUrl: downloadUrl,
      requestOwner: requestOwner,
      hash: hash,
      totalBytes: totalBytes,
      workMetadata: workMetadata,
      coverUrl: coverUrl,
    );
    _pendingTaskAdds[identity] = operation;
    unawaited(
      operation.then<void>(
        (_) {
          if (identical(_pendingTaskAdds[identity], operation)) {
            _pendingTaskAdds.remove(identity);
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          if (identical(_pendingTaskAdds[identity], operation)) {
            _pendingTaskAdds.remove(identity);
          }
        },
      ),
    );
    return operation;
  }

  Future<DownloadTask> _addTaskInternal({
    required int workId,
    required String workTitle,
    required String fileName,
    required String downloadUrl,
    required String requestOwner,
    required String? hash,
    int? totalBytes,
    Map<String, dynamic>? workMetadata,
    String? coverUrl,
  }) async {
    // 检查是否已存在
    final existingTask = _findTask(
      workId: workId,
      hash: hash,
      fileName: fileName,
    );

    if (existingTask != null) {
      if (existingTask.status == DownloadStatus.completed) {
        // 如果任务已完成但没有元数据，更新元数据
        if (existingTask.workMetadata == null && workMetadata != null) {
          final updatedTask = existingTask.copyWith(workMetadata: workMetadata);
          _updateTask(updatedTask, immediate: true);
          // 保存元数据到硬盘
          await _saveWorkMetadata(workId, workMetadata, coverUrl, requestOwner);
          return updatedTask;
        }
        return existingTask;
      }
      // 如果任务存在但未完成，返回现有任务
      return existingTask;
    }

    // 检查缓存中是否已有此文件
    if (hash != null && hash.isNotEmpty) {
      final cachedFile = await CacheService.getCachedAudioFile(hash);
      if (cachedFile != null) {
        final workDir = await _getWorkDownloadDirectory(workId);
        final targetPath = DownloadFilePathService.localPathForRelativePath(
          rootPath: workDir,
          relativePath: fileName,
        );
        final targetFile = File(targetPath);

        // 确保目录存在
        await targetFile.parent.create(recursive: true);

        var usable = false;
        if (await targetFile.exists()) {
          final existingVerify = await _verifyDownloadedFile(
            targetPath,
            expectedBytes: totalBytes,
          );
          usable = existingVerify.success;
          if (!usable) {
            _log.warning(
              '缓存目标已损坏，重新复制: $targetPath '
              '(${existingVerify.detail ?? ''})',
              tag: 'Download',
            );
            await ResumableDownloader.cleanup(targetPath);
            await targetFile.delete();
          }
        }

        if (!await targetFile.exists()) {
          await File(cachedFile).copy(targetPath);
          final copiedVerify = await _verifyDownloadedFile(
            targetPath,
            expectedBytes: totalBytes,
          );
          usable = copiedVerify.success;
          if (!usable) {
            _log.warning(
              '缓存文件校验失败，改为网络下载: $cachedFile '
              '(${copiedVerify.detail ?? ''})',
              tag: 'Download',
            );
            await ResumableDownloader.cleanup(targetPath);
            await targetFile.delete();
          }
        }

        if (usable) {
          final actualBytes = await targetFile.length();
          final task = DownloadTask(
            id: _taskIdentity(workId: workId, hash: hash, fileName: fileName),
            workId: workId,
            workTitle: workTitle,
            fileName: fileName, // 使用包含路径的完整文件名
            downloadUrl: downloadUrl,
            requestOwner: requestOwner,
            hash: hash,
            totalBytes: actualBytes,
            downloadedBytes: actualBytes,
            // Let _completeDownloadedFile settle to converting/completed after
            // its normal verification and auto-transcode decision.
            status: DownloadStatus.downloading,
            createdAt: DateTime.now(),
            workMetadata: workMetadata,
          );

          _tasks.add(task);
          await _saveTasks();
          _emitTasksSnapshot(stateChanged: true);

          // 保存作品元数据到硬盘
          if (workMetadata != null) {
            await _saveWorkMetadata(
              workId,
              workMetadata,
              coverUrl,
              requestOwner,
            );
          }

          return _completeDownloadedFile(
            baseTask: task,
            workDir: workDir,
            filePath: targetPath,
            detachAutoTranscode: true,
          );
        }
      }
    }

    final task = DownloadTask(
      id: _taskIdentity(workId: workId, hash: hash, fileName: fileName),
      workId: workId,
      workTitle: workTitle,
      fileName: fileName,
      downloadUrl: downloadUrl,
      requestOwner: requestOwner,
      hash: hash,
      totalBytes: totalBytes,
      createdAt: DateTime.now(),
      workMetadata: workMetadata,
    );

    _tasks.add(task);
    _emitTasksSnapshot(stateChanged: true);

    // 添加任务后立即保存
    await _saveTasks();

    // 保存作品元数据到硬盘
    if (workMetadata != null) {
      await _saveWorkMetadata(workId, workMetadata, coverUrl, requestOwner);
    }

    // 自动开始下载（通过队列调度）
    unawaited(_processQueue());

    return task;
  }

  /// 处理下载队列：确保活跃下载数不超过上限
  Future<void> _processQueue() async {
    if (_isProcessingQueue) return;
    _isProcessingQueue = true;
    try {
      // 获取所有等待中的任务
      final pendingTasks = _tasks
          .where((t) => t.status == DownloadStatus.pending)
          .toList();

      if (pendingTasks.isNotEmpty) {
        _log.debug(
          '调度下载队列: ${pendingTasks.length} 个等待中, $_activeDownloadCount/$_maxConcurrentDownloads 个进行中',
          tag: 'Download',
        );
      }

      for (final task in pendingTasks) {
        if (_activeDownloadCount >= _maxConcurrentDownloads) break;
        if (_runningDownloads.containsKey(task.id)) continue;
        _activeDownloadCount++;
        final download = _startDownload(task);
        _runningDownloads[task.id] = download;
        unawaited(_finishDownload(task.id, download));
      }
    } finally {
      _isProcessingQueue = false;
    }
  }

  Future<void> _finishDownload(String taskId, Future<void> download) async {
    try {
      await download;
    } catch (e) {
      // _startDownload normally records its own failures. This also covers
      // setup errors that occur before its main try/catch block.
      _log.error('下载任务异常退出: taskId=$taskId, error=$e', tag: 'Download');
      final task = _tasks.cast<DownloadTask?>().firstWhere(
        (candidate) => candidate?.id == taskId,
        orElse: () => null,
      );
      if (task?.status == DownloadStatus.downloading) {
        _updateTask(
          task!.copyWith(status: DownloadStatus.failed, error: e.toString()),
          immediate: true,
        );
      }
    } finally {
      if (identical(_runningDownloads[taskId], download)) {
        _runningDownloads.remove(taskId);
      }
      _activeDownloadCount--;
      unawaited(_processQueue()); // 完成后继续调度
    }
  }

  Future<void> _waitForRunningDownload(String taskId) async {
    while (true) {
      final download = _runningDownloads[taskId];
      final postDownload = _postDownloadTasks[taskId];
      if (download == null && postDownload == null) return;
      if (download != null) {
        try {
          await download;
        } catch (_) {
          // The download service records the failure; resume can still retry it.
        }
      }
      final currentPostDownload = _postDownloadTasks[taskId];
      if (currentPostDownload != null) {
        try {
          await currentPostDownload;
        } catch (_) {
          // Detached transcode failures are recorded on the task.
        }
      }
      if (!_runningDownloads.containsKey(taskId) &&
          !_postDownloadTasks.containsKey(taskId)) {
        return;
      }
    }
  }

  void _trackPostDownload(String taskId, Future<void> work) {
    _postDownloadTasks[taskId] = work;
    unawaited(
      work.then<void>(
        (_) {
          if (identical(_postDownloadTasks[taskId], work)) {
            _postDownloadTasks.remove(taskId);
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          if (identical(_postDownloadTasks[taskId], work)) {
            _postDownloadTasks.remove(taskId);
          }
          _log.error('后台转码任务异常: taskId=$taskId, error=$error', tag: 'Download');
        },
      ),
    );
  }

  void _markTaskFailedIfCurrent(String taskId, Object error) {
    final currentTask = _tasks.cast<DownloadTask?>().firstWhere(
      (candidate) => candidate?.id == taskId,
      orElse: () => null,
    );
    if (currentTask?.status == DownloadStatus.downloading) {
      _updateTask(
        currentTask!.copyWith(
          status: DownloadStatus.failed,
          error: error.toString(),
        ),
        immediate: true,
      );
    }
  }

  /// Best-effort: keep the task's saved byte progress in sync with the part
  /// file so a failed task shows how much is already resumable.
  Future<void> _refreshFailedTaskProgress(
    String taskId,
    String filePath,
  ) async {
    try {
      final part = File(ResumableDownloader.partFilePath(filePath));
      if (!await part.exists()) return;
      final size = await ResumableDownloader.downloadedBytes(filePath);
      final currentTask = _tasks.cast<DownloadTask?>().firstWhere(
        (candidate) => candidate?.id == taskId,
        orElse: () => null,
      );
      if (currentTask != null &&
          currentTask.status == DownloadStatus.downloading &&
          currentTask.downloadedBytes != size) {
        _updateTask(
          currentTask.copyWith(downloadedBytes: size),
          progressOnly: true,
        );
      }
    } catch (_) {
      // Progress refresh is best-effort; keep the last known byte count.
    }
  }

  /// Re-fetches /api/tracks/{workId} after a 403/404/410 on the stored
  /// download URL and returns the refreshed media URL when it changed.
  Future<String?> _refreshDownloadUrl(DownloadTask task) async {
    final api = KikoeruApiService();
    try {
      final tracks = await api.getWorkTracks(task.workId, forceRefresh: true);
      final wantedHash = task.hash?.trim();
      Map<dynamic, dynamic>? matched;
      if (wantedHash != null && wantedHash.isNotEmpty) {
        for (final raw in tracks) {
          if (raw is Map && raw['hash']?.toString() == wantedHash) {
            matched = raw;
            break;
          }
        }
      }
      matched ??= _findTrackByTitle(tracks, task.fileName);
      if (matched == null) {
        _log.warning('刷新下载链接失败: 未在文件列表中找到 ${task.fileName}', tag: 'Download');
        return null;
      }
      var url = matched['mediaDownloadUrl']?.toString() ?? '';
      if (url.isEmpty) {
        final hash = matched['hash']?.toString() ?? '';
        final title = matched['title']?.toString() ?? p.basename(task.fileName);
        final hostRaw = StorageService.getString('server_host') ?? '';
        if (hostRaw.isNotEmpty && hash.isNotEmpty) {
          var host = hostRaw;
          if (!host.startsWith('http://') && !host.startsWith('https://')) {
            final local =
                host.startsWith('localhost') ||
                host.startsWith('127.0.0.1') ||
                host.startsWith('192.168.');
            host = local ? 'http://$host' : 'https://$host';
          }
          host = host.replaceAll(RegExp(r'/+$'), '');
          url = '$host/api/media/download/$hash/${Uri.encodeComponent(title)}';
          final token = StorageService.getString('auth_token') ?? '';
          if (token.isNotEmpty && !url.contains('token=')) {
            url = '$url?token=$token';
          }
        }
      }
      if (url.isEmpty) return null;
      _log.info('已刷新下载链接: ${task.fileName}', tag: 'Download');
      return url;
    } catch (e) {
      _log.warning('刷新下载链接失败: ${task.fileName} ($e)', tag: 'Download');
      return null;
    } finally {
      api.dispose();
    }
  }
}
