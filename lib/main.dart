import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:ui' show PlatformDispatcher;
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart'
    show LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:window_manager/window_manager.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:path/path.dart' as p;
import 'package:real_liquid_glass/real_liquid_glass.dart';
import 'dart:ffi' as ffi;
import 'package:ffi/ffi.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;

import 'src/screens/login_screen.dart';
import 'src/screens/main_screen.dart';
import 'src/widgets/desktop_floating_lyric.dart';
import 'src/utils/theme.dart';
import 'src/services/storage_service.dart';
import 'src/services/subtitle_library_service.dart';
import 'src/services/proxy_config.dart';
import 'src/services/account_database.dart';
import 'src/services/cache_service.dart';
import 'src/services/download_service.dart';
import 'src/services/audio_haptics_service.dart';
import 'src/services/floating_lyric_service.dart';
import 'src/services/log_service.dart';
import 'src/services/audio_player_service.dart';
import 'src/services/playback_history_service.dart';
import 'src/models/work.dart';
import 'l10n/app_localizations.dart';
import 'src/providers/audio_provider.dart';
import 'src/providers/auth_provider.dart';
import 'src/providers/locale_provider.dart';
import 'src/providers/theme_provider.dart';
import 'src/providers/update_provider.dart';
import 'src/utils/desktop_window_options.dart';
import 'src/utils/global_keys.dart';
import 'src/utils/system_ui_style.dart';
import 'src/widgets/screen_awake_observer.dart';
import 'src/services/preference_persistence.dart';

/// Registers license texts for native/third-party components that are not
/// covered by Flutter's auto-generated pub package NOTICES.
void _registerBundledThirdPartyLicenses() {
  LicenseRegistry.addLicense(() async* {
    for (final (package, asset) in const [
      ('ZakoFlu modification notice', 'assets/licenses/zakoflu-NOTICE.txt'),
      ('FFmpeg Kit / FFmpeg', 'assets/licenses/ffmpeg-kit-NOTICE.txt'),
      (
        'FFmpeg Kit audio / third-party audio codecs',
        'assets/licenses/ffmpeg-kit-audio-NOTICE.txt',
      ),
      ('libFLAC', 'assets/licenses/libFLAC-COPYING.Xiph.txt'),
      (
        'PDFium / AndroidPdfViewer / FreeType / libpng',
        'assets/licenses/pdfium-NOTICE.txt',
      ),
      ('AndroidX DataStore', 'assets/licenses/androidx-datastore-NOTICE.txt'),
      ('mimalloc', 'assets/licenses/mimalloc-NOTICE.txt'),
      ('mpv / libmpv', 'assets/licenses/mpv-GPL-2.0.txt'),
    ]) {
      try {
        final text = await rootBundle.loadString(asset);
        yield LicenseEntryWithLineBreaks([package], text);
      } catch (_) {
        // Missing notice asset must not break startup.
      }
    }
  });
}

void _setEnv(String key, String value) {
  if (!Platform.isLinux) return;
  final keyNative = key.toNativeUtf8();
  final valueNative = value.toNativeUtf8();
  try {
    final setenv = ffi.DynamicLibrary.process()
        .lookupFunction<
          ffi.Int32 Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Int32),
          int Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, int)
        >('setenv');
    setenv(keyNative, valueNative, 1);
  } finally {
    calloc.free(keyNative);
    calloc.free(valueNative);
  }
}

ffi.DynamicLibrary _openSqliteOnLinux() {
  final executableDir = p.dirname(Platform.resolvedExecutable);
  final candidates = <String>[
    p.join(executableDir, 'lib', 'libsqlite3.so.0'),
    p.join(executableDir, 'lib', 'libsqlite3.so'),
    'libsqlite3.so.0',
    'libsqlite3.so',
    '/lib/x86_64-linux-gnu/libsqlite3.so.0',
    '/usr/lib/x86_64-linux-gnu/libsqlite3.so.0',
  ];

  Object? lastError;
  for (final candidate in candidates.toSet()) {
    try {
      return ffi.DynamicLibrary.open(candidate);
    } catch (error) {
      lastError = error;
    }
  }

  throw ArgumentError(
    'Failed to load sqlite3 on Linux. Tried: ${candidates.join(', ')}. '
    'Last error: $lastError',
  );
}

void _initSqfliteFfi() {
  if (Platform.isLinux) {
    sqlite3_open.open.overrideFor(
      sqlite3_open.OperatingSystem.linux,
      _openSqliteOnLinux,
    );
  }

  sqfliteFfiInit();
}

Future<void> _configureMpv() async {
  if (!Platform.isLinux) return;

  try {
    final prefs = await PreferencePersistence.prefs();
    final passthrough = prefs.getBool('audio_passthrough_enabled') ?? false;
    final httpProxyUrl = ProxyConfig.httpProxyUrl;
    final httpsProxyUrl = ProxyConfig.httpsProxyUrl;
    final hasProxy = httpProxyUrl != null || httpsProxyUrl != null;

    // media_kit/mpv is a native network stack and does not inherit Dart's
    // HttpOverrides. Export the configured HTTP proxy before libmpv is
    // initialized so direct URL playback uses the same route as API/Dio.
    if (hasProxy) {
      if (httpProxyUrl != null) {
        _setEnv('http_proxy', httpProxyUrl);
        _setEnv('HTTP_PROXY', httpProxyUrl);
      }
      if (httpsProxyUrl != null) {
        _setEnv('https_proxy', httpsProxyUrl);
        _setEnv('HTTPS_PROXY', httpsProxyUrl);
      }
      const noProxy =
          'localhost,127.*,10.*,169.254.*,192.168.*,172.16.*,172.17.*,'
          '172.18.*,172.19.*,172.20.*,172.21.*,172.22.*,172.23.*,'
          '172.24.*,172.25.*,172.26.*,172.27.*,172.28.*,172.29.*,'
          '172.30.*,172.31.*,::1,fc00::*,fd*,fe80::*';
      _setEnv('no_proxy', noProxy);
      _setEnv('NO_PROXY', noProxy);
      LogService.instance.captureOutput(
        '[Audio] Native proxy configured: http=$httpProxyUrl https=$httpsProxyUrl',
      );
    } else {
      _setEnv('no_proxy', '*');
      _setEnv('NO_PROXY', '*');
    }

    final appSupportDir = await getApplicationSupportDirectory();
    final configDir = Directory(p.join(appSupportDir.path, 'mpv_config'));

    if (!await configDir.exists()) {
      await configDir.create(recursive: true);
    }

    final configFile = File(p.join(configDir.path, 'mpv.conf'));

    _setEnv('MPV_HOME', configDir.path);
    LogService.instance.captureOutput(
      '[Audio] Set MPV_HOME to: ${configDir.path}',
    );

    if (passthrough) {
      final configContent =
          '''
audio-spdif=ac3,dts,eac3
volume-max=400
log-file=${p.join(configDir.path, 'mpv_debug.log')}
msg-level=all=v
video=no
sub-auto=no
''';
      await configFile.writeAsString(configContent);
      LogService.instance.captureOutput(
        '[Audio] Updated mpv.conf: Exclusive Mode ENABLED (Forced)',
      );
    } else {
      final configContent =
          '''
volume-max=400
log-file=${p.join(configDir.path, 'mpv_debug.log')}
msg-level=all=v
video=no
sub-auto=no
''';
      await configFile.writeAsString(configContent);
      LogService.instance.captureOutput(
        '[Audio] Updated mpv.conf: Video Disabled',
      );
    }
  } catch (e) {
    LogService.instance.captureOutput('[Audio] Error configuring mpv: $e');
  }
}

void main(List<String> args) {
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      _installGlobalErrorHandlers();
      await setupLogCapture();
      await _runApp(args);
    },
    (error, stack) {
      LogService.instance.error(
        'Uncaught error',
        tag: 'Zone',
        exception: error,
        stackTrace: stack,
      );
    },
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) {
        parent.print(zone, line);
        LogService.instance.captureOutput(line);
      },
    ),
  );
}

void _installGlobalErrorHandlers() {
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    LogService.instance.error(
      'Flutter framework error',
      tag: 'FlutterError',
      exception: details.exception,
      stackTrace: details.stack,
    );
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    LogService.instance.error(
      'Platform error',
      tag: 'Platform',
      exception: error,
      stackTrace: stack,
    );
    return true;
  };
}

Future<void> _runApp(List<String> args) async {
  if (Platform.isAndroid) {
    await enableEdgeToEdgeSystemUi();
  }

  // 初始化代理配置，并让所有 HttpClient（API/下载/音频流）走代理
  await ProxyConfig.init();
  HttpOverrides.global = ZakoFluHttpOverrides();

  _registerBundledThirdPartyLicenses();

  if (args.firstOrNull == 'multi_window') {
    final windowId = args.length > 1 ? args[1] : '0';
    Map<String, dynamic> argument;
    try {
      argument = (args.length > 2 && args[2].isNotEmpty)
          ? jsonDecode(args[2]) as Map<String, dynamic>
          : const <String, dynamic>{};
    } catch (e) {
      LogService.instance.captureOutput(
        '[MultiWindow] Failed to parse arguments: $e',
      );
      argument = const <String, dynamic>{};
    }

    // Initialize window manager for the new window
    await windowManager.ensureInitialized();

    runApp(DesktopFloatingLyric(windowId: windowId, arguments: argument));
    return;
  }

  // Linux desktop uses media_kit/libmpv; Android uses just_audio's Media3 backend.
  if (Platform.isLinux) {
    await _configureMpv();
    JustAudioMediaKit.ensureInitialized();
    _initSqfliteFfi();
    databaseFactory = createDatabaseFactoryFfi(ffiInit: _initSqfliteFfi);

    await windowManager.ensureInitialized();
    final windowOptions = createDesktopWindowOptions();
    windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.show();
      await windowManager.focus();
    });

    final appDocDir = await getApplicationDocumentsDirectory();
    await Hive.initFlutter(p.join(appDocDir.path, 'ZakoFlu'));
  } else {
    await Hive.initFlutter();
  }
  await StorageService.init();

  // 在用户打开字幕库或备份前检查旧路径，其他页面无需等待。
  unawaited(
    SubtitleLibraryService.ensureInitialized().catchError((Object e) {
      LogService.instance.captureOutput(
        '[SubtitleLibrary] 字幕路径检查未完成，可在字幕库重试: $e',
      );
    }),
  );

  // Initialize account database
  await AccountDatabase.instance.database;

  // 只读取缓存的任务列表，避免大量本地文件时阻塞首帧；
  // 完整的磁盘同步放到首帧渲染后在后台执行。
  await DownloadService.instance.initialize(syncDisk: false);

  // Android applies this together with edge-to-edge before initialization.
  if (!Platform.isAndroid) {
    SystemChrome.setSystemUIOverlayStyle(transparentSystemBarsStyle);
  }

  // 允许横竖屏旋转
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);

  // Resolve the real native-material capability before providers choose the
  // first-run navigation style. Older Apple OSes stay on the classic default.
  await LiquidGlass.capabilities();

  runApp(const ProviderScope(child: ZakoFluApp()));
}

class ZakoFluApp extends ConsumerStatefulWidget {
  const ZakoFluApp({super.key});

  @override
  ConsumerState<ZakoFluApp> createState() => _ZakoFluAppState();
}

class _ZakoFluAppState extends ConsumerState<ZakoFluApp>
    with WindowListener, WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isLinux) {
      windowManager.addListener(this);
    }
    // Initialize audio and video services
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _initPlaybackHistoryService();
      ref.read(audioPlayerControllerProvider.notifier).initialize();

      // Silent update check on startup
      _checkForUpdates();

      // Reconcile downloaded files with disk after the first frame so large
      // local libraries do not delay entering the app.
      unawaited(DownloadService.instance.syncDownloadedFiles());

      // Check and clean the work cache after the first frame instead of
      // competing with startup. The normal (non-forced) call is throttled by
      // CacheService, so this does not rescan the disk on every launch.
      unawaited(
        CacheService.checkAndCleanCache().catchError((Object e) {
          LogService.instance.captureOutput('[Cache] 启动时检查缓存失败: $e');
        }),
      );
    });
  }

  void _initPlaybackHistoryService() {
    final historyService = PlaybackHistoryService.instance;

    // 注入 Work 获取回调
    historyService.onFetchWork = (workId) async {
      final api = ref.read(kikoeruApiServiceProvider);
      final json = await api.getWork(workId);
      return Work.fromJson(json);
    };

    // 绑定播放器
    historyService.attachPlayer(AudioPlayerService.instance);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (Platform.isLinux) {
      windowManager.removeListener(this);
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    final isForegroundActive = state == AppLifecycleState.resumed;
    AudioHapticsService.instance.setForegroundActive(isForegroundActive);

    // 应用进入后台时立即 flush 播放历史
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      PlaybackHistoryService.instance.flushNow(
        reason: FlushReason.appBackground,
      );
      AudioPlayerService.instance.persistPlaybackPosition();
    }
  }

  @override
  void onWindowClose() async {
    // 桌面端关闭窗口时 flush 播放历史
    await PlaybackHistoryService.instance.flushNow(reason: FlushReason.dispose);
    await AudioPlayerService.instance.persistPlaybackPosition();
    if (Platform.isLinux) {
      // 关闭主窗口时，同时关闭悬浮字幕窗口
      await FloatingLyricService.instance.hide();
    }
    super.onWindowClose();
  }

  /// Silently check for updates on startup
  Future<void> _checkForUpdates() async {
    try {
      final updateService = ref.read(updateServiceProvider);
      final updateInfo = await updateService.checkForUpdates();

      if (updateInfo != null && updateInfo.hasNewVersion) {
        ref.read(updateInfoProvider.notifier).state = updateInfo;
        ref.read(hasNewVersionProvider.notifier).state = true;

        // Check if red dot should be shown
        final shouldShow = await updateService.shouldShowRedDot();
        ref.read(showUpdateRedDotProvider.notifier).state = shouldShow;
      }
    } catch (e) {
      // Silent for the user, but keep the reason in the app log.
      LogService.instance.debug('[Update] 启动检查更新失败: $e', tag: 'Update');
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeSettings = ref.watch(themeSettingsProvider);
    final locale = ref.watch(localeProvider);
    final effectiveLocale =
        locale ?? WidgetsBinding.instance.platformDispatcher.locale;

    return DynamicColorBuilder(
      builder: (ColorScheme? lightDynamic, ColorScheme? darkDynamic) {
        // 根据用户设置决定是否使用动态颜色
        final ColorScheme? lightScheme =
            themeSettings.colorSchemeType == ColorSchemeType.dynamic
            ? lightDynamic
            : null;
        final ColorScheme? darkScheme =
            themeSettings.colorSchemeType == ColorSchemeType.dynamic
            ? darkDynamic
            : null;

        // 根据用户设置决定主题模式
        final requestedMode = switch (themeSettings.themeMode) {
          AppThemeMode.system => ThemeMode.system,
          AppThemeMode.light => ThemeMode.light,
          AppThemeMode.dark => ThemeMode.dark,
        };
        final mode = requestedMode;

        return MaterialApp(
          scaffoldMessengerKey: rootScaffoldMessengerKey,
          title: 'ZakoFlu',
          debugShowCheckedModeBanner: false,
          localizationsDelegates: S.localizationsDelegates,
          supportedLocales: S.supportedLocales,
          locale: locale,
          theme: AppTheme.lightTheme(
            lightScheme,
            themeSettings.colorSchemeType,
            effectiveLocale,
          ),
          darkTheme: AppTheme.darkTheme(
            darkScheme,
            themeSettings.colorSchemeType,
            effectiveLocale,
          ),
          themeMode: mode,
          home: ScreenAwakeObserver(child: _buildHomeScreen()),
        );
      },
    );
  }

  Widget _buildHomeScreen() {
    final authState = ref.watch(authProvider);

    // 如果有用户信息（包括离线模式），显示主页
    // 这样用户可以访问本地下载的内容
    if (authState.currentUser != null) {
      return const MainScreen();
    } else {
      return const LoginScreen();
    }
  }
}
