import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../models/llm_api_protocol.dart';
import '../../models/translation_settings.dart';

export '../../models/translation_settings.dart';
import '../../services/preference_persistence.dart';

class LLMSettingsNotifier extends StateNotifier<LLMSettings> {
  static const String apiUrlPreferenceKey = LLMSettings.apiUrlPreferenceKey;
  static const String apiProtocolPreferenceKey =
      LLMSettings.apiProtocolPreferenceKey;
  static const String apiKeyPreferenceKey = LLMSettings.apiKeyPreferenceKey;
  static const String modelPreferenceKey = LLMSettings.modelPreferenceKey;
  static const String promptPreferenceKey = LLMSettings.promptPreferenceKey;
  static const String concurrencyPreferenceKey =
      LLMSettings.concurrencyPreferenceKey;

  bool _changedLocally = false;
  bool _settingsLoaded = false;

  bool get isLoaded => _settingsLoaded;

  LLMSettingsNotifier() : super(const LLMSettings()) {
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    try {
      final prefs = await PreferencePersistence.prefs();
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
      final prefs = await PreferencePersistence.prefs();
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
      final prefs = await PreferencePersistence.prefs();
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
  static const String keyTargetLanguage =
      TranslationLanguagePreferences.keyTargetLanguage;
  static const String keyCustomTargetLanguage =
      TranslationLanguagePreferences.keyCustomTargetLanguage;

  TranslationLanguagePreferencesNotifier()
    : super(const TranslationLanguagePreferences()) {
    _loadPreferences();
  }

  Future<void> _loadPreferences() async {
    try {
      final prefs = await PreferencePersistence.prefs();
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
