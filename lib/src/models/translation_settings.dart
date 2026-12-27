import 'dart:ui';

import 'llm_api_protocol.dart';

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
  static const String keyTargetLanguage = 'translation_target_language';
  static const String keyCustomTargetLanguage =
      'translation_custom_target_language';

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
  static const String _prefix = 'llm_settings_';
  static const String apiUrlPreferenceKey = '${_prefix}api_url';
  static const String apiProtocolPreferenceKey = '${_prefix}api_protocol';
  static const String apiKeyPreferenceKey = '${_prefix}api_key';
  static const String modelPreferenceKey = '${_prefix}model';
  static const String promptPreferenceKey = '${_prefix}prompt';
  static const String concurrencyPreferenceKey = '${_prefix}concurrency';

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
