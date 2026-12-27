import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/log_service.dart';
import 'package:kikoeru_flutter/src/services/preference_persistence.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RejectWrite extends InMemorySharedPreferencesStore {
  _RejectWrite() : super.withData({});

  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      false;
}

class _ThrowingWrite extends InMemorySharedPreferencesStore {
  _ThrowingWrite() : super.withData({});

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    throw StateError('preferences unavailable');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final originalStore = SharedPreferencesStorePlatform.instance;

  setUp(() {
    SharedPreferences.resetStatic();
    LogService.instance.clear();
  });

  tearDown(() {
    SharedPreferencesStorePlatform.instance = originalStore;
    SharedPreferences.resetStatic();
  });

  test('logs a warning when a preference write returns false', () async {
    SharedPreferencesStorePlatform.instance = _RejectWrite();

    final saved = await PreferencePersistence.write(
      'test_bool',
      (prefs) => prefs.setBool('test_bool', true),
    );

    expect(saved, isFalse);
    expect(
      LogService.instance.logs.any(
        (entry) =>
            entry.tag == 'Settings' &&
            entry.message.contains('保存设置失败: test_bool'),
      ),
      isTrue,
    );
  });

  test('logs a warning when the preference store throws', () async {
    SharedPreferencesStorePlatform.instance = _ThrowingWrite();

    final saved = await PreferencePersistence.write(
      'test_bool',
      (prefs) => prefs.setBool('test_bool', true),
    );

    expect(saved, isFalse);
    expect(
      LogService.instance.logs.any(
        (entry) =>
            entry.tag == 'Settings' &&
            entry.message.contains('保存设置失败: test_bool'),
      ),
      isTrue,
    );
  });

  test('writeAll reports a failure when any write fails', () async {
    SharedPreferencesStorePlatform.instance = _RejectWrite();

    final saved = await PreferencePersistence.writeAll('batch', [
      (prefs) => prefs.setBool('one', true),
      (prefs) => prefs.setString('two', 'value'),
    ]);

    expect(saved, isFalse);
    expect(
      LogService.instance.logs.any(
        (entry) =>
            entry.tag == 'Settings' && entry.message.contains('保存设置失败: batch'),
      ),
      isTrue,
    );
  });

  test('a successful write does not log a failure', () async {
    SharedPreferencesStorePlatform.instance =
        InMemorySharedPreferencesStore.empty();

    final saved = await PreferencePersistence.write(
      'test_bool',
      (prefs) => prefs.setBool('test_bool', true),
    );

    expect(saved, isTrue);
    expect(LogService.instance.logs, isEmpty);
  });
}
