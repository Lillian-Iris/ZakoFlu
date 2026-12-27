import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../services/preference_persistence.dart';

/// Controls the optional liquid-glass treatment for the main navigation and
/// the mini player. Native Liquid Glass is unavailable on Android/Linux, so
/// it defaults to off while the fallback remains an explicit choice.
class LiquidGlassNavigationNotifier extends StateNotifier<bool> {
  static const String preferenceKey = 'liquid_glass_navigation_enabled';

  LiquidGlassNavigationNotifier() : super(defaultValue) {
    _loadPreference();
  }

  static bool defaultForCapabilities(Object? capabilities) {
    // Only Android and Linux are maintained; native Liquid Glass is Apple-only.
    return false;
  }

  static bool get defaultValue => defaultForCapabilities(null);

  bool _changedLocally = false;

  Future<void> _loadPreference() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      if (!mounted || _changedLocally) return;
      final savedValue = prefs.getBool(preferenceKey);
      if (savedValue != null) {
        state = savedValue;
        return;
      }

      if (!mounted || _changedLocally) return;
      state = defaultValue;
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
    await setEnabled(defaultValue);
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
      final prefs = await PreferencePersistence.prefs();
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
