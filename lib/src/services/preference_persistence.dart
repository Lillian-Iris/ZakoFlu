import 'package:shared_preferences/shared_preferences.dart';

import 'log_service.dart';

/// SharedPreferences writes that leave a trace when persistence fails.
///
/// Individual notifiers previously ignored both `false` results and exceptions
/// from SharedPreferences, so the UI could show a value that was never saved.
class PreferencePersistence {
  PreferencePersistence._();

  static final LogService _log = LogService.instance;

  /// Single read entry point for preferences. New code should use this (or
  /// [read]) instead of calling SharedPreferences.getInstance() directly.
  static Future<SharedPreferences> prefs() => SharedPreferences.getInstance();

  static Future<bool> write(
    String label,
    Future<bool> Function(SharedPreferences prefs) write,
  ) async {
    try {
      final prefs = await PreferencePersistence.prefs();
      final saved = await write(prefs);
      if (!saved) {
        _log.warning('保存设置失败: $label', tag: 'Settings');
      }
      return saved;
    } catch (error) {
      _log.warning('保存设置失败: $label: $error', tag: 'Settings');
      return false;
    }
  }

  static Future<bool> writeAll(
    String label,
    Iterable<Future<bool> Function(SharedPreferences prefs)> writes,
  ) async {
    try {
      final prefs = await PreferencePersistence.prefs();
      var saved = true;
      for (final write in writes) {
        if (!await write(prefs)) saved = false;
      }
      if (!saved) {
        _log.warning('保存设置失败: $label', tag: 'Settings');
      }
      return saved;
    } catch (error) {
      _log.warning('保存设置失败: $label: $error', tag: 'Settings');
      return false;
    }
  }

  static void logReadFailure(String label, Object error) {
    _log.warning('读取设置失败: $label: $error', tag: 'Settings');
  }
}
