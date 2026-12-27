import 'package:flutter_riverpod/flutter_riverpod.dart';

export 'settings/appearance_settings.dart';
export 'settings/player_settings.dart';
export 'settings/privacy_settings.dart';
export 'settings/subtitle_settings.dart';
export 'settings/translation_settings.dart';

/// Triggers when Settings screen should refresh cache-related information.
final settingsCacheRefreshTriggerProvider = StateProvider<int>((ref) => 0);

/// Triggers when Subtitle Library screen should refresh (e.g., after path change).
final subtitleLibraryRefreshTriggerProvider = StateProvider<int>((ref) => 0);
