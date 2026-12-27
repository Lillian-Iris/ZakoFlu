import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../services/preference_persistence.dart';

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
      final prefs = await PreferencePersistence.prefs();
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
