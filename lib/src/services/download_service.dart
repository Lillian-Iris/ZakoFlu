import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models/download_task.dart';
import '../models/pending_transcode.dart';
import '../models/transcode_format.dart';
import '../utils/file_icon_utils.dart';
import '../services/transcode_size_display.dart';
import 'audio_integrity_service.dart';
import 'audio_transcode_service.dart';
import 'app_state_storage.dart';
import 'cache_service.dart';
import 'storage_service.dart';
import 'kikoeru_api_service.dart';
import 'download_path_service.dart';
import 'download_file_path_service.dart';
import 'download_foreground_service.dart';
import 'download_task_storage.dart';
import 'local_work_metadata_service.dart';
import 'isolated_download_runner.dart';
import 'resumable_downloader.dart';
import 'log_service.dart';
import 'pending_transcode_store.dart';
import 'transcode_marker_service.dart';
import 'transcode_task_manager.dart';

part 'download_service_metadata.dart';
part 'download_service_tasks.dart';
part 'download_service_lifecycle.dart';
part 'download_service_file_tree.dart';

final _log = LogService.instance;

class DownloadService {
  static DownloadService? _instance;
  static DownloadService get instance => _instance ??= DownloadService._();

  DownloadService._() {
    TranscodeTaskManager.instance.onAutoTaskConverted = _onAutoTaskConverted;
  }

  final Map<String, CancelToken> _cancelTokens = {};
  final Map<String, Future<void>> _runningDownloads = {};
  // Automatic transcodes started after a download releases its queue slot.
  // Kept separately so delete/resume can still wait for the file to settle.
  final Map<String, Future<void>> _postDownloadTasks = {};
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

  @visibleForTesting
  void debugResetTaskStorageDirectory() {
    _taskStorage.resetDirectoryCache();
  }

  /// Loads persisted tasks so the UI can render immediately.
  ///
  /// When [syncDisk] is false the potentially slow full disk reconciliation is
  /// skipped; call [syncDownloadedFiles] after the first frame instead.
  Future<void> initialize({bool syncDisk = true}) async {
    await _loadTasks();
    // 恢复未完成的下载任务
    for (final task in _tasks) {
      if (task.status == DownloadStatus.downloading ||
          task.status == DownloadStatus.pending) {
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

  static String currentRequestOwner() {
    final host = StorageService.getString('server_host') ?? '';
    final user = StorageService.getMap('current_user')?['name'];
    return sha256.convert(utf8.encode(jsonEncode([host, user]))).toString();
  }

  static Options downloadOptions(String url, {required String? owner}) {
    final target = Uri.tryParse(url);
    final sameSite = isSameSiteUrl(url);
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

  /// Whether [url] belongs to the currently configured Kikoeru server.
  static bool isSameSiteUrl(String url) {
    final host = Uri.tryParse(StorageService.getString('server_host') ?? '');
    final target = Uri.tryParse(url);
    return host != null &&
        target != null &&
        host.host.isNotEmpty &&
        target.host == host.host &&
        host.scheme == target.scheme &&
        host.port == target.port;
  }

  /// Adds the login token only to URLs on the configured server.
  ///
  /// Media CDN URLs must carry their own signed token; forwarding the login
  /// token to a different host would leak credentials.
  static String appendAuthTokenIfSameSite(String url, String token) {
    if (token.isEmpty || url.contains('token=') || !isSameSiteUrl(url)) {
      return url;
    }
    return url.contains('?') ? '$url&token=$token' : '$url?token=$token';
  }
}
