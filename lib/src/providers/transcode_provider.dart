import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/transcode_format.dart';
import '../services/storage_service.dart';
import '../services/transcode_task_manager.dart';

/// Persisted setting for automatic WAV transcoding after download.
class TranscodeAfterDownloadNotifier extends StateNotifier<TranscodeFormat> {
  TranscodeAfterDownloadNotifier()
      : super(
          TranscodeFormat.fromPreferenceValue(
            StorageService.getString(TranscodeFormat.preferenceKey),
          ),
        ) {
    _load();
  }

  bool _changedLocally = false;

  Future<void> _load() async {
    try {
      final prefs = await StorageService.getPrefs();
      if (_changedLocally) return;
      state = TranscodeFormat.fromPreferenceValue(
        prefs.getString(TranscodeFormat.preferenceKey),
      );
    } catch (_) {
      // Keep the default value when preferences are unavailable.
    }
  }

  Future<void> setFormat(TranscodeFormat format) async {
    _changedLocally = true;
    state = format;
    try {
      final prefs = await StorageService.getPrefs();
      await prefs.setString(TranscodeFormat.preferenceKey, format.value);
    } catch (_) {
      // Ignore preference write errors; the in-memory value still applies.
    }
  }
}

final transcodeAfterDownloadProvider =
    StateNotifierProvider<TranscodeAfterDownloadNotifier, TranscodeFormat>(
  (ref) => TranscodeAfterDownloadNotifier(),
);

/// Bumped after manual transcode operations so open offline views can refresh
/// their transcode badges without reloading from scratch.
final transcodeRevisionProvider = StateProvider<int>((ref) => 0);

/// Shared task manager used by the settings page; overridable in tests.
final transcodeTaskManagerProvider = Provider<TranscodeTaskManager>(
  (ref) => TranscodeTaskManager.instance,
);
