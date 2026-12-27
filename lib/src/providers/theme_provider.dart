import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/theme_settings.dart';
import '../services/preference_persistence.dart';

export '../models/theme_settings.dart';

// 主题设置控制器
class ThemeSettingsNotifier extends StateNotifier<ThemeSettings> {
  static const String _themeModeKey = 'theme_mode';
  static const String _colorSchemeTypeKey = 'color_scheme_type';
  bool _changedLocally = false;

  ThemeSettingsNotifier() : super(const ThemeSettings()) {
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    final prefs = await PreferencePersistence.prefs();

    final themeModeIndex = prefs.getInt(_themeModeKey) ?? 0;
    final colorSchemeTypeIndex = prefs.getInt(_colorSchemeTypeKey) ?? 0;
    if (!mounted || _changedLocally) return;

    state = ThemeSettings(
      themeMode: AppThemeMode.values[themeModeIndex],
      colorSchemeType: ColorSchemeType.values[colorSchemeTypeIndex],
    );
  }

  Future<void> setThemeMode(AppThemeMode mode) async {
    _changedLocally = true;
    state = state.copyWith(themeMode: mode);
    final prefs = await PreferencePersistence.prefs();
    await prefs.setInt(_themeModeKey, mode.index);
  }

  Future<void> setColorSchemeType(ColorSchemeType type) async {
    _changedLocally = true;
    state = state.copyWith(colorSchemeType: type);
    final prefs = await PreferencePersistence.prefs();
    await prefs.setInt(_colorSchemeTypeKey, type.index);
  }

  Future<void> resetToDefault() async {
    _changedLocally = true;
    state = const ThemeSettings();
    final prefs = await PreferencePersistence.prefs();
    await prefs.setInt(_themeModeKey, AppThemeMode.system.index);
    await prefs.setInt(_colorSchemeTypeKey, ColorSchemeType.oceanBlue.index);
  }
}

// 主题设置提供者
final themeSettingsProvider =
    StateNotifierProvider<ThemeSettingsNotifier, ThemeSettings>((ref) {
      return ThemeSettingsNotifier();
    });
