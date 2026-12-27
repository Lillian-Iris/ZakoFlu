import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../services/preference_persistence.dart';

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
      final prefs = await PreferencePersistence.prefs();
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
      final prefs = await PreferencePersistence.prefs();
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
