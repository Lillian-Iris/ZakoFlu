import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:package_info_plus/package_info_plus.dart';

import '../utils/app_links.dart';
import '../services/preference_persistence.dart';
import 'log_service.dart';

/// Service to check for app updates from GitHub releases
class UpdateService {
  static const String _keyLastCheckedVersion = 'last_checked_version';
  static const String _keyLastNotifiedVersion = 'last_notified_version';
  static const String _keyLastCheckTime = 'last_check_time';

  final Dio _dio;

  UpdateService({Dio? dio}) : _dio = dio ?? Dio();

  /// Check for updates silently (no user feedback on failure)
  /// Returns update info if a new version is available, null otherwise
  Future<UpdateInfo?> checkForUpdates({bool force = false}) async {
    try {
      // Get current version
      final packageInfo = await PackageInfo.fromPlatform();
      final currentVersion = packageInfo.version;
      final currentBuild = int.tryParse(packageInfo.buildNumber);

      final githubApiUrl = AppLinks.latestReleaseApiUrl;
      if (githubApiUrl == null) {
        // Repository URL has not been configured for this build yet.
        return null;
      }

      // Check if we should skip the check (recently checked)
      if (!force) {
        final prefs = await PreferencePersistence.prefs();
        final lastCheckTime = prefs.getInt(_keyLastCheckTime) ?? 0;
        final now = DateTime.now().millisecondsSinceEpoch;
        // Skip if checked within last hour
        if (now - lastCheckTime < 3600000) {
          final lastCheckedVersion = prefs.getString(_keyLastCheckedVersion);
          if (lastCheckedVersion != null) {
            final cached = parseReleaseTag(lastCheckedVersion);
            if (compareVersionBuild(
                  currentVersion,
                  currentBuild,
                  cached.version,
                  cached.build,
                ) <
                0) {
              return UpdateInfo(
                latestVersion: cached.version,
                latestBuild: cached.build,
                currentVersion: currentVersion,
                currentBuild: currentBuild,
                releaseUrl: AppLinks.releasesUrl,
                hasNewVersion: true,
              );
            }
          }
          return null;
        }
      }

      // Make API request with timeout
      final response = await _dio.get(
        githubApiUrl,
        options: Options(
          headers: {'Accept': 'application/vnd.github.v3+json'},
          receiveTimeout: const Duration(seconds: 10),
          sendTimeout: const Duration(seconds: 10),
        ),
      );

      if (response.statusCode == 200) {
        final data = response.data;
        final tagName = data['tag_name'] as String? ?? '';

        final latest = parseReleaseTag(tagName);
        final latestVersion = latest.version;
        final latestBuild = latest.build;

        if (latestVersion.isEmpty) {
          return null;
        }

        // Save check time and version
        final prefs = await PreferencePersistence.prefs();
        await prefs.setString(
          _keyLastCheckedVersion,
          _cacheVersionLabel(latestVersion, latestBuild),
        );
        await prefs.setInt(
          _keyLastCheckTime,
          DateTime.now().millisecondsSinceEpoch,
        );

        // Compare versions
        final hasNewVersion =
            compareVersionBuild(
              currentVersion,
              currentBuild,
              latestVersion,
              latestBuild,
            ) <
            0;

        return UpdateInfo(
          latestVersion: latestVersion,
          latestBuild: latestBuild,
          currentVersion: currentVersion,
          currentBuild: currentBuild,
          releaseUrl: AppLinks.releasesUrl,
          hasNewVersion: hasNewVersion,
        );
      }
    } catch (e) {
      // No user notification, but keep a diagnostic trail.
      LogService.instance.warning('检查更新失败: $e', tag: 'Update');
    }
    return null;
  }

  /// Check if the red dot should be shown for the current latest version
  /// Returns true if a new version exists and hasn't been notified yet
  Future<bool> shouldShowRedDot() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      final lastCheckedVersion = prefs.getString(_keyLastCheckedVersion);
      final lastNotifiedVersion = prefs.getString(_keyLastNotifiedVersion);

      if (lastCheckedVersion == null || lastCheckedVersion.isEmpty) {
        return false;
      }

      // Get current version
      final packageInfo = await PackageInfo.fromPlatform();
      final currentVersion = packageInfo.version;
      final currentBuild = int.tryParse(packageInfo.buildNumber);
      final cached = parseReleaseTag(lastCheckedVersion);

      // Show red dot if there's a new version and it hasn't been notified
      return compareVersionBuild(
                currentVersion,
                currentBuild,
                cached.version,
                cached.build,
              ) <
              0 &&
          lastCheckedVersion != lastNotifiedVersion;
    } catch (e) {
      LogService.instance.warning('读取更新提示状态失败: $e', tag: 'Update');
      return false;
    }
  }

  /// Mark the current new version as notified (hide red dot)
  Future<void> markAsNotified() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      final lastCheckedVersion = prefs.getString(_keyLastCheckedVersion);
      if (lastCheckedVersion != null) {
        await prefs.setString(_keyLastNotifiedVersion, lastCheckedVersion);
      }
    } catch (e) {
      LogService.instance.warning('保存更新提示状态失败: $e', tag: 'Update');
    }
  }

  /// Parses a release tag into its version name and optional build number.
  ///
  /// Supported forms: 'v3.8.2(1003)', 'v3.8.2+1003', 'v3.8.2', '3.8.2'.
  @visibleForTesting
  static ({String version, int? build}) parseReleaseTag(String tagName) {
    var value = tagName.trim();
    if (value.startsWith('v')) value = value.substring(1);
    int? build;
    final parenthesized = RegExp(r'\((\d+)\)$').firstMatch(value);
    if (parenthesized != null) {
      build = int.parse(parenthesized.group(1)!);
      value = value.substring(0, parenthesized.start).trim();
    }
    final plus = RegExp(r'\+(\d+)$').firstMatch(value);
    if (plus != null) {
      build ??= int.parse(plus.group(1)!);
      value = value.substring(0, plus.start).trim();
    }
    return (version: value, build: build);
  }

  /// Extract a version from a release tag.
  ///
  /// Examples: 'v1.0.6' -> '1.0.6', 'v1.0.6(1024)' -> '1.0.6',
  /// '1.0.6' -> '1.0.6'.
  @visibleForTesting
  static String extractVersionFromTag(String tagName) =>
      parseReleaseTag(tagName).version;

  @visibleForTesting
  static int? extractBuildFromTag(String tagName) =>
      parseReleaseTag(tagName).build;

  /// Compares version names first, then build numbers when both are present.
  @visibleForTesting
  static int compareVersionBuild(
    String version1,
    int? build1,
    String version2,
    int? build2,
  ) {
    final versionComparison = compareVersions(version1, version2);
    if (versionComparison != 0) return versionComparison;
    if (build1 == null || build2 == null) return 0;
    return build1.compareTo(build2);
  }

  static String _cacheVersionLabel(String version, int? build) {
    return build == null ? version : '$version($build)';
  }

  /// Compare two version strings.
  /// Returns: -1 if v1 < v2, 0 if equal, 1 if v1 > v2.
  @visibleForTesting
  static int compareVersions(String v1, String v2) {
    final parts1 = v1.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final parts2 = v2.split('.').map((e) => int.tryParse(e) ?? 0).toList();

    final maxLength = parts1.length > parts2.length
        ? parts1.length
        : parts2.length;

    for (int i = 0; i < maxLength; i++) {
      final p1 = i < parts1.length ? parts1[i] : 0;
      final p2 = i < parts2.length ? parts2[i] : 0;

      if (p1 < p2) return -1;
      if (p1 > p2) return 1;
    }

    return 0;
  }

  /// Clear all update check data
  Future<void> clearUpdateData() async {
    try {
      final prefs = await PreferencePersistence.prefs();
      await prefs.remove(_keyLastCheckedVersion);
      await prefs.remove(_keyLastNotifiedVersion);
      await prefs.remove(_keyLastCheckTime);
    } catch (e) {
      LogService.instance.warning('清理更新检查记录失败: $e', tag: 'Update');
    }
  }
}

/// Information about available updates
class UpdateInfo {
  final String latestVersion;
  final int? latestBuild;
  final String currentVersion;
  final int? currentBuild;
  final String releaseUrl;
  final bool hasNewVersion;

  const UpdateInfo({
    required this.latestVersion,
    this.latestBuild,
    required this.currentVersion,
    this.currentBuild,
    required this.releaseUrl,
    required this.hasNewVersion,
  });

  String get latestLabel =>
      latestBuild == null ? latestVersion : '$latestVersion ($latestBuild)';

  String get currentLabel =>
      currentBuild == null ? currentVersion : '$currentVersion ($currentBuild)';

  @override
  String toString() {
    return 'UpdateInfo(latest: $latestLabel, current: $currentLabel, hasNew: $hasNewVersion)';
  }
}
