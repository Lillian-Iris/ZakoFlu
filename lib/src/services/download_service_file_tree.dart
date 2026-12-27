part of 'download_service.dart';

extension DownloadServiceFileTree on DownloadService {
  /// 递归清理空文件夹
  Future<void> _cleanEmptyDirectories(Directory dir, String workDir) async {
    try {
      // 不要删除作品根目录
      if (dir.path == workDir) {
        return;
      }

      // 检查目录是否为空
      final contents = await dir.list().toList();
      if (contents.isEmpty) {
        _log.debug('清理空文件夹: ${dir.path}', tag: 'Download');
        await dir.delete();

        // 递归检查父目录
        await _cleanEmptyDirectories(dir.parent, workDir);
      }
    } catch (e) {
      _log.error('清理空文件夹失败: $e', tag: 'Download');
    }
  }

  Future<List<DownloadTask>> getWorkTasks(int workId) async {
    return _tasks.where((t) => t.workId == workId).toList();
  }

  Future<String?> getDownloadedFilePath(int workId, String? hash) async {
    if (hash == null) return null;

    final task = _tasks.firstWhere(
      (t) =>
          t.workId == workId &&
          t.hash == hash &&
          t.status == DownloadStatus.completed,
      orElse: () => DownloadTask(
        id: '',
        workId: 0,
        workTitle: '',
        fileName: '',
        downloadUrl: '',
        createdAt: DateTime.now(),
      ),
    );

    if (task.id.isEmpty) return null;

    final root = await _getDownloadDirectory();
    final workDir = p.join(root.path, workId.toString());
    final file = File(
      DownloadFilePathService.localPathForRelativePath(
        rootPath: workDir,
        relativePath: task.fileName,
      ),
    );
    if (await file.exists()) {
      return file.path;
    }
    return null;
  }

  void _emitTasksSnapshot({required bool stateChanged}) {
    final snapshot = List<DownloadTask>.from(_tasks);
    _tasksController.add(snapshot);
    if (stateChanged) {
      _taskStateController.add(List<DownloadTask>.from(snapshot));
    }
    unawaited(DownloadForegroundService.sync(hasActiveDownloads));
  }

  void _queueProgressNotification() {
    _progressNotifyPending = true;
    if (_progressNotifyTimer != null) return;
    // 立即发出第一帧进度，之后在窗口内的多次进度合并为一次，避免高并发时
    // 几十个任务各自广播导致 UI 每 500ms 重建几十次。
    _emitTasksSnapshot(stateChanged: false);
    _progressNotifyPending = false;
    _progressNotifyTimer = Timer(DownloadService._progressNotifyInterval, () {
      _progressNotifyTimer = null;
      if (_progressNotifyPending) {
        _queueProgressNotification();
      }
    });
  }

  void _updateTask(
    DownloadTask updatedTask, {
    bool immediate = false,
    bool progressOnly = false,
  }) {
    final index = _tasks.indexWhere((t) => t.id == updatedTask.id);
    if (index == -1) return;
    _tasks[index] = updatedTask;
    if (progressOnly) {
      _queueProgressNotification();
    } else {
      _progressNotifyPending = false;
      _emitTasksSnapshot(stateChanged: true);
    }

    // 对于下载进度更新，使用延迟保存避免频繁 I/O
    if (immediate) {
      _saveTasks();
    } else {
      _scheduleDelayedSave();
    }
  }

  // 延迟合并保存：首次进度更新后 2 秒写盘，期间不重置计时器，
  // 否则几十个任务持续更新会让保存永远被推迟。
  void _scheduleDelayedSave() {
    _needsSave = true;
    if (_saveTimer != null) return;
    _saveTimer = Timer(const Duration(seconds: 2), () {
      _saveTimer = null;
      if (_needsSave) {
        _needsSave = false;
        _saveTasks();
      }
    });
  }

  // 升级旧版本的作品文件夹（尝试从 API 获取元数据）
  Future<void> _upgradeOldWorkFolders(Map<int, Directory> workFolders) async {
    for (final entry in workFolders.entries) {
      final workId = entry.key;
      final workDir = entry.value;

      // 检查是否已有元数据文件
      final metadataFile = _workMetadataFile(workDir);
      if (await metadataFile.exists()) {
        continue; // 已有元数据，跳过
      }

      _log.info('发现本地作品文件夹，尝试补全元数据: RJ$workId', tag: 'Download');

      try {
        // 创建 API 服务实例尝试获取元数据
        final apiService = KikoeruApiService();

        // 获取作品详情
        final workData = await apiService.getWork(workId);

        // 获取文件树
        final tracks = await apiService.getWorkTracks(workId);

        // 将 tracks 转换为 children 格式并添加到 workData
        workData['children'] = tracks;

        // 保存元数据（使用相对路径）
        workData[LocalWorkMetadataService.localWorkDirNameKey] = p.basename(
          workDir.path,
        );
        workData['localCoverPath'] = 'cover.jpg';
        await _writeWorkMetadataFile(metadataFile, workData);
        _log.info('已保存作品元数据: RJ$workId', tag: 'Download');

        // 下载封面（使用高清封面 URL）
        final host = StorageService.getString('server_host') ?? '';
        final token = StorageService.getString('auth_token') ?? '';

        if (host.isNotEmpty) {
          String normalizedHost = host;
          if (!host.startsWith('http://') && !host.startsWith('https://')) {
            normalizedHost = 'https://$host';
          }

          final coverUrl = token.isNotEmpty
              ? '$normalizedHost/api/cover/$workId?token=$token'
              : '$normalizedHost/api/cover/$workId';

          await _downloadCoverImage(
            workId,
            coverUrl,
            owner: DownloadService.currentRequestOwner(),
            workDirPath: workDir.path,
          );
          _log.info('已下载作品封面: RJ$workId', tag: 'Download');
        }

        // 尝试组织文件树结构
        await _organizeFilesIntoTree(workId, workDir, tracks);

        _log.info('作品升级成功: RJ$workId', tag: 'Download');
      } catch (e) {
        _log.warning('在线补全作品元数据失败，改用本地基础元数据 RJ$workId: $e', tag: 'Download');
        try {
          final importedMetadata = await _localMetadataService
              .loadImportedMetadata(workDir: workDir, workId: workId);
          final fallbackMetadata = await _localMetadataService
              .buildFallbackMetadata(
                workId: workId,
                workDir: workDir,
                directoryName: p.basename(workDir.path),
                existingMetadata: importedMetadata,
              );
          await _writeWorkMetadataFile(metadataFile, fallbackMetadata);
          _log.info('已生成本地作品基础元数据: RJ$workId', tag: 'Download');
        } catch (fallbackError) {
          _log.error(
            '生成本地作品基础元数据失败 RJ$workId: $fallbackError',
            tag: 'Download',
          );
        }
      }
    }
  }

  // 将扁平的文件结构组织成树形结构
  Future<void> _organizeFilesIntoTree(
    int workId,
    Directory workDir,
    List<dynamic> tracks,
  ) async {
    try {
      // 构建文件树映射：hash -> 相对路径
      final Map<String, String> hashToPath = {};

      void buildPathMap(List<dynamic> items, String parentPath) {
        for (final item in items) {
          final type = item['type'] as String?;
          final title =
              item['title'] as String? ?? item['name'] as String? ?? '';
          final hash = item['hash'] as String?;

          if (type == 'folder') {
            // 文件夹，递归处理子项
            final folderPath = parentPath.isEmpty
                ? title
                : '$parentPath/$title';
            final children = item['children'] as List<dynamic>?;
            if (children != null) {
              buildPathMap(children, folderPath);
            }
          } else if (hash != null) {
            // 文件，记录路径映射
            final filePath = parentPath.isEmpty ? title : '$parentPath/$title';
            hashToPath[hash] = filePath;
          }
        }
      }

      buildPathMap(tracks, '');

      // 扫描工作目录中的所有文件
      await for (final entity in workDir.list()) {
        if (entity is File) {
          final fileName = entity.path.split(Platform.pathSeparator).last;

          // 跳过元数据和封面文件
          if (fileName == 'work_metadata.json' || fileName == 'cover.jpg') {
            continue;
          }

          // 尝试从文件树中找到对应的路径
          String? targetPath;
          for (final entry in hashToPath.entries) {
            final expectedFileName = entry.value.split('/').last;
            if (expectedFileName == fileName) {
              targetPath = entry.value;
              break;
            }
          }

          // 如果找到了对应路径且包含目录，则移动文件
          if (targetPath != null && targetPath.contains('/')) {
            final targetFile = File(
              DownloadFilePathService.localPathForRelativePath(
                rootPath: workDir.path,
                relativePath: DownloadFilePathService.safeRelativePath(
                  targetPath,
                ),
              ),
            );

            // 创建目标目录
            await targetFile.parent.create(recursive: true);

            // 移动文件
            try {
              await entity.rename(targetFile.path);
              _log.info('文件已重新组织: $fileName -> $targetPath', tag: 'Download');
            } catch (e) {
              // 如果 rename 失败（跨文件系统），尝试复制后删除
              await entity.copy(targetFile.path);
              await entity.delete();
              _log.info(
                '文件已复制并重新组织: $fileName -> $targetPath',
                tag: 'Download',
              );
            }
          }
        }
      }

      _log.info('文件树结构组织完成: RJ$workId', tag: 'Download');
    } catch (e) {
      _log.error('组织文件树失败 RJ$workId: $e', tag: 'Download');
      // 失败不影响继续运行
    }
  }

  /// 同步磁盘文件到 work_metadata.json 的 children 文件树
  /// 确保手动添加的文件也能在离线浏览器中正确显示
  Future<void> _syncFileTreeWithDisk(int workId, Directory workDir) async {
    // 1. 收集磁盘上所有实际文件的相对路径
    final diskFiles = <String, File>{};

    Future<void> collectFiles(Directory dir, String relativePath) async {
      await for (final entity in dir.list()) {
        if (entity is File) {
          final fileName = entity.path.split(Platform.pathSeparator).last;
          // 跳过元数据、封面和临时下载文件
          if (LocalWorkMetadataService.shouldSkipMetadataFile(
            fileName,
            isRoot: relativePath.isEmpty,
          )) {
            continue;
          }
          final fullName = relativePath.isEmpty
              ? fileName
              : '$relativePath/$fileName';
          diskFiles[fullName] = entity;
        } else if (entity is Directory) {
          final dirName = entity.path.split(Platform.pathSeparator).last;
          final subPath = relativePath.isEmpty
              ? dirName
              : '$relativePath/$dirName';
          await collectFiles(entity, subPath);
        }
      }
    }

    await collectFiles(workDir, '');
    if (diskFiles.isEmpty) return;

    // 2. 加载现有元数据
    final metadataFile = _workMetadataFile(workDir);
    Map<String, dynamic>? metadata;

    if (await metadataFile.exists()) {
      try {
        metadata =
            jsonDecode(await metadataFile.readAsString())
                as Map<String, dynamic>;
      } catch (e) {
        _log.error('读取元数据失败: RJ$workId, $e', tag: 'Download');
      }
    }

    bool metadataCreated = false;
    bool metadataChanged = false;
    if (metadata == null) {
      // 没有任何元数据，创建基础元数据
      metadata = await _localMetadataService.buildFallbackMetadata(
        workId: workId,
        workDir: workDir,
        directoryName: p.basename(workDir.path),
      );
      metadataCreated = true;
    } else {
      if (_metadataIdAsPositiveInt(metadata['id']) == null) {
        metadata['id'] = workId;
        metadataChanged = true;
      }
      if (metadata[LocalWorkMetadataService.localWorkDirNameKey] !=
          p.basename(workDir.path)) {
        metadata[LocalWorkMetadataService.localWorkDirNameKey] = p.basename(
          workDir.path,
        );
        metadataChanged = true;
      }

      final detectedCover = await _localMetadataService.detectCoverRelativePath(
        workDir,
        metadata['localCoverPath'],
      );
      if (detectedCover != null &&
          metadata['localCoverPath'] != detectedCover) {
        metadata['localCoverPath'] = detectedCover;
        metadataChanged = true;
      }
    }

    // 3. 收集已有文件树中所有文件的相对路径
    final existingChildren = (metadata['children'] as List<dynamic>?) ?? [];
    final knownPaths = <String>{};

    void collectKnownPaths(List<dynamic> items, String parentPath) {
      for (final item in items) {
        if (item is! Map<String, dynamic>) continue;
        final type = item['type'] as String? ?? '';
        if (type == 'folder') {
          final folderPath = DownloadFilePathService.localRelativePathForItem(
            item,
            parentPath,
          );
          final children = item['children'] as List<dynamic>?;
          if (children != null) {
            collectKnownPaths(children, folderPath);
          }
        } else {
          knownPaths.add(
            DownloadFilePathService.localRelativePathForItem(item, parentPath),
          );
        }
      }
    }

    collectKnownPaths(existingChildren, '');

    // 4. 找出磁盘上有但文件树中没有的文件
    final newFiles = <String, File>{};
    for (final entry in diskFiles.entries) {
      if (!knownPaths.contains(entry.key)) {
        newFiles[entry.key] = entry.value;
      }
    }

    if (newFiles.isEmpty && !metadataCreated && !metadataChanged) return;

    // 5. 将新文件添加到 children 树中的正确位置
    final mutableChildren = List<dynamic>.from(existingChildren);

    for (final entry in newFiles.entries) {
      final relativePath = entry.key;
      final file = entry.value;
      final parts = relativePath.split('/');

      final fileType = FileIconUtils.inferFileType(parts.last);
      final syntheticHash = 'local:$relativePath';

      int? fileSize;
      try {
        fileSize = await file.length();
      } catch (_) {
        // Size is optional metadata; keep the entry if stat fails.
      }

      final fileEntry = <String, dynamic>{
        'type': fileType,
        'title': parts.last,
        'hash': syntheticHash,
        'localRelativePath': relativePath,
        'relativePath': relativePath,
        if (fileSize != null) 'size': fileSize,
      };

      if (parts.length == 1) {
        // 根级别文件
        mutableChildren.add(fileEntry);
      } else {
        // 嵌套文件，确保父文件夹存在
        var currentLevel = mutableChildren;
        for (var i = 0; i < parts.length - 1; i++) {
          final folderName = parts[i];
          // 查找或创建文件夹
          Map<String, dynamic>? folder;
          for (final item in currentLevel) {
            if (item is Map<String, dynamic> &&
                item['type'] == 'folder' &&
                item['title'] == folderName) {
              folder = item;
              break;
            }
          }

          if (folder == null) {
            folder = <String, dynamic>{
              'type': 'folder',
              'title': folderName,
              'localRelativePath': parts.take(i + 1).join('/'),
              'children': <dynamic>[],
            };
            currentLevel.add(folder);
          } else if (folder['children'] == null) {
            folder['children'] = <dynamic>[];
          }
          currentLevel = folder['children'] as List<dynamic>;
        }
        currentLevel.add(fileEntry);
      }

      _log.info('添加手动文件到文件树: $relativePath (RJ$workId)', tag: 'Download');
    }

    if (newFiles.isNotEmpty || metadataCreated || metadataChanged) {
      metadata['children'] = mutableChildren;
      await _writeWorkMetadataFile(metadataFile, metadata);
      _log.info(
        '已更新作品文件树: RJ$workId, 新增 ${newFiles.length} 个文件',
        tag: 'Download',
      );
    }
  }

  Future<void> _loadTasks() async {
    try {
      final tasksJson = await _taskStorage.read();
      if (tasksJson != null) {
        final decoded = jsonDecode(tasksJson);
        if (decoded is! List) {
          _log.error('加载下载任务失败: 任务文件不是列表', tag: 'Download');
          return;
        }
        var taskIdsMigrated = false;
        var droppedEntries = false;
        final loadedTasks = <DownloadTask>[];
        for (final json in decoded) {
          try {
            if (json is! Map) {
              droppedEntries = true;
              continue;
            }
            final taskJson = Map<String, dynamic>.from(json);
            final task = DownloadTask.fromJson(taskJson);
            if (taskJson['id'] != task.id) taskIdsMigrated = true;
            loadedTasks.add(task);
          } catch (e) {
            droppedEntries = true;
            _log.warning('跳过损坏的下载任务记录: $e', tag: 'Download');
          }
        }
        final uniqueTasks = <String, DownloadTask>{};
        for (final task in loadedTasks) {
          final identity = _taskIdentityForTask(task);
          final existing = uniqueTasks[identity];
          if (existing == null ||
              _taskStatusPriority(task.status) >
                  _taskStatusPriority(existing.status)) {
            uniqueTasks[identity] = task;
          }
        }

        _tasks
          ..clear()
          ..addAll(uniqueTasks.values);
        if (taskIdsMigrated ||
            droppedEntries ||
            uniqueTasks.length != loadedTasks.length) {
          await _saveTasks();
          _log.info(
            '已迁移下载任务身份并清理重复项: '
            '${loadedTasks.length - uniqueTasks.length} 个重复任务',
            tag: 'Download',
          );
        }
      }
    } catch (e) {
      _log.error('加载下载任务失败: $e', tag: 'Download');
    }
  }

  int _taskStatusPriority(DownloadStatus status) {
    switch (status) {
      case DownloadStatus.completed:
        return 4;
      case DownloadStatus.converting:
        return 3;
      case DownloadStatus.downloading:
        return 3;
      case DownloadStatus.pending:
        return 2;
      case DownloadStatus.paused:
        return 1;
      case DownloadStatus.failed:
        return 0;
    }
  }

  // 从硬盘加载元数据并补充到任务中
  /// 公开方法：从硬盘完全同步下载任务
  /// 扫描硬盘文件系统，删除不存在的任务，添加新发现的文件
  /// 用于手动刷新，确保下载完成界面与硬盘文件完全一致
  Future<void> reloadMetadataFromDisk() async {
    try {
      _log.info('开始从硬盘同步任务...', tag: 'Download');

      // 获取下载目录
      final downloadDir = await _getDownloadDirectory();
      if (!await downloadDir.exists()) {
        throw FileSystemException('下载目录不可用，保留已完成任务', downloadDir.path);
      }

      // 扫描硬盘上所有的作品文件夹
      final workFolders = <int, Directory>{};
      var ignoredDirectoryCount = 0;
      await for (final entity in downloadDir.list()) {
        if (entity is! Directory) continue;

        final folder = _localMetadataService.parseWorkFolder(entity);
        if (folder != null) {
          workFolders[folder.id] = entity;
        } else {
          ignoredDirectoryCount++;
          _log.debug('忽略无法识别为作品的目录: ${entity.path}', tag: 'Download');
        }
      }

      _log.info(
        '发现 ${workFolders.length} 个作品文件夹，忽略 $ignoredDirectoryCount 个目录',
        tag: 'Download',
      );

      // 第一步：删除硬盘上不存在的已完成任务。
      // 逐文件 exists 在大媒体库上很慢，这里用有限并发批量检查，
      // 避免几百上千个文件串行等待文件系统。
      final completedTasks = _tasks
          .where((t) => t.status == DownloadStatus.completed)
          .toList();
      final tasksToRemove = <String>[];
      var nextTaskIndex = 0;
      Future<void> checkTasksWorker() async {
        while (true) {
          final index = nextTaskIndex++;
          if (index >= completedTasks.length) return;
          final task = completedTasks[index];
          final workDir = workFolders[task.workId];
          if (workDir == null) {
            tasksToRemove.add(task.id);
            _log.warning('作品文件夹不存在，删除任务: ${task.workTitle}', tag: 'Download');
            continue;
          }
          final file = File(
            DownloadFilePathService.localPathForRelativePath(
              rootPath: workDir.path,
              relativePath: task.fileName,
            ),
          );
          if (!await file.exists()) {
            tasksToRemove.add(task.id);
            _log.warning('文件不存在，删除任务: ${task.fileName}', tag: 'Download');
          }
        }
      }

      final workerCount = completedTasks.length < 16
          ? completedTasks.length
          : 16;
      if (workerCount > 0) {
        await Future.wait(
          List.generate(workerCount, (_) => checkTasksWorker()),
        );
      }

      // 执行删除
      if (tasksToRemove.isNotEmpty) {
        if (!await downloadDir.exists()) {
          throw FileSystemException('下载目录不可用，保留已完成任务', downloadDir.path);
        }
        _tasks.removeWhere((t) => tasksToRemove.contains(t.id));
        _log.info('删除了 ${tasksToRemove.length} 个不存在的任务', tag: 'Download');
      }

      // 第二步：检查并升级旧版本文件（没有元数据的文件）
      await _upgradeOldWorkFolders(workFolders);

      // 第三步：同步磁盘文件到文件树（确保手动添加的文件能正确显示）
      for (final entry in workFolders.entries) {
        try {
          await _syncFileTreeWithDisk(entry.key, entry.value);
        } catch (e) {
          _log.error('同步文件树失败 RJ${entry.key}: $e', tag: 'Download');
        }
      }

      // Cache metadata per work for the rest of the sync so each
      // work_metadata.json is parsed at most once instead of once per task.
      final metadataCache = <int, Map<String, dynamic>?>{};
      Future<Map<String, dynamic>?> metadataFor(int workId) async {
        if (metadataCache.containsKey(workId)) {
          return metadataCache[workId];
        }
        final loaded = await _loadWorkMetadata(
          workId,
          workDir: workFolders[workId],
        );
        metadataCache[workId] = loaded;
        return loaded;
      }

      // Index existing tasks by work + file path for O(1) lookups while
      // scanning large libraries.
      final taskKeys = <String>{
        for (final task in _tasks) '${task.workId}\u0000${task.fileName}',
      };

      // 第四步：扫描硬盘上的所有文件，添加新发现的任务
      final newTasks = <DownloadTask>[];
      for (final entry in workFolders.entries) {
        final workId = entry.key;
        final workDir = entry.value;

        // 加载元数据（现在可能已经通过升级创建了）
        final metadata = await metadataFor(workId);
        final workTitle = metadata?['title'] as String? ?? 'RJ$workId';
        if (metadata == null) {
          _log.warning(
            '扫描作品文件时未加载到元数据，将创建无详情任务: workId=$workId, dir=${workDir.path}',
            tag: 'Download',
          );
        }

        // 递归扫描文件夹中的所有文件
        Future<void> scanDirectory(Directory dir, String relativePath) async {
          await for (final entity in dir.list()) {
            if (entity is File) {
              final fileName = entity.path.split(Platform.pathSeparator).last;

              // 跳过元数据、封面和临时下载文件
              if (LocalWorkMetadataService.shouldSkipMetadataFile(
                fileName,
                isRoot: relativePath.isEmpty,
              )) {
                continue;
              }

              // 构建相对路径下的文件名
              final fullFileName = relativePath.isEmpty
                  ? fileName
                  : '$relativePath/$fileName';

              // 检查该文件是否已有对应的任务
              final taskKey = '$workId\u0000$fullFileName';
              if (!taskKeys.contains(taskKey)) {
                // 发现新文件，创建任务；一次 stat 拿到大小与修改时间
                final stat = await entity.stat();
                final modified = stat.modified;
                final newTask = DownloadTask(
                  id: DownloadTask.createId(
                    workId: workId,
                    hash: null,
                    fileName: fullFileName,
                  ),
                  workId: workId,
                  workTitle: workTitle,
                  fileName: fullFileName,
                  downloadUrl: '', // 硬盘扫描的任务没有下载URL
                  status: DownloadStatus.completed,
                  totalBytes: stat.size,
                  downloadedBytes: stat.size,
                  createdAt: modified,
                  completedAt: modified,
                  workMetadata:
                      metadata ??
                      {
                        LocalWorkMetadataService.localWorkDirNameKey: p
                            .basename(workDir.path),
                      },
                );
                newTasks.add(newTask);
                taskKeys.add(taskKey);
                _log.info('发现新文件: $fullFileName ($workTitle)', tag: 'Download');
              }
            } else if (entity is Directory) {
              // 递归扫描子目录
              final dirName = entity.path.split(Platform.pathSeparator).last;
              final subPath = relativePath.isEmpty
                  ? dirName
                  : '$relativePath/$dirName';
              await scanDirectory(entity, subPath);
            }
          }
        }

        await scanDirectory(workDir, '');
      }

      // 添加新任务
      if (newTasks.isNotEmpty) {
        _tasks.addAll(newTasks);
        _log.info('添加了 ${newTasks.length} 个新任务', tag: 'Download');
      }

      // 第五步：为所有已完成任务更新元数据（包含新同步的文件树）。
      // 同一作品只读取一次元数据，并让任务共享同一份只读映射。
      for (var i = 0; i < _tasks.length; i++) {
        final task = _tasks[i];
        if (task.status == DownloadStatus.completed) {
          final metadata = await metadataFor(task.workId);
          if (metadata != null) {
            _tasks[i] = task.copyWith(workMetadata: metadata);
          } else {
            _log.warning(
              '完成任务仍缺少元数据: workId=${task.workId}, task=${task.id}, '
              'file=${task.fileName}',
              tag: 'Download',
            );
          }
        }
      }

      // 通知更新；仅在有结构变化时写回任务列表，避免每次启动都序列化写盘
      _emitTasksSnapshot(stateChanged: true);
      if (tasksToRemove.isNotEmpty || newTasks.isNotEmpty) {
        await _saveTasks();
      }

      _log.info(
        '同步完成：删除 ${tasksToRemove.length} 个，新增 ${newTasks.length} 个',
        tag: 'Download',
      );
    } catch (e) {
      _log.error('从硬盘同步任务失败: $e', tag: 'Download');
      rethrow;
    }
  }

  Future<void> _saveTasks() async {
    try {
      final tasksJson = jsonEncode(_tasks.map((t) => t.toJson()).toList());
      await _taskStorage.write(tasksJson);
    } catch (e) {
      _log.error('保存下载任务失败: $e', tag: 'Download');
    }
  }

  void dispose() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _progressNotifyTimer?.cancel();
    _progressNotifyTimer = null;
    _tasksController.close();
    _taskStateController.close();
    for (final token in _cancelTokens.values) {
      token.cancel();
    }
    _cancelTokens.clear();

    // 确保最后保存一次
    if (_needsSave) {
      _saveTasks();
    }
  }
}
