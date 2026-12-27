import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:real_liquid_glass/real_liquid_glass.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/audio_gain_settings.dart';
import '../models/audio_tap_playlist_mode.dart';
import '../models/llm_api_protocol.dart';
import '../models/sort_options.dart';
import '../utils/preference_persistence.dart';
import '../utils/persistent_enum_preference.dart';
import '../services/download_service.dart';

/// Triggers when Settings screen should refresh cache-related information.
final settingsCacheRefreshTriggerProvider = StateProvider<int>((ref) => 0);

/// Triggers when Subtitle Library screen should refresh (e.g., after path change).
final subtitleLibraryRefreshTriggerProvider = StateProvider<int>((ref) => 0);

/// Controls the optional liquid-glass treatment for the main navigation and
/// the mini player. Native Liquid Glass is unavailable on Android/Linux, so
/// it defaults to off while the fallback remains an explicit choice.
class LiquidGlassNavigationNotifier extends StateNotifier<bool> {
  static const String preferenceKey = 'liquid_glass_navigation_enabled';

  LiquidGlassNavigationNotifier() : super(defaultValue) {
    _loadPreference();
  }

  static bool defaultForCapabilities(LiquidGlassCapabilities? capabilities) {
    // Only Android and Linux are maintained; native Liquid Glass is Apple-only.
    return false;
  }

  static bool get defaultValue =>
      defaultForCapabilities(LiquidGlass.cachedCapabilities);

  bool _changedLocally = false;

  Future<void> _loadPreference() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted || _changedLocally) return;
      final savedValue = prefs.getBool(preferenceKey);
      if (savedValue != null) {
        state = savedValue;
        return;
      }

      final capabilities =
          LiquidGlass.cachedCapabilities ?? await LiquidGlass.capabilities();
      if (!mounted || _changedLocally) return;
      state = defaultForCapabilities(capabilities);
    } catch (error) {
      PreferencePersistence.logReadFailure(preferenceKey, error);
      if (!mounted || _changedLocally) return;
      state = defaultValue;
    }
  }

  Future<void> setEnabled(bool enabled) async {
    _changedLocally = true;
    state = enabled;
    await PreferencePersistence.write(
      preferenceKey,
      (prefs) => prefs.setBool(preferenceKey, enabled),
    );
  }

  Future<void> resetToDefault() async {
    final capabilities =
        LiquidGlass.cachedCapabilities ?? await LiquidGlass.capabilities();
    await setEnabled(defaultForCapabilities(capabilities));
  }
}

final liquidGlassNavigationProvider =
    StateNotifierProvider<LiquidGlassNavigationNotifier, bool>((ref) {
      return LiquidGlassNavigationNotifier();
    });

/// Controls the transparency of Flutter-drawn glass on non-Apple platforms.
/// Native iOS and macOS materials continue to follow the system appearance.
class FallbackGlassTransparencyNotifier extends StateNotifier<double> {
  static const String preferenceKey = 'fallback_glass_transparency';
  static const double defaultValue = 0.4;

  FallbackGlassTransparencyNotifier() : super(defaultValue) {
    _loadPreference();
  }

  bool _changedLocally = false;

  static double normalize(double value) => value.clamp(0.0, 1.0).toDouble();

  Future<void> _loadPreference() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted || _changedLocally) return;
      state = normalize(prefs.getDouble(preferenceKey) ?? defaultValue);
    } catch (error) {
      PreferencePersistence.logReadFailure(preferenceKey, error);
      if (!mounted || _changedLocally) return;
      state = defaultValue;
    }
  }

  void previewTransparency(double value) {
    _changedLocally = true;
    state = normalize(value);
  }

  Future<void> setTransparency(double value) async {
    previewTransparency(value);
    await PreferencePersistence.write(
      preferenceKey,
      (prefs) => prefs.setDouble(preferenceKey, state),
    );
  }

  Future<void> resetToDefault() => setTransparency(defaultValue);
}

final fallbackGlassTransparencyProvider =
    StateNotifierProvider<FallbackGlassTransparencyNotifier, double>((ref) {
      return FallbackGlassTransparencyNotifier();
    });

/// 字幕库匹配优先级
enum SubtitleLibraryPriority {
  /// 最优先 - 字幕库优先于文件树匹配
  highest('优先', 'highest'),

  /// 最后 - 字幕库在文件树匹配之后
  lowest('滞后', 'lowest');

  final String displayName;
  final String value;
  const SubtitleLibraryPriority(this.displayName, this.value);
}

/// 字幕库优先级设置
class SubtitleLibraryPriorityNotifier
    extends StateNotifier<SubtitleLibraryPriority> {
  static const String _preferenceKey = 'subtitle_library_priority';

  SubtitleLibraryPriorityNotifier() : super(SubtitleLibraryPriority.highest) {
    _loadPreference();
  }

  Future<void> _loadPreference() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedValue = prefs.getString(_preferenceKey);

      if (savedValue != null) {
        final priority = SubtitleLibraryPriority.values.firstWhere(
          (p) => p.value == savedValue,
          orElse: () => SubtitleLibraryPriority.highest,
        );
        state = priority;
      }
    } catch (error) {
      PreferencePersistence.logReadFailure(_preferenceKey, error);
      state = SubtitleLibraryPriority.highest;
    }
  }

  Future<void> updatePriority(SubtitleLibraryPriority priority) async {
    state = priority;
    await _savePreference();
  }

  Future<void> _savePreference() async {
    await PreferencePersistence.write(
      _preferenceKey,
      (prefs) => prefs.setString(_preferenceKey, state.value),
    );
  }
}

/// 字幕库优先级提供者
final subtitleLibraryPriorityProvider =
    StateNotifierProvider<
      SubtitleLibraryPriorityNotifier,
      SubtitleLibraryPriority
    >((ref) {
      return SubtitleLibraryPriorityNotifier();
    });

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
enum AudioFormat {
  mp3('MP3', 'mp3'),
  flac('FLAC', 'flac'),
  wav('WAV', 'wav'),
  opus('Opus', 'opus'),
  m4a('M4A', 'm4a'),
  aac('AAC', 'aac');

  final String displayName;
  final String extension;
  const AudioFormat(this.displayName, this.extension);
}

/// 翻译源
enum TranslationSource {
  google('Google 翻译', 'google'),
  youdao('Youdao 翻译', 'youdao'),
  microsoft('Microsoft 翻译', 'microsoft'),
  llm('LLM 翻译', 'llm');

  final String displayName;
  final String value;
  const TranslationSource(this.displayName, this.value);
}

/// 翻译目标语言
enum TranslationTargetLanguage {
  followApp('follow_app'),
  zhHans('zh_hans'),
  zhHant('zh_hant'),
  english('en'),
  japanese('ja'),
  russian('ru'),
  custom('custom');

  final String value;
  const TranslationTargetLanguage(this.value);

  static TranslationTargetLanguage fromValue(String? value) {
    return TranslationTargetLanguage.values.firstWhere(
      (language) => language.value == value,
      orElse: () => TranslationTargetLanguage.followApp,
    );
  }

  Locale resolveLocale(Locale appLocale) {
    return switch (this) {
      TranslationTargetLanguage.followApp => appLocale,
      TranslationTargetLanguage.zhHans => const Locale.fromSubtags(
        languageCode: 'zh',
        scriptCode: 'Hans',
      ),
      TranslationTargetLanguage.zhHant => const Locale.fromSubtags(
        languageCode: 'zh',
        scriptCode: 'Hant',
      ),
      TranslationTargetLanguage.english => const Locale('en'),
      TranslationTargetLanguage.japanese => const Locale('ja'),
      TranslationTargetLanguage.russian => const Locale('ru'),
      TranslationTargetLanguage.custom => appLocale,
    };
  }
}

class TranslationLanguagePreferences {
  final TranslationTargetLanguage targetLanguage;
  final String customTargetLanguage;

  const TranslationLanguagePreferences({
    this.targetLanguage = TranslationTargetLanguage.followApp,
    this.customTargetLanguage = '',
  });

  TranslationLanguagePreferences copyWith({
    TranslationTargetLanguage? targetLanguage,
    String? customTargetLanguage,
  }) {
    return TranslationLanguagePreferences(
      targetLanguage: targetLanguage ?? this.targetLanguage,
      customTargetLanguage: customTargetLanguage ?? this.customTargetLanguage,
    );
  }
}

class LLMSettings {
  static const int minConcurrency = 1;
  static const int maxConcurrency = 10;
  static const int defaultConcurrency = 3;

  final String apiUrl;
  final LLMApiProtocol apiProtocol;
  final String apiKey;
  final String model;
  final String prompt;
  final int concurrency;

  const LLMSettings({
    this.apiUrl = 'https://api.openai.com/v1',
    this.apiProtocol = LLMApiProtocol.chatCompletions,
    this.apiKey = '',
    this.model = 'gpt-3.5-turbo',
    this.prompt = '',
    this.concurrency = defaultConcurrency,
  });

  static int normalizeConcurrency(int? value) {
    final raw = value ?? defaultConcurrency;
    return raw.clamp(minConcurrency, maxConcurrency).toInt();
  }

  LLMSettings copyWith({
    String? apiUrl,
    LLMApiProtocol? apiProtocol,
    String? apiKey,
    String? model,
    String? prompt,
    int? concurrency,
  }) {
    return LLMSettings(
      apiUrl: apiUrl ?? this.apiUrl,
      apiProtocol: apiProtocol ?? this.apiProtocol,
      apiKey: apiKey ?? this.apiKey,
      model: model ?? this.model,
      prompt: prompt ?? this.prompt,
      concurrency: concurrency == null
          ? this.concurrency
          : normalizeConcurrency(concurrency),
    );
  }
}

class LLMSettingsNotifier extends StateNotifier<LLMSettings> {
  static const String _prefix = 'llm_settings_';
  static const String apiUrlPreferenceKey = '${_prefix}api_url';
  static const String apiProtocolPreferenceKey = '${_prefix}api_protocol';
  static const String apiKeyPreferenceKey = '${_prefix}api_key';
  static const String modelPreferenceKey = '${_prefix}model';
  static const String promptPreferenceKey = '${_prefix}prompt';
  static const String concurrencyPreferenceKey = '${_prefix}concurrency';

  bool _changedLocally = false;
  bool _settingsLoaded = false;

  bool get isLoaded => _settingsLoaded;

  LLMSettingsNotifier() : super(const LLMSettings()) {
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _settingsLoaded = true;
      if (!mounted || _changedLocally) return;
      final savedApiUrl = prefs.getString(apiUrlPreferenceKey) ?? state.apiUrl;
      final apiProtocol = LLMApiProtocol.fromPreference(
        prefs.getString(apiProtocolPreferenceKey),
        apiUrl: savedApiUrl,
      );
      state = LLMSettings(
        apiUrl: LLMApiProtocol.baseUrlFrom(savedApiUrl),
        apiProtocol: apiProtocol,
        apiKey: prefs.getString(apiKeyPreferenceKey) ?? state.apiKey,
        model: prefs.getString(modelPreferenceKey) ?? state.model,
        prompt: prefs.getString(promptPreferenceKey) ?? state.prompt,
        concurrency: LLMSettings.normalizeConcurrency(
          prefs.getInt(concurrencyPreferenceKey),
        ),
      );
    } catch (error) {
      PreferencePersistence.logReadFailure('llm_settings', error);
    } finally {
      _settingsLoaded = true;
    }
  }

  Future<void> updateSettings(LLMSettings settings) async {
    _changedLocally = true;
    final normalizedSettings = settings.copyWith(
      apiUrl: LLMApiProtocol.baseUrlFrom(settings.apiUrl),
      concurrency: LLMSettings.normalizeConcurrency(settings.concurrency),
    );
    state = normalizedSettings;
    await PreferencePersistence.writeAll('llm_settings', [
      (prefs) =>
          prefs.setString(apiUrlPreferenceKey, normalizedSettings.apiUrl),
      (prefs) => prefs.setString(
        apiProtocolPreferenceKey,
        normalizedSettings.apiProtocol.preferenceValue,
      ),
      (prefs) =>
          prefs.setString(apiKeyPreferenceKey, normalizedSettings.apiKey),
      (prefs) => prefs.setString(modelPreferenceKey, normalizedSettings.model),
      (prefs) =>
          prefs.setString(promptPreferenceKey, normalizedSettings.prompt),
      (prefs) => prefs.setInt(
        concurrencyPreferenceKey,
        normalizedSettings.concurrency,
      ),
    ]);
  }
}

final llmSettingsProvider =
    StateNotifierProvider<LLMSettingsNotifier, LLMSettings>((ref) {
      return LLMSettingsNotifier();
    });

/// 翻译源设置
class TranslationSourceNotifier extends StateNotifier<TranslationSource> {
  static const String _preferenceKey = 'translation_source';

  TranslationSourceNotifier() : super(TranslationSource.google) {
    _loadPreference();
  }

  Future<void> _loadPreference() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedValue = prefs.getString(_preferenceKey);

      if (savedValue != null) {
        final source = TranslationSource.values.firstWhere(
          (s) => s.value == savedValue,
          orElse: () => TranslationSource.google,
        );
        state = source;
      }
    } catch (error) {
      PreferencePersistence.logReadFailure(_preferenceKey, error);
      state = TranslationSource.google;
    }
  }

  Future<void> updateSource(TranslationSource source) async {
    state = source;
    await PreferencePersistence.write(
      _preferenceKey,
      (prefs) => prefs.setString(_preferenceKey, state.value),
    );
  }
}

final translationSourceProvider =
    StateNotifierProvider<TranslationSourceNotifier, TranslationSource>((ref) {
      return TranslationSourceNotifier();
    });

/// Controls whether translated lyrics are written to the subtitle library.
class AutoSaveTranslatedLyricsNotifier extends LyricTranslationPreference {
  static const String preferenceKey = 'auto_save_translated_lyrics';

  AutoSaveTranslatedLyricsNotifier() : super(key: preferenceKey, initial: true);
}

class LyricTranslationPreference extends StateNotifier<bool> {
  final String key;
  final bool initial;
  LyricTranslationPreference({required this.key, required this.initial})
    : super(initial) {
    _preferenceLoad = _loadPreference();
  }

  late final Future<void> _preferenceLoad;
  bool _changedLocally = false;

  Future<void> _loadPreference() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted || _changedLocally) return;
      state = prefs.getBool(key) ?? initial;
    } catch (error) {
      PreferencePersistence.logReadFailure(key, error);
      if (!mounted || _changedLocally) return;
      state = initial;
    }
  }

  Future<bool> resolvedEnabled() async {
    await _preferenceLoad;
    return state;
  }

  Future<void> setEnabled(bool enabled) async {
    _changedLocally = true;
    state = enabled;
    await PreferencePersistence.write(
      key,
      (prefs) => prefs.setBool(key, enabled),
    );
  }
}

final autoSaveTranslatedLyricsProvider =
    StateNotifierProvider<AutoSaveTranslatedLyricsNotifier, bool>((ref) {
      return AutoSaveTranslatedLyricsNotifier();
    });

final autoTranslateLyricsProvider =
    StateNotifierProvider<LyricTranslationPreference, bool>((ref) {
      return LyricTranslationPreference(
        key: 'auto_translate_lyrics',
        initial: false,
      );
    });

/// 翻译语言设置
class TranslationLanguagePreferencesNotifier
    extends StateNotifier<TranslationLanguagePreferences> {
  static const String keyTargetLanguage = 'translation_target_language';
  static const String keyCustomTargetLanguage =
      'translation_custom_target_language';

  TranslationLanguagePreferencesNotifier()
    : super(const TranslationLanguagePreferences()) {
    _loadPreferences();
  }

  Future<void> _loadPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final preferences = TranslationLanguagePreferences(
        targetLanguage: TranslationTargetLanguage.fromValue(
          prefs.getString(keyTargetLanguage),
        ),
        customTargetLanguage: prefs.getString(keyCustomTargetLanguage) ?? '',
      );
      if (!mounted) return;
      state = preferences;
    } catch (error) {
      PreferencePersistence.logReadFailure(
        '$keyTargetLanguage,$keyCustomTargetLanguage',
        error,
      );
      if (!mounted) return;
      state = const TranslationLanguagePreferences();
    }
  }

  Future<void> updateTargetLanguage(
    TranslationTargetLanguage targetLanguage,
  ) async {
    state = state.copyWith(targetLanguage: targetLanguage);
    await _savePreferences();
  }

  Future<void> updateCustomTargetLanguage(String languageName) async {
    state = state.copyWith(customTargetLanguage: languageName.trim());
    await _savePreferences();
  }

  Future<void> _savePreferences() async {
    await PreferencePersistence.writeAll('translation_language_preferences', [
      (prefs) => prefs.setString(keyTargetLanguage, state.targetLanguage.value),
      (prefs) =>
          prefs.setString(keyCustomTargetLanguage, state.customTargetLanguage),
    ]);
  }
}

final translationLanguagePreferencesProvider =
    StateNotifierProvider<
      TranslationLanguagePreferencesNotifier,
      TranslationLanguagePreferences
    >((ref) {
      return TranslationLanguagePreferencesNotifier();
    });

/// 音频格式优先级设置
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
      final prefs = await SharedPreferences.getInstance();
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
      final prefs = await SharedPreferences.getInstance();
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

/// 防社死设置
class PrivacyModeSettings {
  final bool enabled;
  final bool blurCover;
  final bool blurCoverInApp;
  final bool maskTitle;
  final String customTitle;

  const PrivacyModeSettings({
    this.enabled = false,
    this.blurCover = true,
    this.blurCoverInApp = false,
    this.maskTitle = false,
    this.customTitle = '正在播放音频',
  });

  PrivacyModeSettings copyWith({
    bool? enabled,
    bool? blurCover,
    bool? blurCoverInApp,
    bool? maskTitle,
    String? customTitle,
  }) {
    return PrivacyModeSettings(
      enabled: enabled ?? this.enabled,
      blurCover: blurCover ?? this.blurCover,
      blurCoverInApp: blurCoverInApp ?? this.blurCoverInApp,
      maskTitle: maskTitle ?? this.maskTitle,
      customTitle: customTitle ?? this.customTitle,
    );
  }
}

/// 防社死设置控制器
class PrivacyModeSettingsNotifier extends StateNotifier<PrivacyModeSettings> {
  static const String _enabledKey = 'privacy_mode_enabled';
  static const String _blurCoverKey = 'privacy_mode_blur_cover';
  static const String _blurCoverInAppKey = 'privacy_mode_blur_cover_in_app';
  static const String _maskTitleKey = 'privacy_mode_mask_title';
  static const String _customTitleKey = 'privacy_mode_custom_title';
  bool _changedLocally = false;

  PrivacyModeSettingsNotifier() : super(const PrivacyModeSettings()) {
    _loadPreferences();
  }

  Future<void> _loadPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted || _changedLocally) return;
      final blurCover = prefs.getBool(_blurCoverKey) ?? true;
      final blurCoverInApp = prefs.getBool(_blurCoverInAppKey) ?? false;

      state = PrivacyModeSettings(
        enabled: prefs.getBool(_enabledKey) ?? false,
        blurCover: blurCover,
        blurCoverInApp: blurCoverInApp,
        maskTitle: prefs.getBool(_maskTitleKey) ?? false,
        customTitle: prefs.getString(_customTitleKey) ?? '正在播放音频',
      );
    } catch (error) {
      PreferencePersistence.logReadFailure('privacy_mode', error);
      state = const PrivacyModeSettings();
    }
  }

  Future<void> setEnabled(bool enabled) async {
    _changedLocally = true;
    state = state.copyWith(enabled: enabled);
    await _savePreference(_enabledKey, enabled);
  }

  Future<void> setBlurCover(bool blur) async {
    _changedLocally = true;
    state = state.copyWith(blurCover: blur);
    await _savePreference(_blurCoverKey, blur);
  }

  Future<void> setBlurCoverInApp(bool blur) async {
    _changedLocally = true;
    state = state.copyWith(blurCoverInApp: blur);
    await _savePreference(_blurCoverInAppKey, blur);
  }

  Future<void> setMaskTitle(bool mask) async {
    _changedLocally = true;
    state = state.copyWith(maskTitle: mask);
    await _savePreference(_maskTitleKey, mask);
  }

  Future<void> setCustomTitle(String title) async {
    _changedLocally = true;
    state = state.copyWith(customTitle: title);
    await PreferencePersistence.write(
      _customTitleKey,
      (prefs) => prefs.setString(_customTitleKey, title),
    );
  }

  Future<void> resetToDefault() async {
    _changedLocally = true;
    state = const PrivacyModeSettings();
    await PreferencePersistence.writeAll('privacy_mode_reset', [
      (prefs) => prefs.setBool(_enabledKey, state.enabled),
      (prefs) => prefs.setBool(_blurCoverKey, state.blurCover),
      (prefs) => prefs.setBool(_blurCoverInAppKey, state.blurCoverInApp),
      (prefs) => prefs.setBool(_maskTitleKey, state.maskTitle),
      (prefs) => prefs.setString(_customTitleKey, state.customTitle),
    ]);
  }

  Future<void> _savePreference(String key, bool value) async {
    await PreferencePersistence.write(
      key,
      (prefs) => prefs.setBool(key, value),
    );
  }
}

/// 防社死设置提供者
final privacyModeSettingsProvider =
    StateNotifierProvider<PrivacyModeSettingsNotifier, PrivacyModeSettings>((
      ref,
    ) {
      return PrivacyModeSettingsNotifier();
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
      final prefs = await SharedPreferences.getInstance();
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
      final prefs = await SharedPreferences.getInstance();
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
      final prefs = await SharedPreferences.getInstance();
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
      final prefs = await SharedPreferences.getInstance();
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

/// 最大同时下载数设置（1–10，默认 5）
class MaxConcurrentDownloadsNotifier extends StateNotifier<int> {
  MaxConcurrentDownloadsNotifier()
    : super(DownloadService.defaultConcurrentDownloads) {
    _loadPreference();
  }

  bool _changedLocally = false;

  Future<void> _loadPreference() async {
    try {
      final prefs = await SharedPreferences.getInstance();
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
      final prefs = await SharedPreferences.getInstance();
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
      final prefs = await SharedPreferences.getInstance();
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

/// 屏蔽列表状态
class BlockedItemsState {
  final List<String> tags;
  final List<String> cvs;
  final List<String> circles;

  const BlockedItemsState({
    this.tags = const [],
    this.cvs = const [],
    this.circles = const [],
  });

  BlockedItemsState copyWith({
    List<String>? tags,
    List<String>? cvs,
    List<String>? circles,
  }) {
    return BlockedItemsState(
      tags: tags ?? this.tags,
      cvs: cvs ?? this.cvs,
      circles: circles ?? this.circles,
    );
  }
}

/// 屏蔽列表通知器
class BlockedItemsNotifier extends StateNotifier<BlockedItemsState> {
  static const String _tagsKey = 'blocked_tags';
  static const String _cvsKey = 'blocked_cvs';
  static const String _circlesKey = 'blocked_circles';

  BlockedItemsNotifier() : super(const BlockedItemsState()) {
    _loadPreferences();
  }

  Future<void> _loadPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final tags = prefs.getStringList(_tagsKey) ?? [];
      final cvs = prefs.getStringList(_cvsKey) ?? [];
      final circles = prefs.getStringList(_circlesKey) ?? [];
      state = BlockedItemsState(tags: tags, cvs: cvs, circles: circles);
    } catch (error) {
      PreferencePersistence.logReadFailure('blocked_items', error);
    }
  }

  Future<void> _savePreferences() async {
    await PreferencePersistence.writeAll('blocked_items', [
      (prefs) => prefs.setStringList(_tagsKey, state.tags),
      (prefs) => prefs.setStringList(_cvsKey, state.cvs),
      (prefs) => prefs.setStringList(_circlesKey, state.circles),
    ]);
  }

  Future<void> addTag(String tag) async {
    if (!state.tags.contains(tag)) {
      state = state.copyWith(tags: [...state.tags, tag]);
      await _savePreferences();
    }
  }

  Future<void> removeTag(String tag) async {
    state = state.copyWith(tags: state.tags.where((t) => t != tag).toList());
    await _savePreferences();
  }

  Future<void> addCv(String cv) async {
    if (!state.cvs.contains(cv)) {
      state = state.copyWith(cvs: [...state.cvs, cv]);
      await _savePreferences();
    }
  }

  Future<void> removeCv(String cv) async {
    state = state.copyWith(cvs: state.cvs.where((c) => c != cv).toList());
    await _savePreferences();
  }

  Future<void> addCircle(String circle) async {
    if (!state.circles.contains(circle)) {
      state = state.copyWith(circles: [...state.circles, circle]);
      await _savePreferences();
    }
  }

  Future<void> removeCircle(String circle) async {
    state = state.copyWith(
      circles: state.circles.where((c) => c != circle).toList(),
    );
    await _savePreferences();
  }
}

/// 屏蔽列表提供者
final blockedItemsProvider =
    StateNotifierProvider<BlockedItemsNotifier, BlockedItemsState>((ref) {
      return BlockedItemsNotifier();
    });
