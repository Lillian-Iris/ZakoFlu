import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../models/audio_gain_settings.dart';
import '../../models/audio_tap_playlist_mode.dart';
import '../../models/audio_format.dart';

export '../../models/audio_format.dart';
import '../../models/sort_options.dart';
import '../../services/download_service.dart';
import '../../services/channel_swap_service.dart';
import '../../services/preference_persistence.dart';
import '../../services/persistent_enum_preference.dart';

/// Controls how tapping an audio file updates the playback queue.
class AudioTapPlaylistModeNotifier extends StateNotifier<AudioTapPlaylistMode> {
  static const String preferenceKey = 'audio_tap_playlist_mode';

  AudioTapPlaylistModeNotifier() : super(AudioTapPlaylistMode.replaceQueue) {
    _preferenceLoad = _loadPreference();
  }

  late final Future<void> _preferenceLoad;
  final _preference = PersistentEnumPreference<AudioTapPlaylistMode>(
    key: preferenceKey,
    values: AudioTapPlaylistMode.values,
    fallback: AudioTapPlaylistMode.replaceQueue,
  );

  Future<void> _loadPreference() async {
    final savedMode = await _preference.load();
    if (savedMode != null) {
      state = savedMode;
    }
  }

  Future<void> updateMode(AudioTapPlaylistMode mode) async {
    state = mode;
    await _preference.save(mode);
  }

  Future<AudioTapPlaylistMode> getMode() async {
    await _preferenceLoad;
    return state;
  }
}

final audioTapPlaylistModeProvider =
    StateNotifierProvider<AudioTapPlaylistModeNotifier, AudioTapPlaylistMode>((
      ref,
    ) {
      return AudioTapPlaylistModeNotifier();
    });

/// 音频格式类型

/// 翻译源

class AudioFormatPreference {
  final List<AudioFormat> priority;

  const AudioFormatPreference({
    this.priority = const [
      AudioFormat.mp3,
      AudioFormat.flac,
      AudioFormat.wav,
      AudioFormat.opus,
      AudioFormat.m4a,
      AudioFormat.aac,
    ],
  });

  AudioFormatPreference copyWith({List<AudioFormat>? priority}) {
    return AudioFormatPreference(priority: priority ?? this.priority);
  }
}

/// 音频格式优先级控制器
class AudioFormatPreferenceNotifier
    extends StateNotifier<AudioFormatPreference> {
  static const String _preferenceKey = 'audio_format_preference';
  bool _changedLocally = false;

  AudioFormatPreferenceNotifier() : super(const AudioFormatPreference()) {
    _loadPreference();
  }

  Future<void> _loadPreference() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      if (_changedLocally) return;
      final savedOrder = prefs.getStringList(_preferenceKey);

      if (savedOrder != null && savedOrder.isNotEmpty) {
        final priority = savedOrder
            .map(
              (ext) => AudioFormat.values.firstWhere(
                (format) => format.extension == ext,
                orElse: () => AudioFormat.mp3,
              ),
            )
            .toList();

        // 确保所有格式都存在
        for (final format in AudioFormat.values) {
          if (!priority.contains(format)) {
            priority.add(format);
          }
        }

        state = AudioFormatPreference(priority: priority);
      }
    } catch (error) {
      PreferencePersistence.logReadFailure(_preferenceKey, error);
      state = const AudioFormatPreference();
    }
  }

  Future<void> updatePriority(List<AudioFormat> newPriority) async {
    _changedLocally = true;
    state = state.copyWith(priority: newPriority);
    await _savePreference();
  }

  Future<void> _savePreference() async {
    final order = state.priority.map((format) => format.extension).toList();
    await PreferencePersistence.write(
      _preferenceKey,
      (prefs) => prefs.setStringList(_preferenceKey, order),
    );
  }

  Future<void> resetToDefault() async {
    _changedLocally = true;
    state = const AudioFormatPreference();
    await _savePreference();
  }
}

/// 音频格式优先级提供者
final audioFormatPreferenceProvider =
    StateNotifierProvider<AudioFormatPreferenceNotifier, AudioFormatPreference>(
      (ref) {
        return AudioFormatPreferenceNotifier();
      },
    );

/// 下一首预加载阈值档位

enum PreloadThresholdMode {
  off('off'),
  seconds10('seconds10'),
  seconds20('seconds20'),
  seconds30('seconds30'),
  custom('custom');

  final String value;
  const PreloadThresholdMode(this.value);

  static PreloadThresholdMode fromValue(String? v) => values.firstWhere(
    (m) => m.value == v,
    orElse: () => PreloadThresholdMode.seconds10,
  );
}

/// 下一首预加载设置
class PreloadNextSettings {
  static const int minSeconds = 1;
  static const int maxSeconds = 300;
  static const int defaultCustomSeconds = 30;

  final PreloadThresholdMode mode;
  final int customSeconds;

  const PreloadNextSettings({
    this.mode = PreloadThresholdMode.seconds10,
    this.customSeconds = defaultCustomSeconds,
  });

  /// 生效阈值秒数，null 表示关闭预加载
  int? get effectiveSeconds {
    switch (mode) {
      case PreloadThresholdMode.off:
        return null;
      case PreloadThresholdMode.seconds10:
        return 10;
      case PreloadThresholdMode.seconds20:
        return 20;
      case PreloadThresholdMode.seconds30:
        return 30;
      case PreloadThresholdMode.custom:
        return customSeconds.clamp(minSeconds, maxSeconds);
    }
  }

  PreloadNextSettings copyWith({
    PreloadThresholdMode? mode,
    int? customSeconds,
  }) {
    return PreloadNextSettings(
      mode: mode ?? this.mode,
      customSeconds: customSeconds ?? this.customSeconds,
    );
  }
}

/// 下一首预加载设置控制器
class PreloadNextSettingsNotifier extends StateNotifier<PreloadNextSettings> {
  static const String _modeKey = 'preload_next_mode';
  static const String _customKey = 'preload_next_custom_seconds';

  PreloadNextSettingsNotifier() : super(const PreloadNextSettings()) {
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      if (!mounted) return;
      final customRaw = prefs.getInt(_customKey);
      const custom = PreloadNextSettings.defaultCustomSeconds;
      final stored = customRaw ?? custom;
      final normalized = stored.clamp(
        PreloadNextSettings.minSeconds,
        PreloadNextSettings.maxSeconds,
      );
      state = PreloadNextSettings(
        mode: PreloadThresholdMode.fromValue(prefs.getString(_modeKey)),
        customSeconds: normalized,
      );
    } catch (error) {
      PreferencePersistence.logReadFailure('preload_next', error);
      if (!mounted) return;
      state = const PreloadNextSettings();
    }
  }

  Future<void> updateMode(PreloadThresholdMode mode) async {
    state = state.copyWith(mode: mode);
    await PreferencePersistence.write(
      _modeKey,
      (prefs) => prefs.setString(_modeKey, mode.value),
    );
  }

  Future<void> updateCustomSeconds(int seconds) async {
    final normalized = seconds.clamp(
      PreloadNextSettings.minSeconds,
      PreloadNextSettings.maxSeconds,
    );
    state = state.copyWith(customSeconds: normalized);
    await PreferencePersistence.write(
      _customKey,
      (prefs) => prefs.setInt(_customKey, normalized),
    );
  }
}

/// 下一首预加载设置提供者
final preloadNextSettingsProvider =
    StateNotifierProvider<PreloadNextSettingsNotifier, PreloadNextSettings>((
      ref,
    ) {
      return PreloadNextSettingsNotifier();
    });

class AudioHapticsSettings {
  static const double minIntensity = 0.2;
  static const double maxIntensity = 1.0;
  static const double defaultIntensity = 0.85;

  final bool enabled;
  final double intensity;

  const AudioHapticsSettings({
    this.enabled = false,
    this.intensity = defaultIntensity,
  });

  AudioHapticsSettings copyWith({bool? enabled, double? intensity}) {
    return AudioHapticsSettings(
      enabled: enabled ?? this.enabled,
      intensity: normalizeIntensity(intensity ?? this.intensity),
    );
  }

  static double normalizeIntensity(double value) {
    return value.clamp(minIntensity, maxIntensity).toDouble();
  }
}

class AudioHapticsSettingsNotifier extends StateNotifier<AudioHapticsSettings> {
  static const String _enabledKey = 'audio_haptics_enabled';
  static const String _intensityKey = 'audio_haptics_intensity';
  bool _changedLocally = false;

  AudioHapticsSettingsNotifier() : super(const AudioHapticsSettings()) {
    _loadPreferences();
  }

  Future<void> _loadPreferences() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      if (!mounted || _changedLocally) return;
      if (!mounted) return;
      state = AudioHapticsSettings(
        enabled: prefs.getBool(_enabledKey) ?? false,
        intensity: AudioHapticsSettings.normalizeIntensity(
          prefs.getDouble(_intensityKey) ??
              AudioHapticsSettings.defaultIntensity,
        ),
      );
    } catch (error) {
      PreferencePersistence.logReadFailure('audio_haptics', error);
      if (!mounted) return;
      state = const AudioHapticsSettings();
    }
  }

  Future<void> setEnabled(bool enabled) async {
    _changedLocally = true;
    state = state.copyWith(enabled: enabled);
    await PreferencePersistence.write(
      _enabledKey,
      (prefs) => prefs.setBool(_enabledKey, enabled),
    );
  }

  Future<void> setIntensity(double intensity) async {
    _changedLocally = true;
    final normalized = AudioHapticsSettings.normalizeIntensity(intensity);
    state = state.copyWith(intensity: normalized);
    await PreferencePersistence.write(
      _intensityKey,
      (prefs) => prefs.setDouble(_intensityKey, normalized),
    );
  }

  Future<void> resetToDefault() async {
    _changedLocally = true;
    state = const AudioHapticsSettings();
    await PreferencePersistence.writeAll('audio_haptics_reset', [
      (prefs) => prefs.setBool(_enabledKey, state.enabled),
      (prefs) => prefs.setDouble(_intensityKey, state.intensity),
    ]);
  }
}

final audioHapticsSettingsProvider =
    StateNotifierProvider<AudioHapticsSettingsNotifier, AudioHapticsSettings>((
      ref,
    ) {
      return AudioHapticsSettingsNotifier();
    });

class AudioGainSettingsNotifier extends StateNotifier<AudioGainSettings> {
  static const String preferenceKey = 'global_audio_gain_db';
  bool _changedLocally = false;

  AudioGainSettingsNotifier() : super(const AudioGainSettings()) {
    _loadPreference();
  }

  Future<void> _loadPreference() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      if (!mounted || _changedLocally) return;
      state = AudioGainSettings(
        decibels: AudioGainSettings.normalize(
          prefs.getDouble(preferenceKey) ?? AudioGainSettings.defaultDecibels,
        ),
      );
    } catch (error) {
      PreferencePersistence.logReadFailure(preferenceKey, error);
      if (!mounted || _changedLocally) return;
      state = const AudioGainSettings();
    }
  }

  Future<void> setDecibels(double decibels) async {
    _changedLocally = true;
    state = AudioGainSettings(decibels: AudioGainSettings.normalize(decibels));
    await PreferencePersistence.write(
      preferenceKey,
      (prefs) => prefs.setDouble(preferenceKey, state.decibels),
    );
  }

  Future<void> resetToDefault() {
    return setDecibels(AudioGainSettings.defaultDecibels);
  }
}

final audioGainSettingsProvider =
    StateNotifierProvider<AudioGainSettingsNotifier, AudioGainSettings>((ref) {
      return AudioGainSettingsNotifier();
    });

/// 分页大小设置
class PageSizeNotifier extends StateNotifier<int> {
  static const String _preferenceKey = 'page_size_preference';
  static const int defaultSize = 40;

  PageSizeNotifier() : super(defaultSize) {
    _loadPreference();
  }

  Future<void> _loadPreference() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      final savedValue = prefs.getInt(_preferenceKey);
      if (savedValue != null && [20, 40, 60, 100].contains(savedValue)) {
        state = savedValue;
      }
    } catch (error) {
      PreferencePersistence.logReadFailure(_preferenceKey, error);
      state = defaultSize;
    }
  }

  Future<void> updatePageSize(int size) async {
    if (![20, 40, 60, 100].contains(size)) return;
    state = size;
    await PreferencePersistence.write(
      _preferenceKey,
      (prefs) => prefs.setInt(_preferenceKey, size),
    );
  }
}

/// 分页大小提供者
final pageSizeProvider = StateNotifierProvider<PageSizeNotifier, int>((ref) {
  return PageSizeNotifier();
});

/// 屏幕常亮设置
class KeepScreenAwakeNotifier extends StateNotifier<bool> {
  static const String preferenceKey = 'keep_screen_awake_enabled';

  KeepScreenAwakeNotifier() : super(false) {
    _loadPreference();
  }

  Future<void> _loadPreference() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      if (!mounted) return;
      state = prefs.getBool(preferenceKey) ?? false;
    } catch (error) {
      PreferencePersistence.logReadFailure(preferenceKey, error);
      if (!mounted) return;
      state = false;
    }
  }

  Future<void> setEnabled(bool enabled) async {
    state = enabled;
    await PreferencePersistence.write(
      preferenceKey,
      (prefs) => prefs.setBool(preferenceKey, enabled),
    );
  }
}

final keepScreenAwakeProvider =
    StateNotifierProvider<KeepScreenAwakeNotifier, bool>((ref) {
      return KeepScreenAwakeNotifier();
    });

/// Android 左右声道交换设置
class ChannelSwapNotifier extends StateNotifier<bool> {
  static const String preferenceKey = 'channel_swap_enabled';

  ChannelSwapNotifier() : super(false) {
    _loadPreference();
  }

  Future<void> _loadPreference() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      if (!mounted) return;
      final enabled = prefs.getBool(preferenceKey) ?? false;
      state = enabled;
      await ChannelSwapService.instance.setEnabled(enabled);
    } catch (error) {
      PreferencePersistence.logReadFailure(preferenceKey, error);
      if (!mounted) return;
      state = false;
    }
  }

  Future<void> setEnabled(bool enabled) async {
    state = enabled;
    await ChannelSwapService.instance.setEnabled(enabled);
    await PreferencePersistence.write(
      preferenceKey,
      (prefs) => prefs.setBool(preferenceKey, enabled),
    );
  }
}

final channelSwapProvider = StateNotifierProvider<ChannelSwapNotifier, bool>((
  ref,
) {
  return ChannelSwapNotifier();
});

/// 最大同时下载数设置（1–10，默认 5）
class MaxConcurrentDownloadsNotifier extends StateNotifier<int> {
  MaxConcurrentDownloadsNotifier()
    : super(DownloadService.defaultConcurrentDownloads) {
    _loadPreference();
  }

  bool _changedLocally = false;

  Future<void> _loadPreference() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      if (!mounted || _changedLocally) return;
      final stored = prefs.getInt(DownloadService.maxConcurrentDownloadsKey);
      state = (stored ?? DownloadService.defaultConcurrentDownloads).clamp(
        DownloadService.minConcurrentDownloads,
        DownloadService.maxConcurrentDownloadsCap,
      );
    } catch (error) {
      PreferencePersistence.logReadFailure(
        DownloadService.maxConcurrentDownloadsKey,
        error,
      );
      if (!mounted) return;
      state = DownloadService.defaultConcurrentDownloads;
    }
  }

  Future<void> setValue(int value) async {
    _changedLocally = true;
    final normalized = value.clamp(
      DownloadService.minConcurrentDownloads,
      DownloadService.maxConcurrentDownloadsCap,
    );
    state = normalized;
    await PreferencePersistence.write(
      DownloadService.maxConcurrentDownloadsKey,
      (prefs) =>
          prefs.setInt(DownloadService.maxConcurrentDownloadsKey, normalized),
    );
    // 调大上限后立即调度等待中的任务
    DownloadService.instance.kickQueue();
  }
}

final maxConcurrentDownloadsProvider =
    StateNotifierProvider<MaxConcurrentDownloadsNotifier, int>((ref) {
      return MaxConcurrentDownloadsNotifier();
    });

/// 默认排序设置状态
class DefaultSortState {
  final SortOrder order;
  final SortDirection direction;

  const DefaultSortState({
    this.order = SortOrder.release,
    this.direction = SortDirection.desc,
  });
}

/// 音频直通模式设置
class AudioPassthroughNotifier extends StateNotifier<bool> {
  static const String _preferenceKey = 'audio_passthrough_enabled';

  AudioPassthroughNotifier() : super(false) {
    _loadPreference();
  }

  Future<void> _loadPreference() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      state = prefs.getBool(_preferenceKey) ?? false;
    } catch (error) {
      PreferencePersistence.logReadFailure(_preferenceKey, error);
      state = false;
    }
  }

  Future<void> toggle(bool enabled) async {
    state = enabled;
    await PreferencePersistence.write(
      _preferenceKey,
      (prefs) => prefs.setBool(_preferenceKey, enabled),
    );
  }
}

/// 音频直通模式提供者
final audioPassthroughProvider =
    StateNotifierProvider<AudioPassthroughNotifier, bool>((ref) {
      return AudioPassthroughNotifier();
    });

/// 默认排序设置
class DefaultSortNotifier extends StateNotifier<DefaultSortState> {
  static const String _orderKey = 'default_sort_order';
  static const String _directionKey = 'default_sort_direction';

  DefaultSortNotifier() : super(const DefaultSortState()) {
    _loadPreference();
  }

  Future<void> _loadPreference() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      final orderValue = prefs.getString(_orderKey);
      final directionValue = prefs.getString(_directionKey);

      SortOrder order = SortOrder.release;
      if (orderValue != null) {
        order = SortOrder.values.firstWhere(
          (e) => e.value == orderValue,
          orElse: () => SortOrder.release,
        );
      }

      SortDirection direction = SortDirection.desc;
      if (directionValue != null) {
        direction = SortDirection.values.firstWhere(
          (e) => e.value == directionValue,
          orElse: () => SortDirection.desc,
        );
      }

      state = DefaultSortState(order: order, direction: direction);
    } catch (error) {
      PreferencePersistence.logReadFailure('default_sort', error);
    }
  }

  Future<void> updateDefaultSort(
    SortOrder order,
    SortDirection direction,
  ) async {
    state = DefaultSortState(order: order, direction: direction);
    await PreferencePersistence.writeAll('default_sort', [
      (prefs) => prefs.setString(_orderKey, order.value),
      (prefs) => prefs.setString(_directionKey, direction.value),
    ]);
  }
}

/// 默认排序提供者
final defaultSortProvider =
    StateNotifierProvider<DefaultSortNotifier, DefaultSortState>((ref) {
      return DefaultSortNotifier();
    });
