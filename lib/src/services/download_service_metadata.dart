part of 'download_service.dart';

extension DownloadServiceMetadata on DownloadService {
  Future<String> _getWorkDownloadDirectory(int workId) async {
    final downloadDir = await _getDownloadDirectory();
    final workDir = Directory(p.join(downloadDir.path, workId.toString()));
    if (!await workDir.exists()) {
      // Never recreate an offline custom download root.
      await workDir.create();
    }
    return workDir.path;
  }

  File _workMetadataFile(Directory workDir) {
    return File(
      p.join(workDir.path, LocalWorkMetadataService.metadataFileName),
    );
  }

  Future<void> _writeWorkMetadataFile(
    File file,
    Map<String, dynamic> metadata,
  ) {
    final key = file.path;
    final previous = _metadataWriteTails[key];
    final completer = Completer<void>();
    _metadataWriteTails[key] = completer.future;
    return () async {
      try {
        if (previous != null) await previous;
        await writeTextFileAtomically(file, jsonEncode(metadata));
      } finally {
        completer.complete();
        if (identical(_metadataWriteTails[key], completer.future)) {
          _metadataWriteTails.remove(key);
        }
      }
    }();
  }

  Directory _workDirectoryForMetadata(
    Directory downloadDir,
    int workId,
    Map<String, dynamic>? metadata,
  ) {
    final localDirName =
        metadata?[LocalWorkMetadataService.localWorkDirNameKey];
    if (localDirName is String && localDirName.trim().isNotEmpty) {
      final relativeDir = DownloadFilePathService.normalizeRelativePath(
        localDirName,
      );
      if (relativeDir.isNotEmpty) {
        return Directory(
          DownloadFilePathService.localPathForRelativePath(
            rootPath: downloadDir.path,
            relativePath: relativeDir,
          ),
        );
      }
    }

    return Directory(p.join(downloadDir.path, workId.toString()));
  }

  Future<Directory> getWorkDirectory(
    int workId, {
    Map<String, dynamic>? metadata,
  }) async {
    final downloadDir = await _getDownloadDirectory();
    if (metadata != null) {
      return _workDirectoryForMetadata(downloadDir, workId, metadata);
    }

    final loadedMetadata = await _loadWorkMetadata(workId);
    return _workDirectoryForMetadata(downloadDir, workId, loadedMetadata);
  }

  String? localCoverPathForMetadata(
    Directory workDir,
    Map<String, dynamic>? metadata,
  ) {
    final relativeCoverPath = metadata?['localCoverPath'];
    if (relativeCoverPath is! String || relativeCoverPath.trim().isEmpty) {
      return null;
    }

    return DownloadFilePathService.localPathForRelativePath(
      rootPath: workDir.path,
      relativePath: relativeCoverPath,
    );
  }

  Future<void> _ensureDirectoryWritable(Directory directory) async {
    if (!await directory.exists()) {
      await directory.create(recursive: true);
    }

    final probe = File(
      p.join(
        directory.path,
        '.kikoflu_write_test_${DateTime.now().microsecondsSinceEpoch}',
      ),
    );
    try {
      await probe.writeAsString('ok', flush: true);
      await probe.delete();
    } catch (e) {
      throw FileSystemException(
        '无法写入下载目录，请检查外置存储权限或重新选择下载路径',
        directory.path,
        e is FileSystemException ? e.osError : null,
      );
    }
  }

  // 下载封面图片到本地
  Future<String?> _downloadCoverImage(
    int workId,
    String coverUrl, {
    required String owner,
    String? workDirPath,
  }) async {
    try {
      final options = DownloadService.downloadOptions(coverUrl, owner: owner);
      final workDir = workDirPath ?? await _getWorkDownloadDirectory(workId);
      final coverFile = File(
        DownloadFilePathService.localPathForRelativePath(
          rootPath: workDir,
          relativePath: 'cover.jpg',
        ),
      );

      // 如果已存在则不重复下载
      if (await coverFile.exists()) {
        if (await coverFile.length() > 0) {
          return coverFile.path;
        }
        await coverFile.delete();
      }

      // 下载到同目录临时文件，完成后原子替换，避免中断留下半张图。
      final tempFile = File('${coverFile.path}.tmp');
      await tempFile.parent.create(recursive: true);
      if (await tempFile.exists()) await tempFile.delete();
      try {
        await _dio.download(coverUrl, tempFile.path, options: options);
        if (await tempFile.length() <= 0) {
          await tempFile.delete();
          return null;
        }
        try {
          await tempFile.rename(coverFile.path);
        } on FileSystemException {
          if (await coverFile.exists()) await coverFile.delete();
          await tempFile.rename(coverFile.path);
        }
      } catch (e) {
        try {
          if (await tempFile.exists()) await tempFile.delete();
        } catch (_) {
          // Best-effort cleanup; the original error is more useful.
        }
        rethrow;
      }
      return coverFile.path;
    } catch (e) {
      _log.error('下载封面图片失败: $e', tag: 'Download');
      return null;
    }
  }

  // 保存作品元数据到硬盘。元数据先落盘，封面再后台补齐，避免封面请求影响离线详情。
  Future<void> _saveWorkMetadata(
    int workId,
    Map<String, dynamic> metadata,
    String? coverUrl,
    String owner,
  ) async {
    try {
      final workDir = Directory(await _getWorkDownloadDirectory(workId));
      final metadataToSave = Map<String, dynamic>.from(metadata);
      if (_metadataIdAsPositiveInt(metadataToSave['id']) == null) {
        metadataToSave['id'] = workId;
      }
      metadataToSave[LocalWorkMetadataService.localWorkDirNameKey] = p.basename(
        workDir.path,
      );

      final metadataFile = _workMetadataFile(workDir);
      await _writeWorkMetadataFile(metadataFile, metadataToSave);
      _log.debug(
        '已保存作品元数据: workId=$workId, path=${metadataFile.path}, '
        'children=${(metadataToSave['children'] as List?)?.length ?? 0}',
        tag: 'Download',
      );

      if (coverUrl != null && coverUrl.isNotEmpty) {
        unawaited(
          _saveCoverForMetadata(
            workId: workId,
            workDir: workDir,
            coverUrl: coverUrl,
            metadata: metadataToSave,
            owner: owner,
          ),
        );
      }
    } catch (e) {
      _log.error('保存作品元数据失败: $e', tag: 'Download');
    }
  }

  Future<void> _saveCoverForMetadata({
    required String owner,
    required int workId,
    required Directory workDir,
    required String coverUrl,
    required Map<String, dynamic> metadata,
  }) async {
    final localCoverPath = await _downloadCoverImage(
      workId,
      coverUrl,
      owner: owner,
      workDirPath: workDir.path,
    );
    if (localCoverPath == null) return;

    try {
      final updatedMetadata = Map<String, dynamic>.from(metadata)
        ..['localCoverPath'] = 'cover.jpg';
      await _writeWorkMetadataFile(_workMetadataFile(workDir), updatedMetadata);
      _log.debug('已更新作品封面元数据: workId=$workId', tag: 'Download');
    } catch (e) {
      _log.error('更新作品封面元数据失败: $e', tag: 'Download');
    }
  }

  // 从硬盘读取作品元数据
  Future<Map<String, dynamic>?> _loadWorkMetadata(
    int workId, {
    Directory? workDir,
  }) async {
    try {
      final resolvedDir = workDir ?? await _findExistingWorkDirectory(workId);
      if (resolvedDir == null) {
        _log.warning('未找到作品目录，无法加载元数据: workId=$workId', tag: 'Download');
        return null;
      }

      final metadataFile = _workMetadataFile(resolvedDir);

      if (await metadataFile.exists()) {
        final content = await metadataFile.readAsString();
        final metadata = jsonDecode(content) as Map<String, dynamic>;
        if (_metadataIdAsPositiveInt(metadata['id']) == null) {
          metadata['id'] = workId;
        }
        metadata[LocalWorkMetadataService.localWorkDirNameKey] = p.basename(
          resolvedDir.path,
        );
        _log.debug(
          '已从磁盘加载元数据: workId=$workId, dir=${p.basename(resolvedDir.path)}, '
          'metadataId=${metadata['id']}, sourceId=${metadata['source_id']}, '
          'children=${(metadata['children'] as List?)?.length ?? 0}',
          tag: 'Download',
        );

        // 迁移旧的绝对路径为相对路径
        if (metadata.containsKey('localCoverPath')) {
          final coverPath = metadata['localCoverPath'] as String?;
          if (coverPath != null && p.isAbsolute(coverPath)) {
            // 如果包含路径分隔符，说明是绝对路径，转换为相对路径
            metadata['localCoverPath'] = 'cover.jpg';
            // 迁移写盘失败不应让已经读出的元数据失效。
            try {
              await _writeWorkMetadataFile(metadataFile, metadata);
              _log.info('已迁移作品 $workId 的封面路径为相对路径', tag: 'Download');
            } catch (e) {
              _log.warning('迁移作品 $workId 的封面路径保存失败: $e', tag: 'Download');
            }
          }
        }

        return metadata;
      }
      _log.warning(
        '作品目录存在但缺少 work_metadata.json: workId=$workId, dir=${resolvedDir.path}',
        tag: 'Download',
      );
    } catch (e) {
      _log.error('读取作品元数据失败: $e', tag: 'Download');
    }
    return null;
  }

  Future<Directory?> _findExistingWorkDirectory(int workId) async {
    final downloadDir = await _getDownloadDirectory();
    if (!await downloadDir.exists()) {
      _log.warning('下载根目录不存在: ${downloadDir.path}', tag: 'Download');
      return null;
    }

    Directory? fallback;
    await for (final entity in downloadDir.list(followLinks: false)) {
      if (entity is! Directory) continue;

      final parsed = _localMetadataService.parseWorkFolder(entity);
      if (parsed?.id != workId) continue;

      if (p.basename(entity.path) == workId.toString()) {
        _log.debug(
          '匹配作品目录: workId=$workId, dir=${entity.path}, exact=true',
          tag: 'Download',
        );
        return entity;
      }
      fallback ??= entity;
    }

    if (fallback != null) {
      _log.debug(
        '匹配作品目录: workId=$workId, dir=${fallback.path}, exact=false',
        tag: 'Download',
      );
    }
    return fallback;
  }

  int? _metadataIdAsPositiveInt(dynamic value) {
    final parsed = value is int ? value : int.tryParse(value?.toString() ?? '');
    if (parsed == null || parsed <= 0) return null;
    return parsed;
  }

  // 获取作品元数据（公共方法，优先从内存读取，否则从硬盘读取）
  Future<Map<String, dynamic>?> getWorkMetadata(int workId) async {
    // 先尝试从任务中获取
    final task = _tasks.firstWhere(
      (t) => t.workId == workId && t.workMetadata != null,
      orElse: () => DownloadTask(
        id: '',
        workId: 0,
        workTitle: '',
        fileName: '',
        downloadUrl: '',
        createdAt: DateTime.now(),
      ),
    );

    if (task.id.isNotEmpty && task.workMetadata != null) {
      _log.debug(
        '从内存任务获取元数据: workId=$workId, task=${task.id}, '
        'metadataId=${task.workMetadata?['id']}, sourceId=${task.workMetadata?['source_id']}',
        tag: 'Download',
      );
      return task.workMetadata;
    }

    // 如果内存中没有，从硬盘读取
    _log.info('内存任务无元数据，尝试从磁盘恢复: workId=$workId', tag: 'Download');
    return await _loadWorkMetadata(workId);
  }
}
