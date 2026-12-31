import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum LogLevel { debug, info, warning, error }

class LogEntry {
  final DateTime timestamp;
  final LogLevel level;
  final String message;
  final String? tag;

  LogEntry({
    required this.timestamp,
    required this.level,
    required this.message,
    this.tag,
  });

  String get levelLabel {
    switch (level) {
      case LogLevel.debug:
        return 'D';
      case LogLevel.info:
        return 'I';
      case LogLevel.warning:
        return 'W';
      case LogLevel.error:
        return 'E';
    }
  }

  String format({String? messageOverride}) {
    final time =
        '${timestamp.year.toString().padLeft(4, '0')}-'
        '${timestamp.month.toString().padLeft(2, '0')}-'
        '${timestamp.day.toString().padLeft(2, '0')} '
        '${timestamp.hour.toString().padLeft(2, '0')}:'
        '${timestamp.minute.toString().padLeft(2, '0')}:'
        '${timestamp.second.toString().padLeft(2, '0')}.'
        '${timestamp.millisecond.toString().padLeft(3, '0')}';
    final tagStr = tag != null ? '[$tag] ' : '';
    return '$time [$levelLabel] $tagStr${messageOverride ?? message}';
  }

  Map<String, dynamic> toJson() => {
    't': timestamp.toIso8601String(),
    'l': level.index,
    'm': message,
    if (tag != null) 'g': tag,
  };

  static LogEntry? fromJson(dynamic json) {
    if (json is! Map) return null;
    final time = DateTime.tryParse(json['t']?.toString() ?? '');
    final levelIndex = json['l'];
    final message = json['m'];
    if (time == null || levelIndex is! int || message is! String) {
      return null;
    }
    if (levelIndex < 0 || levelIndex >= LogLevel.values.length) return null;
    return LogEntry(
      timestamp: time,
      level: LogLevel.values[levelIndex],
      message: message,
      tag: json['g']?.toString(),
    );
  }
}

class LogService {
  static final LogService _instance = LogService._();
  static LogService get instance => _instance;

  LogService._();

  final List<LogEntry> _logs = [];
  static const int _maxLogs = 5000;
  static const int _maxMessageLength = 4000;
  static const int _maxErrorLength = 32000;
  static const int _maxLogFileBytes = 1024 * 1024;
  static const int _maxPersistedLogFiles = 5;
  static const String _logFileName = 'zakoflu.log';
  static const String _privacyPreferenceKey = 'log_privacy_mode';
  static const MethodChannel _environmentChannel = MethodChannel(
    'com.meteor.kikoeruflutter/log_environment',
  );

  final _controller = StreamController<LogEntry>.broadcast();
  final _changesController = StreamController<int>.broadcast();
  int _changeCounter = 0;

  Stream<LogEntry> get logStream => _controller.stream;

  /// Fires whenever the in-memory list changes (add, load, clear, privacy
  /// masking) so the log screen can refresh even without a new entry.
  Stream<int> get changes => _changesController.stream;

  List<LogEntry> get logs => List.unmodifiable(_logs);

  bool _initialized = false;
  bool _storageReady = false;
  bool _privacyMode = false;
  File? _logFile;
  Directory? _logDirectory;
  int _fileBytes = 0;
  Future<void> _writeTail = Future<void>.value();
  final Map<String, String> _environment = {};
  void Function(LogEntry entry)? _forwarder;

  bool get privacyMode => _privacyMode;

  /// Used by the download isolate so its log lines are forwarded to the main
  /// isolate instead of being written to a second (conflicting) log file.
  void setLogForwarder(void Function(LogEntry entry)? forwarder) {
    _forwarder = forwarder;
  }

  /// Accepts a log line forwarded from another isolate.
  void acceptForwardedLog(String levelName, String message, {String? tag}) {
    final level = LogLevel.values.firstWhere(
      (value) => value.name == levelName,
      orElse: () => LogLevel.info,
    );
    _addEntry(
      LogEntry(
        timestamp: DateTime.now(),
        level: level,
        message: message,
        tag: tag,
      ),
    );
  }

  /// Initializes persistence and environment information.
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    await _initStorage();
    await refreshEnvironment();
    info('Session started', tag: 'Log');
  }

  Future<void> _initStorage() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _privacyMode = prefs.getBool(_privacyPreferenceKey) ?? false;
    } catch (_) {
      // Preference access is best-effort; logging must still work in memory.
    }
    try {
      final baseDir = await getApplicationSupportDirectory();
      final dir = Directory(p.join(baseDir.path, 'logs'));
      await dir.create(recursive: true);
      final file = File(p.join(dir.path, _logFileName));
      _logDirectory = dir;
      _logFile = file;
      _storageReady = true;
      await _loadPersistedLogs();
      await _consumeNativeCrashLog();
    } catch (_) {
      _storageReady = false;
      _logFile = null;
      _logDirectory = null;
    }
  }

  Future<void> _loadPersistedLogs() async {
    final file = _logFile;
    if (file == null || !await file.exists()) return;
    try {
      final lines = await file.readAsLines();
      final loaded = <LogEntry>[];
      for (final line in lines) {
        if (line.trim().isEmpty) continue;
        try {
          final entry = LogEntry.fromJson(jsonDecode(line));
          if (entry == null) continue;
          final masked = _privacyMode
              ? LogEntry(
                  timestamp: entry.timestamp,
                  level: entry.level,
                  message: redactPrivateContent(entry.message),
                  tag: entry.tag,
                )
              : entry;
          loaded.add(masked);
        } catch (_) {
          // Skip a damaged line instead of losing the whole log file.
        }
      }
      if (loaded.isNotEmpty) {
        _logs.addAll(
          loaded.length > _maxLogs
              ? loaded.sublist(loaded.length - _maxLogs)
              : loaded,
        );
        _notifyChanged();
      }
      _fileBytes = await file.length();
      if (_fileBytes > _maxLogFileBytes) {
        await _rotateFiles();
      }
    } catch (_) {
      // Unreadable log file must not prevent the app from starting.
    }
  }

  Future<void> _consumeNativeCrashLog() async {
    final dir = _logDirectory;
    if (dir == null) return;
    final crashFile = File(p.join(dir.path, 'native_crash.log'));
    try {
      if (!await crashFile.exists()) return;
      final text = (await crashFile.readAsString()).trim();
      if (text.isNotEmpty) {
        _addEntry(
          LogEntry(
            timestamp: DateTime.now(),
            level: LogLevel.error,
            message: 'Native crash report:\n$text',
            tag: 'Crash',
          ),
        );
      }
      await crashFile.delete();
    } catch (_) {
      // Best-effort crash log import.
    }
  }

  /// Re-reads app/device/settings diagnostics for the export header.
  Future<void> refreshEnvironment() async {
    final entries = <String, String>{};
    try {
      entries['Platform'] =
          '${Platform.operatingSystem} ${Platform.operatingSystemVersion}';
      entries['Locale'] = Platform.localeName;
      entries['Processors'] = '${Platform.numberOfProcessors}';
    } catch (_) {}
    try {
      entries['ABI'] = ffi.Abi.current().toString();
    } catch (_) {}
    try {
      final info = await PackageInfo.fromPlatform();
      entries['App'] = '${info.version}+${info.buildNumber}';
    } catch (_) {}
    if (Platform.isAndroid) {
      try {
        final device = await _environmentChannel
            .invokeMapMethod<String, dynamic>('getDeviceInfo');
        if (device != null) {
          entries['Device'] = '${device['manufacturer']} ${device['model']}';
          entries['Android SDK'] = '${device['sdkInt']}';
          entries['ABIs'] = '${device['abis']}';
        }
      } catch (_) {}
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final passthrough = prefs.getBool('audio_passthrough_enabled') ?? false;
      final channelSwap = prefs.getBool('channel_swap_enabled') ?? false;
      final keepAwake = prefs.getBool('keep_screen_awake_enabled') ?? false;
      final gain = prefs.getDouble('global_audio_gain_db') ?? 0.0;
      final transcode =
          prefs.getString('transcode_after_download_format') ?? 'none';
      entries['Settings'] =
          'passthrough=$passthrough, channelSwap=$channelSwap, '
          'keepAwake=$keepAwake, gain=${gain.toStringAsFixed(1)}dB, '
          'transcode=$transcode';
    } catch (_) {}
    _environment
      ..clear()
      ..addAll(entries);
  }

  static final RegExp _urlPattern = RegExp(r'''https?://[^\s<>"']+''');
  static final RegExp _pathPattern = RegExp(
    r'(?<![\w:])/(?:[\w.\-]+/)*[\w.\-]+',
  );
  static final RegExp _filePattern = RegExp(
    r'''[^\s/\\:*?"<>|]+\.(?:wav|flac|mp3|m4a|aac|opus|ogg|zip|rar|7z|jpg|jpeg|png|webp|pdf|txt|json|srt|ass|vtt)\b''',
    caseSensitive: false,
  );
  static final RegExp _workIdPattern = RegExp(
    r'\b(?:RJ|BJ|VJ)\d{5,8}\b',
    caseSensitive: false,
  );
  static final RegExp _hostPattern = RegExp(
    r'\b(?:[a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}\b',
  );
  static final RegExp _ipPattern = RegExp(
    r'\b(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)\b',
  );
  static final RegExp _labeledContentPattern = RegExp(
    r'((?:播放|下载|转码|预加载|缓存|作品|标题|文件|音轨|轨道|字幕|封面)[^\n:：]{0,8}[:：]\s*)([^\n]+)$',
    multiLine: true,
  );

  /// Best-effort masking of user-visible metadata: URLs, hosts, paths,
  /// file names, work ids and content following common labels.
  static String redactPrivateContent(String message) {
    var result = message.replaceAll(_urlPattern, '<url>');
    result = result.replaceAll(_ipPattern, '<ip>');
    result = result.replaceAllMapped(
      _filePattern,
      (match) => '<file>${p.extension(match[0]!).toLowerCase()}',
    );
    result = result.replaceAll(_pathPattern, '<path>');
    result = result.replaceAll(_workIdPattern, '<work-id>');
    result = result.replaceAll(_hostPattern, '<host>');
    result = result.replaceAllMapped(
      _labeledContentPattern,
      (match) => '${match[1]}<hidden>',
    );
    return result;
  }

  static const String _redacted = '<redacted>';

  // 日志可以在应用内复制、导出（常被附到 issue 里），所以写入前先去掉密码、
  // token、Cookie 等凭据。Dio 的 LogInterceptor 会逐行打印请求头和请求体，
  // 下载日志里的 URL 也带着 ?token=。
  static final List<(RegExp, String Function(Match))> _redactions = [
    (
      RegExp(
        r'\b(authorization|proxy-authorization|cookie|set-cookie)(\s*[:=]\s*)[^\n]+(?:\n\t[^\n]*)*',
        caseSensitive: false,
      ),
      (m) => '${m[1]}${m[2]}$_redacted',
    ),
    (
      RegExp(
        r'"(password|passwd|token|access_token|refresh_token|api_?key|secret)"(\s*:\s*)"(?:[^"\\]|\\.)*"',
        caseSensitive: false,
      ),
      (m) => '"${m[1]}"${m[2]}"$_redacted"',
    ),
    (
      RegExp(
        r'\b(password|passwd|token|access_token|refresh_token|api_?key|secret)(\s*:\s*)(?!exists\b|empty\b|null\b)[^,}\s][^,}\n]*',
        caseSensitive: false,
      ),
      (m) => '${m[1]}${m[2]}$_redacted',
    ),
    (
      RegExp(
        r'([?&](?:token|access_token|api_?key)=)[^&#\s"\x27]+',
        caseSensitive: false,
      ),
      (m) => '${m[1]}$_redacted',
    ),
    (
      RegExp(r'\b(Bearer\s+)[A-Za-z0-9\-_.~+/]+=*', caseSensitive: false),
      (m) => '${m[1]}$_redacted',
    ),
  ];

  /// 去掉 [message] 中的密码、token、Cookie 等凭据。
  static String redactSensitive(String message) {
    var result = message;
    for (final (pattern, replace) in _redactions) {
      result = result.replaceAllMapped(pattern, replace);
    }
    return result;
  }

  void _addEntry(LogEntry rawEntry) {
    var message = redactSensitive(rawEntry.message);
    if (_privacyMode) message = redactPrivateContent(message);
    final entry = LogEntry(
      timestamp: rawEntry.timestamp,
      level: rawEntry.level,
      message: message,
      tag: rawEntry.tag,
    );
    final limited = _limitLength(entry);
    final forwarder = _forwarder;
    if (forwarder != null) {
      forwarder(limited);
      return;
    }
    _logs.add(limited);
    if (_logs.length > _maxLogs) {
      _logs.removeRange(0, _logs.length - _maxLogs);
    }
    _controller.add(limited);
    _notifyChanged();
    _persistEntry(limited);
  }

  LogEntry _limitLength(LogEntry entry) {
    final maxLength = entry.level == LogLevel.error
        ? _maxErrorLength
        : _maxMessageLength;
    if (entry.message.length <= maxLength) return entry;
    return LogEntry(
      timestamp: entry.timestamp,
      level: entry.level,
      message:
          '${entry.message.substring(0, maxLength)}... (截断, 原长${entry.message.length})',
      tag: entry.tag,
    );
  }

  void _notifyChanged() {
    if (_changesController.hasListener) {
      _changesController.add(++_changeCounter);
    }
  }

  void _persistEntry(LogEntry entry) {
    final file = _logFile;
    if (file == null || !_storageReady) return;
    final line = jsonEncode(entry.toJson());
    _writeTail = _writeTail.then((_) async {
      try {
        final dir = _logDirectory;
        if (dir != null && !await dir.exists()) {
          await dir.create(recursive: true);
        }
        final bytes = utf8.encode(line).length + 1;
        if (_fileBytes > 0 && _fileBytes + bytes > _maxLogFileBytes) {
          await _rotateFiles();
        }
        await file.writeAsString(
          '$line\n',
          mode: FileMode.append,
          flush: entry.level == LogLevel.error,
        );
        _fileBytes += bytes;
      } catch (_) {
        // Disk logging must never break app logging.
      }
    });
  }

  Future<void> _rotateFiles() async {
    final file = _logFile;
    if (file == null) return;
    try {
      for (var i = _maxPersistedLogFiles - 1; i >= 1; i--) {
        final from = File('${file.path}.$i');
        final to = File('${file.path}.${i + 1}');
        if (await to.exists()) await to.delete();
        if (await from.exists()) await from.rename(to.path);
      }
      final first = File('${file.path}.1');
      if (await first.exists()) await first.delete();
      if (await file.exists()) await file.rename(first.path);
      _fileBytes = 0;
    } catch (_) {}
  }

  void debug(String message, {String? tag}) {
    _addEntry(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.debug,
        message: message,
        tag: tag,
      ),
    );
  }

  void info(String message, {String? tag}) {
    _addEntry(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.info,
        message: message,
        tag: tag,
      ),
    );
  }

  void warning(String message, {String? tag}) {
    _addEntry(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.warning,
        message: message,
        tag: tag,
      ),
    );
  }

  void error(
    String message, {
    String? tag,
    Object? exception,
    StackTrace? stackTrace,
  }) {
    final buffer = StringBuffer(message);
    if (exception != null) {
      final text = exception.toString();
      if (!message.contains(text)) buffer.write('\n$text');
    }
    if (stackTrace != null) {
      buffer.write('\n$stackTrace');
    }
    _addEntry(
      LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.error,
        message: buffer.toString(),
        tag: tag,
      ),
    );
  }

  /// 捕获 print 输出并记录
  void captureOutput(String line) {
    String? tag;
    String message = line;
    final tagMatch = RegExp(r'^\[([^\]]+)\]\s*(.*)$').firstMatch(line);
    if (tagMatch != null) {
      tag = tagMatch.group(1);
      message = tagMatch.group(2) ?? line;
    }

    LogLevel level = LogLevel.debug;
    final lower = line.toLowerCase();
    if (lower.contains('error') ||
        lower.contains('exception') ||
        lower.contains('failed') ||
        lower.contains('failure') ||
        lower.contains('fatal') ||
        line.contains('失败') ||
        line.contains('错误') ||
        line.contains('异常') ||
        line.contains('崩溃')) {
      level = LogLevel.error;
    } else if (lower.contains('warning') ||
        lower.contains('warn') ||
        line.contains('警告')) {
      level = LogLevel.warning;
    }

    _addEntry(
      LogEntry(
        timestamp: DateTime.now(),
        level: level,
        message: message,
        tag: tag,
      ),
    );
  }

  void clear() {
    _logs.clear();
    _notifyChanged();
    if (!_storageReady) return;
    _writeTail = _writeTail.then((_) => _deletePersistedLogs());
  }

  Future<void> _deletePersistedLogs() async {
    final file = _logFile;
    if (file == null) return;
    try {
      if (await file.exists()) await file.delete();
      for (var i = 1; i <= _maxPersistedLogFiles; i++) {
        final rotated = File('${file.path}.$i');
        if (await rotated.exists()) await rotated.delete();
      }
      _fileBytes = 0;
    } catch (_) {}
  }

  /// Enables or disables best-effort masking of user metadata in logs.
  Future<void> setPrivacyMode(bool enabled) async {
    _privacyMode = enabled;
    if (enabled) {
      for (var i = 0; i < _logs.length; i++) {
        final entry = _logs[i];
        final masked = redactPrivateContent(entry.message);
        if (masked != entry.message) {
          _logs[i] = LogEntry(
            timestamp: entry.timestamp,
            level: entry.level,
            message: masked,
            tag: entry.tag,
          );
        }
      }
    }
    _notifyChanged();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_privacyPreferenceKey, enabled);
    } catch (_) {}
    if (_storageReady) {
      _writeTail = _writeTail.then((_) => _rewritePersistedPrivacy());
    }
  }

  Future<void> _rewritePersistedPrivacy() async {
    final file = _logFile;
    if (file == null || !_privacyMode) return;
    try {
      final files = <File>[file];
      for (var i = 1; i <= _maxPersistedLogFiles; i++) {
        files.add(File('${file.path}.$i'));
      }
      for (final target in files) {
        if (!await target.exists()) continue;
        final lines = await target.readAsLines();
        final out = StringBuffer();
        for (final line in lines) {
          if (line.trim().isEmpty) continue;
          try {
            final map = jsonDecode(line);
            if (map is Map && map['m'] is String) {
              map['m'] = redactPrivateContent(map['m'] as String);
              out.writeln(jsonEncode(map));
            }
          } catch (_) {}
        }
        await target.writeAsString(out.toString(), flush: true);
      }
      _fileBytes = await file.exists() ? await file.length() : 0;
    } catch (_) {}
  }

  String exportAsText({bool maskPrivate = false}) {
    final buffer = StringBuffer();
    buffer.writeln('=== ZakoFlu Logs ===');
    buffer.writeln('Exported: ${DateTime.now().toIso8601String()}');
    final env = _environment;
    for (final key in const [
      'App',
      'Platform',
      'Device',
      'Android SDK',
      'ABIs',
      'ABI',
      'Locale',
      'Processors',
      'Settings',
    ]) {
      final value = env[key];
      if (value != null && value.isNotEmpty) {
        buffer.writeln('$key: $value');
      }
    }
    buffer.writeln('Privacy mode: ${_privacyMode ? 'on' : 'off'}');
    buffer.writeln('Entries: ${_logs.length}');
    buffer.writeln('');
    final shouldMask = maskPrivate || _privacyMode;
    for (final entry in _logs) {
      final message = shouldMask
          ? redactPrivateContent(entry.message)
          : entry.message;
      buffer.writeln(entry.format(messageOverride: message));
    }
    return buffer.toString();
  }

  Future<String> exportToFile({
    String? outputPath,
    bool maskPrivate = false,
  }) async {
    final fileName = exportFileName;
    if (outputPath != null) {
      final file = File(outputPath);
      await file.writeAsString(exportAsText(maskPrivate: maskPrivate));
      return file.path;
    }

    final dir = await getApplicationDocumentsDirectory();
    final file = File(p.join(dir.path, fileName));
    await file.writeAsString(exportAsText(maskPrivate: maskPrivate));
    return file.path;
  }

  /// 生成默认导出文件名
  String get exportFileName {
    final timestamp = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '-')
        .split('.')
        .first;
    return 'zakoflu_log_$timestamp.txt';
  }

  /// Clears state between tests without touching disk or preferences.
  void resetForTesting() {
    _logs.clear();
    _forwarder = null;
    _privacyMode = false;
    _environment.clear();
    _initialized = false;
    _storageReady = false;
    _logFile = null;
    _logDirectory = null;
    _fileBytes = 0;
    _writeTail = Future<void>.value();
    _notifyChanged();
  }

  /// Test-only: attaches a temporary log directory without path_provider or
  /// shared_preferences.
  Future<void> initStorageForTesting(Directory dir) async {
    await dir.create(recursive: true);
    _logDirectory = dir;
    _logFile = File(p.join(dir.path, _logFileName));
    _storageReady = true;
    _fileBytes = await _logFile!.exists() ? await _logFile!.length() : 0;
    await _loadPersistedLogs();
  }

  /// Test-only: waits for queued disk writes to finish.
  Future<void> flushForTesting() => _writeTail;
}

/// 初始化日志系统
Future<void> setupLogCapture() async {
  await LogService.instance.initialize();
}

void logOutput(Object? object) {
  LogService.instance.captureOutput(object.toString());
}
