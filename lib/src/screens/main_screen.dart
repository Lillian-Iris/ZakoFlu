import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:real_liquid_glass/real_liquid_glass.dart';

import '../../l10n/app_localizations.dart';
import '../models/pending_transcode.dart';
import '../providers/audio_provider.dart';
import '../providers/update_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/transcode_provider.dart';
import '../widgets/main_bottom_navigation_bar.dart';
import '../widgets/mini_player.dart';
import '../widgets/liquid_glass_layout.dart';
import '../services/download_service.dart';
import '../services/log_service.dart';
import '../services/pending_transcode_store.dart';
import '../services/transcode_task_manager.dart';
import 'works_screen.dart';
import 'search_screen.dart';
import 'my_screen.dart';
import 'settings_screen.dart';
import '../providers/settings_provider.dart';

class MainScreen extends ConsumerStatefulWidget {
  const MainScreen({super.key});

  @override
  ConsumerState<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends ConsumerState<MainScreen> {
  static bool _resumePromptChecked = false;

  int _currentIndex = 0;
  static const int _settingsTabIndex = 3;

  // 使用 PageStorageBucket 来保存页面状态
  final PageStorageBucket _bucket = PageStorageBucket();
  final ValueNotifier<double> _liquidDockExtent = ValueNotifier(0);
  StreamSubscription<void>? _transcodeCompletionSubscription;
  // Tabs are built only after their first visit. Keeping the set means a tab
  // stays mounted once opened, so scroll positions and state are preserved.
  final Set<int> _visitedTabs = {0};

  late final List<Widget> _screens;

  @override
  void initState() {
    super.initState();
    _screens = const [
      WorksScreen(key: PageStorageKey('works_screen')),
      SearchScreen(key: PageStorageKey('search_screen')),
      MyScreen(key: PageStorageKey('my_screen')),
      SettingsScreen(key: PageStorageKey('settings_screen')),
    ];
    _transcodeCompletionSubscription = TranscodeTaskManager
        .instance
        .completionStream
        .listen((_) {
          if (!mounted) return;
          ref.read(transcodeRevisionProvider.notifier).state++;
        });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_promptPendingTranscodes());
    });
  }

  Future<void> _promptPendingTranscodes() async {
    if (_resumePromptChecked) return;
    _resumePromptChecked = true;

    final List<PendingTranscodeBatch> pending;
    try {
      pending = await PendingTranscodeStore.instance.loadPendingBatches();
    } catch (e) {
      LogService.instance.error('[Transcode] 读取待恢复任务失败: $e', tag: 'Transcode');
      return;
    }
    if (!mounted || pending.isEmpty) return;

    final totalFiles = pending.fold<int>(
      0,
      (sum, batch) => sum + batch.remainingCount,
    );
    final formats = pending
        .map((batch) => batch.format.displayName)
        .toSet()
        .join(', ');
    LogService.instance.info(
      '[Transcode] 检测到上次未完成的转码任务: $totalFiles 个文件 ($formats)',
      tag: 'Transcode',
    );

    final l10n = S.of(context);
    final shouldResume = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text(l10n.transcodeResumeTitle),
          content: Text(l10n.transcodeResumeMessage(totalFiles, formats)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(l10n.transcodeResumeDiscard),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(l10n.transcodeResumeContinue),
            ),
          ],
        ),
      ),
    );
    if (!mounted || shouldResume == null) return;

    if (shouldResume) {
      LogService.instance.info(
        '[Transcode] 用户选择继续转码: $totalFiles 个文件',
        tag: 'Transcode',
      );
      await _resumePendingTranscodes(pending);
    } else {
      LogService.instance.info(
        '[Transcode] 用户选择丢弃待恢复任务: $totalFiles 个文件',
        tag: 'Transcode',
      );
      try {
        await PendingTranscodeStore.instance.removeBatches(
          pending.map((batch) => batch.id),
        );
      } catch (e) {
        LogService.instance.warning(
          '[Transcode] 清除待恢复任务失败: $e',
          tag: 'Transcode',
        );
      }
    }
  }

  Future<void> _resumePendingTranscodes(
    List<PendingTranscodeBatch> batches,
  ) async {
    final autoBatches = batches
        .where((batch) => batch.source == PendingTranscodeSource.auto)
        .toList();
    if (autoBatches.isNotEmpty) {
      LogService.instance.info(
        '[Transcode] 开始恢复自动转码: ${autoBatches.length} 个任务',
        tag: 'Transcode',
      );
      unawaited(
        DownloadService.instance
            .resumePendingTranscodes(autoBatches)
            .catchError((Object e) {
              LogService.instance.error(
                '[Transcode] 恢复自动转码异常: $e',
                tag: 'Transcode',
              );
            }),
      );
    }

    final manualBatches = batches
        .where((batch) => batch.source == PendingTranscodeSource.manual)
        .toList();
    for (final batch in manualBatches) {
      if (!mounted) return;
      final remaining = batch.entries
          .where((entry) => !entry.isCompleted)
          .toList();
      if (remaining.isEmpty) {
        await PendingTranscodeStore.instance.removeBatch(batch.id);
        continue;
      }
      LogService.instance.info(
        '[Transcode] 恢复手动批量转码: 剩余 ${remaining.length}/'
        '${batch.entries.length} 个文件 -> ${batch.format.displayName}',
        tag: 'Transcode',
      );
      final originalSizes = <String, int>{
        for (final entry in remaining)
          if (entry.originalSize != null)
            entry.relativePath: entry.originalSize!,
      };
      unawaited(
        TranscodeTaskManager.instance
            .startManualBatch(
              workDir: Directory(batch.workDir),
              relativePaths: [
                for (final entry in remaining) entry.relativePath,
              ],
              format: batch.format,
              originalSizes: originalSizes,
              resumeBatchId: batch.id,
            )
            .then<void>(
              (_) {},
              onError: (Object e) {
                LogService.instance.error(
                  '[Transcode] 恢复手动批量转码异常: $e',
                  tag: 'Transcode',
                );
              },
            ),
      );
    }
  }

  @override
  void dispose() {
    unawaited(_transcodeCompletionSubscription?.cancel());
    _liquidDockExtent.dispose();
    super.dispose();
  }

  List<NavigationDestination> _buildDestinations(
    BuildContext context,
    bool showUpdateBadge,
  ) {
    final s = S.of(context);
    return [
      NavigationDestination(
        icon: const Icon(Icons.home_outlined),
        selectedIcon: const Icon(Icons.home),
        label: s.navHome,
      ),
      NavigationDestination(
        icon: const Icon(Icons.search_outlined),
        selectedIcon: const Icon(Icons.search),
        label: s.navSearch,
      ),
      NavigationDestination(
        icon: const Icon(Icons.favorite_border),
        selectedIcon: const Icon(Icons.favorite),
        label: s.navMy,
      ),
      NavigationDestination(
        icon: Badge(
          isLabelVisible: showUpdateBadge,
          child: const Icon(Icons.settings_outlined),
        ),
        selectedIcon: Badge(
          isLabelVisible: showUpdateBadge,
          child: const Icon(Icons.settings),
        ),
        label: s.navSettings,
      ),
    ];
  }

  void _handleDestinationSelected(int index) {
    if (_currentIndex == index) {
      return;
    }

    _visitedTabs.add(index);
    setState(() {
      _currentIndex = index;
    });

    if (index == _settingsTabIndex) {
      ref.read(settingsCacheRefreshTriggerProvider.notifier).state++;
    }
  }

  Widget _buildPages() {
    return PageStorage(
      bucket: _bucket,
      child: IndexedStack(
        index: _currentIndex,
        children: List.generate(_screens.length, (index) {
          if (!_visitedTabs.contains(index)) {
            return const SizedBox.shrink();
          }
          return HeroMode(
            enabled: index == _currentIndex,
            child: _screens[index],
          );
        }),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    final showUpdateBadge = ref.watch(showUpdateRedDotProvider);
    final useLiquidGlass = ref.watch(liquidGlassNavigationProvider);
    final destinations = _buildDestinations(context, showUpdateBadge);

    if (isLandscape) {
      // 横屏布局：使用 NavigationRail
      final landscapeScaffold = Scaffold(
        body: Stack(
          children: [
            // 主内容区域
            Row(
              children: [
                // 侧边导航栏
                SafeArea(
                  child: SingleChildScrollView(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minHeight:
                            MediaQuery.of(context).size.height -
                            MediaQuery.of(context).padding.top -
                            MediaQuery.of(context).padding.bottom,
                      ),
                      child: IntrinsicHeight(
                        child: Padding(
                          padding: useLiquidGlass
                              ? const EdgeInsets.all(8)
                              : EdgeInsets.zero,
                          child: useLiquidGlass
                              ? Consumer(
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(28),
                                    child: _buildNavigationRail(destinations),
                                  ),
                                  builder: (context, ref, child) {
                                    return LiquidGlassContainer(
                                      shape:
                                          const LiquidGlassShape.roundedRectangle(
                                            28,
                                          ),
                                      fallbackIntensity: ref.watch(
                                        fallbackGlassTransparencyProvider,
                                      ),
                                      child: child,
                                    );
                                  },
                                )
                              : _buildNavigationRail(destinations),
                        ),
                      ),
                    ),
                  ),
                ),
                const VerticalDivider(thickness: 1, width: 1),
                // 页面内容
                Expanded(
                  child: Consumer(
                    builder: (context, ref, child) {
                      final authState = ref.watch(authProvider);
                      final isOfflineMode =
                          authState.currentUser != null &&
                          !authState.isLoggedIn &&
                          authState.error != null;

                      final pages = _buildPages();
                      final miniPlayer = Consumer(
                        builder: (context, ref, child) {
                          final currentTrack = ref.watch(currentTrackProvider);
                          return currentTrack.when(
                            data: (track) => track != null
                                ? const MiniPlayer()
                                : const SizedBox.shrink(),
                            loading: () => const SizedBox.shrink(),
                            error: (_, __) => const SizedBox.shrink(),
                          );
                        },
                      );

                      final content = useLiquidGlass
                          ? LiquidGlassDockOverlay(
                              onExtentChanged: (extent) {
                                if (_liquidDockExtent.value != extent) {
                                  _liquidDockExtent.value = extent;
                                }
                              },
                              dock: AnimatedSize(
                                duration: const Duration(milliseconds: 180),
                                curve: Curves.easeOutCubic,
                                alignment: Alignment.bottomCenter,
                                child: miniPlayer,
                              ),
                              child: pages,
                            )
                          : Column(
                              children: [
                                Expanded(child: pages),
                                miniPlayer,
                              ],
                            );

                      return Padding(
                        padding: EdgeInsets.only(top: isOfflineMode ? 30 : 0),
                        child: SafeArea(
                          top: false,
                          bottom: !useLiquidGlass,
                          child: content,
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
            // 离线模式提示横幅（覆盖在顶部）
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Consumer(
                builder: (context, ref, child) {
                  final authState = ref.watch(authProvider);
                  final isOfflineMode =
                      authState.currentUser != null &&
                      !authState.isLoggedIn &&
                      authState.error != null;

                  if (!isOfflineMode) {
                    return const SizedBox.shrink();
                  }

                  final topPadding = MediaQuery.of(context).padding.top;

                  return Container(
                    width: double.infinity,
                    padding: EdgeInsets.fromLTRB(12, topPadding + 4, 12, 4),
                    color: Colors.orange.shade800,
                    child: Row(
                      children: [
                        const Icon(
                          Icons.cloud_off,
                          size: 14,
                          color: Colors.white,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            S.of(context).offlineModeMessage,
                            style: const TextStyle(
                              fontSize: 11,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: () async {
                            final notifier = ref.read(authProvider.notifier);
                            await notifier.retryConnection();
                          },
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: Text(
                            S.of(context).retry,
                            style: const TextStyle(
                              fontSize: 11,
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      );
      return useLiquidGlass
          ? LiquidGlassDockScope(
              notifier: _liquidDockExtent,
              child: landscapeScaffold,
            )
          : landscapeScaffold;
    }

    // 竖屏布局：液态玻璃模式把导航栏悬浮在页面内容上方，经典模式
    // 继续使用 Scaffold 的 bottomNavigationBar 插槽。
    final miniPlayer = Consumer(
      builder: (context, ref, child) {
        final currentTrack = ref.watch(currentTrackProvider);
        return currentTrack.when(
          data: (track) =>
              track != null ? const MiniPlayer() : const SizedBox.shrink(),
          loading: () => const SizedBox.shrink(),
          error: (_, __) => const SizedBox.shrink(),
        );
      },
    );
    final bottomNavigation = Consumer(
      child: miniPlayer,
      builder: (context, ref, child) {
        return MainBottomNavigationBar(
          selectedIndex: _currentIndex,
          onDestinationSelected: _handleDestinationSelected,
          destinations: destinations,
          liquidGlass: useLiquidGlass,
          fallbackGlassTransparency: ref.watch(
            fallbackGlassTransparencyProvider,
          ),
          showUpdateBadge: showUpdateBadge,
          onLayoutExtentChanged: (extent) {
            if (_liquidDockExtent.value != extent) {
              _liquidDockExtent.value = extent;
            }
          },
          miniPlayer: child!,
        );
      },
    );

    final portraitScaffold = Scaffold(
      body: Stack(
        children: [
          // 主内容
          Consumer(
            builder: (context, ref, child) {
              final authState = ref.watch(authProvider);
              final isOfflineMode =
                  authState.currentUser != null &&
                  !authState.isLoggedIn &&
                  authState.error != null;

              return Padding(
                padding: EdgeInsets.only(top: isOfflineMode ? 30 : 0),
                child: SafeArea(
                  top: false,
                  bottom: false,
                  child: LiquidGlassDockMediaQuery(child: _buildPages()),
                ),
              );
            },
          ),
          // 离线模式提示横幅（覆盖在顶部）
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Consumer(
              builder: (context, ref, child) {
                final authState = ref.watch(authProvider);
                final isOfflineMode =
                    authState.currentUser != null &&
                    !authState.isLoggedIn &&
                    authState.error != null;

                if (!isOfflineMode) {
                  return const SizedBox.shrink();
                }

                final topPadding = MediaQuery.of(context).padding.top;

                return Container(
                  width: double.infinity,
                  padding: EdgeInsets.fromLTRB(12, topPadding + 4, 12, 4),
                  color: Colors.orange.shade800,
                  child: Row(
                    children: [
                      const Icon(
                        Icons.cloud_off,
                        size: 14,
                        color: Colors.white,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          S.of(context).offlineModeMessage,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.white,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () async {
                          final notifier = ref.read(authProvider.notifier);
                          await notifier.retryConnection();
                        },
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Text(
                          S.of(context).retry,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          if (useLiquidGlass)
            Positioned(left: 0, right: 0, bottom: 0, child: bottomNavigation),
        ],
      ),
      bottomNavigationBar: useLiquidGlass ? null : bottomNavigation,
    );
    return useLiquidGlass
        ? LiquidGlassDockScope(
            notifier: _liquidDockExtent,
            child: portraitScaffold,
          )
        : portraitScaffold;
  }

  Widget _buildNavigationRail(List<NavigationDestination> destinations) {
    return NavigationRail(
      selectedIndex: _currentIndex,
      onDestinationSelected: _handleDestinationSelected,
      labelType: NavigationRailLabelType.selected,
      destinations: destinations
          .map(
            (dest) => NavigationRailDestination(
              icon: dest.icon,
              selectedIcon: dest.selectedIcon,
              label: Text(dest.label),
            ),
          )
          .toList(),
    );
  }
}
