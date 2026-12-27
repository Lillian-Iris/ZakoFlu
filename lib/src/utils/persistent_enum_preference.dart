import 'package:shared_preferences/shared_preferences.dart';

import 'preference_persistence.dart';

class PersistentEnumPreference<T extends Enum> {
  PersistentEnumPreference({
    required this.key,
    required List<T> values,
    required this.fallback,
  }) : _values = List.unmodifiable(values);

  final String key;
  final List<T> _values;
  final T fallback;

  bool _changedLocally = false;

  Future<T?> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_changedLocally) return null;

      final savedValue = prefs.getString(key);
      return _values.firstWhere(
        (value) => value.name == savedValue,
        orElse: () => fallback,
      );
    } catch (error) {
      PreferencePersistence.logReadFailure(key, error);
      return null;
    }
  }

  Future<void> save(T value) async {
    _changedLocally = true;
    await PreferencePersistence.write(
      key,
      (prefs) => prefs.setString(key, value.name),
    );
  }
}
