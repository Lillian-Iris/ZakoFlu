import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/transcode_format.dart';
import '../services/storage_service.dart';
import '../services/transcode_task_manager.dart';
import '../services/preference_persistence.dart';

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
    } catch (error) {
      PreferencePersistence.logReadFailure(
        TranscodeFormat.preferenceKey,
        error,
      );
    }
  }

  Future<void> setFormat(TranscodeFormat format) async {
    _changedLocally = true;
    state = format;
    await PreferencePersistence.write(
      TranscodeFormat.preferenceKey,
      (prefs) => prefs.setString(TranscodeFormat.preferenceKey, format.value),
    );
  }
}

final transcodeAfterDownloadProvider =
    StateNotifierProvider<TranscodeAfterDownloadNotifier, TranscodeFormat>(
      (ref) => TranscodeAfterDownloadNotifier(),
    );

/// Bumped when a transcode succeeds so open offline views can refresh their
/// transcode badges without reloading the whole page.
final transcodeRevisionProvider = StateProvider<int>((ref) => 0);

/// Shared task manager used by the settings page; overridable in tests.
final transcodeTaskManagerProvider = Provider<TranscodeTaskManager>(
  (ref) => TranscodeTaskManager.instance,
);
