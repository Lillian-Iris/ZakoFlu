import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../models/download_task.dart';
import '../models/pending_transcode.dart';
import '../models/transcode_format.dart';
import '../utils/file_icon_utils.dart';
import '../utils/transcode_size_display.dart';
import 'audio_integrity_service.dart';
import 'audio_transcode_service.dart';
import 'app_state_storage.dart';
import 'cache_service.dart';
import 'storage_service.dart';
import 'kikoeru_api_service.dart';
import 'download_path_service.dart';
import 'download_file_path_service.dart';
import 'download_task_storage.dart';
import 'local_work_metadata_service.dart';
import 'isolated_download_runner.dart';
import 'resumable_downloader.dart';
import 'log_service.dart';
import 'pending_transcode_store.dart';
import 'transcode_marker_service.dart';
import 'transcode_task_manager.dart';

final _log = LogService.instance;

class DownloadService {
  static DownloadService? _instance;
  static DownloadService get instance => _instance ??= DownloadService._();

  DownloadService._() {
    TranscodeTaskManager.instance.onAutoTaskConverted = _onAutoTaskConverted;
  }

  final Map<String, CancelToken> _cancelTokens = {};
  final Map<String, Future<void>> _runningDownloads = {};
  // Prevent two rapid addTask calls for the same file from both passing the
  // duplicate check while either call is waiting on the cache/filesystem.
  final Map<String, Future<DownloadTask>> _pendingTaskAdds = {};
  // 同一作品的元数据可能由下载完成、封面补全、文件树同步和旧目录迁移并发写入。
  // 按文件路径串行化，并统一走原子替换，避免进程中断留下半截 JSON。
  final Map<String, Future<void>> _metadataWriteTails = {};
  final StreamController<List<DownloadTask>> _tasksController =
      StreamController<List<DownloadTask>>.broadcast();
  // 只在任务状态/结构变化时广播，过滤纯进度更新，避免已下载页等无谓重建。
  final StreamController<List<DownloadTask>> _taskStateController =
      StreamController<List<DownloadTask>>.broadcast();
  final List<DownloadTask> _tasks = [];
  final Dio _dio = Dio();
  final LocalWorkMetadataService _localMetadataService =
      const LocalWorkMetadataService();
  final DownloadTaskStorage _taskStorage = DownloadTaskStorage();

  // 并发下载控制（在「偏好设置」中可调，默认 5，范围 1–10）
  static const int minConcurrentDownloads = 1;
  static const int maxConcurrentDownloadsCap = 10;
  static const int defaultConcurrentDownloads = 5;
  static const String maxConcurrentDownloadsKey = 'max_concurrent_downloads';

  /// Global HTTP connection budget derived from the simultaneous download
  /// count: each task may use up to four segment connections, with a floor
  /// of four and a ceiling of thirty-two.
  static int connectionLimitForConcurrentTasks(int concurrentTasks) {
    final tasks = concurrentTasks.clamp(
      minConcurrentDownloads,
      maxConcurrentDownloadsCap,
    );
    return (tasks * 4).clamp(4, 32);
  }

  /// Per-task segment budget derived from the simultaneous download count.
  /// This keeps every active task able to get connections instead of letting
  /// the first few large downloads consume the whole global connection pool.
  static int segmentsPerDownloadTask(int concurrentTasks) {
    final tasks = concurrentTasks.clamp(
      minConcurrentDownloads,
      maxConcurrentDownloadsCap,
    );
    return (connectionLimitForConcurrentTasks(tasks) ~/ tasks).clamp(1, 4);
  }

  int get _maxConcurrentDownloads {
    int stored;
    try {
      stored =
          StorageService.getInt(maxConcurrentDownloadsKey) ??
          defaultConcurrentDownloads;
    } catch (_) {
      // Storage may not be initialized yet (for example during a settings
      // change before startup completes); use the documented default.
      stored = defaultConcurrentDownloads;
    }
    return stored.clamp(minConcurrentDownloads, maxConcurrentDownloadsCap);
  }

  int _activeDownloadCount = 0;
  bool _isProcessingQueue = false;

  // 用于延迟保存任务，避免频繁 I/O 操作
  Timer? _saveTimer;
  bool _needsSave = false;

  // 进度广播合并
  static const Duration _progressNotifyInterval = Duration(milliseconds: 300);
  Timer? _progressNotifyTimer;
  bool _progressNotifyPending = false;

  Stream<List<DownloadTask>> get tasksStream => _tasksController.stream;

  /// 仅状态/结构变化（新增、暂停、恢复、完成、失败、删除、链接刷新等），
  /// 不含下载进度的字节数更新。已下载列表、角标等只需订阅此流。
  Stream<List<DownloadTask>> get taskStateStream => _taskStateController.stream;
  List<DownloadTask> get tasks => List.unmodifiable(_tasks);

  void _onAutoTaskConverted(String downloadTaskId, int newSize) {
    final task = _tasks.cast<DownloadTask?>().firstWhere(
      (candidate) => candidate?.id == downloadTaskId,
      orElse: () => null,
    );
    if (task == null) return;
    if (task.totalBytes == newSize && task.downloadedBytes == newSize) return;
    _updateTask(
      task.copyWith(totalBytes: newSize, downloadedBytes: newSize),
      immediate: true,
    );
  }

  // 获取正在下载或等待下载的任务数量
  int get activeDownloadCount => _tasks
      .where(
        (task) =>
            task.status == DownloadStatus.downloading ||
            task.status == DownloadStatus.converting ||
            task.status == DownloadStatus.pending,
      )
      .length;

  // 检查是否有任务正在下载
  bool get hasActiveDownloads => activeDownloadCount > 0;

  /// 并发上限调大后可立即重新调度等待中的任务。
  void kickQueue() {
    unawaited(_processQueue());
  }

  /// Loads persisted tasks so the UI can render immediately.
  ///
  /// When [syncDisk] is false the potentially slow full disk reconciliation is
  /// skipped; call [syncDownloadedFiles] after the first frame instead.
  Future<void> initialize({bool syncDisk = true}) async {
    await _loadTasks();
    // 恢复未完成的下载任务
    for (final task in _tasks) {
      if (task.status == DownloadStatus.downloading) {
        _updateTask(task.copyWith(status: DownloadStatus.paused));
      } else if (task.status == DownloadStatus.converting) {
        // The app exited during in-place transcoding. The source file is
        // either still the original WAV or already converted; either way it
        // is playable and keeps its name, so settle back to completed.
        _updateTask(
          task.copyWith(
            status: DownloadStatus.completed,
            completedAt: task.completedAt ?? DateTime.now(),
          ),
        );
      }
    }
    // Publish cached tasks right away so listeners get data even before the
    // background disk sync finishes.
    _emitTasksSnapshot(stateChanged: true);

    if (syncDisk) {
      await syncDownloadedFiles();
    }
  }

  /// Reconciles tasks with files on disk (silently logs failures).
  Future<void> syncDownloadedFiles() async {
    try {
      await reloadMetadataFromDisk();
      _log.info('启动时同步完成', tag: 'Download');
    } catch (e) {
      _log.error('启动时同步失败: $e', tag: 'Download');
      // 同步失败则保持当前状态，等待用户手动刷新
    }
  }

  Future<Directory> _getDownloadDirectory() async {
    // 使用 DownloadPathService 获取下载目录（支持自定义路径）
    return await DownloadPathService.getDownloadDirectory();
  }

  // 公开方法，用于获取下载根目录
  Future<Directory> getDownloadDirectory() async {
    return _getDownloadDirectory();
  }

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

  static String currentRequestOwner() {
    final host = StorageService.getString('server_host') ?? '';
    final user = StorageService.getMap('current_user')?['name'];
    return sha256.convert(utf8.encode(jsonEncode([host, user]))).toString();
  }

  static Options downloadOptions(String url, {required String? owner}) {
    final host = Uri.tryParse(StorageService.getString('server_host') ?? '');
    final target = Uri.tryParse(url);
    final sameSite =
        host != null &&
        target != null &&
        host.host.isNotEmpty &&
        target.host == host.host &&
        host.scheme == target.scheme &&
        host.port == target.port;
    final token = target?.queryParameters['token'];
    final signed = token != null && token.isNotEmpty;
    // 旧任务没有站点和账号摘要，只有链接中的登录标识匹配时才能附加 Cookie。
    final sameOwner = owner == null ? signed : owner == currentRequestOwner();
    final sameToken =
        !signed || token == StorageService.getString('auth_token');
    return Options(
      headers: sameSite && sameOwner && sameToken
          ? StorageService.serverCookieHeaders
          : {},
    );
  }

  // 下载封面图片到本地
  Future<String?> _downloadCoverImage(
    int workId,
    String coverUrl, {
    required String owner,
    String? workDirPath,
  }) async {
    try {
      final options = downloadOptions(coverUrl, owner: owner);
      final workDir = workDirPath ?? await _getWorkDownloadDirectory(workId);
      final coverFile = File(
        DownloadFilePathService.localPathForRelativePath(
          rootPath: workDir,
          relativePath: 'cover.jpg',
        ),
      );

      // 如果已存在则不重复下载
      if (await coverFile.exists()) {
        return coverFile.path;
      }

      // 下载图片
      await _dio.download(coverUrl, coverFile.path, options: options);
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
        // 从缓存移动到下载目录
        final workDir = await _getWorkDownloadDirectory(workId);
        final targetPath = DownloadFilePathService.localPathForRelativePath(
          rootPath: workDir,
          relativePath: fileName,
        );
        final targetFile = File(targetPath);

        // 确保目录存在
        await targetFile.parent.create(recursive: true);

        if (!await targetFile.exists()) {
          await File(cachedFile).copy(targetPath);
        }

        final task = DownloadTask(
          id: _taskIdentity(workId: workId, hash: hash, fileName: fileName),
          workId: workId,
          workTitle: workTitle,
          fileName: fileName, // 使用包含路径的完整文件名
          downloadUrl: downloadUrl,
          requestOwner: requestOwner,
          hash: hash,
          totalBytes: totalBytes ?? await targetFile.length(),
          downloadedBytes: totalBytes ?? await targetFile.length(),
          status: DownloadStatus.completed,
          createdAt: DateTime.now(),
          completedAt: DateTime.now(),
          workMetadata: workMetadata,
        );

        _tasks.add(task);
        await _saveTasks();
        _emitTasksSnapshot(stateChanged: true);

        // 保存作品元数据到硬盘
        if (workMetadata != null) {
          await _saveWorkMetadata(workId, workMetadata, coverUrl, requestOwner);
        }

        if (_shouldAutoTranscode(targetPath)) {
          return _completeDownloadedFile(
            baseTask: task,
            workDir: workDir,
            filePath: targetPath,
          );
        }

        return task;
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
    final download = _runningDownloads[taskId];
    if (download == null) return;
    try {
      await download;
    } catch (_) {
      // The download service records the failure; resume can still retry it.
    }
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
    var verified = false;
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
      _updateTask(
        current.copyWith(
          status: DownloadStatus.converting,
          clearTranscodeProgress: true,
        ),
        immediate: true,
      );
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
      final after = findCurrent() ?? current;
      if (result.success) {
        final newSize = result.convertedSize;
        _log.info(
          '自动转码完成: ${baseTask.fileName} -> ${format.displayName}，'
          '大小 $newSize 字节',
          tag: 'Download',
        );
        current = newSize != null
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
        current = after;
        // transcodeFileInPlace verified the source before encoding, so the
        // untouched original is still a verified playable file.
        verified = true;
      }
    } else {
      current = findCurrent() ?? current;
    }

    if (!verified) {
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
    }

    final completed = current.copyWith(
      status: DownloadStatus.completed,
      completedAt: current.completedAt ?? DateTime.now(),
      clearError: true,
      clearTranscodeProgress: true,
    );
    _updateTask(completed, immediate: true);
    return completed;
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
    final options = downloadOptions(task.downloadUrl, owner: task.requestOwner);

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
        maxSegmentsPerFile: segmentsPerDownloadTask(_maxConcurrentDownloads),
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
    final task = _tasks.firstWhere((t) => t.id == taskId);
    final workId = task.workId;

    // 取消下载
    final token = _cancelTokens[taskId];
    if (token != null) {
      token.cancel();
      _cancelTokens.remove(taskId);
    }
    // Wait for the background download isolate to unwind before cleaning up
    // its part file and sidecar, otherwise a late write could recreate them.
    await _waitForRunningDownload(taskId);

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

      // 清理空文件夹
      await _cleanEmptyDirectories(file.parent, workDir);

      // 从任务列表中移除对应的任务
      _tasks.removeWhere(
        (t) =>
            t.workId == workId &&
            t.fileName == relativePath &&
            t.status == DownloadStatus.completed,
      );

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

      await _saveTasks();
      _emitTasksSnapshot(stateChanged: true);
    } catch (e) {
      _log.error('删除文件失败: $e', tag: 'Download');
      rethrow;
    }
  }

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
  }

  void _queueProgressNotification() {
    _progressNotifyPending = true;
    if (_progressNotifyTimer != null) return;
    // 立即发出第一帧进度，之后在窗口内的多次进度合并为一次，避免高并发时
    // 几十个任务各自广播导致 UI 每 500ms 重建几十次。
    _emitTasksSnapshot(stateChanged: false);
    _progressNotifyPending = false;
    _progressNotifyTimer = Timer(_progressNotifyInterval, () {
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
            owner: currentRequestOwner(),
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
        final List<dynamic> tasksList = jsonDecode(tasksJson);
        var taskIdsMigrated = false;
        final loadedTasks = tasksList.map((json) {
          final taskJson = Map<String, dynamic>.from(json as Map);
          final task = DownloadTask.fromJson(taskJson);
          if (taskJson['id'] != task.id) taskIdsMigrated = true;
          return task;
        }).toList();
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
        if (taskIdsMigrated || uniqueTasks.length != loadedTasks.length) {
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
