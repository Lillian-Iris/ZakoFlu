import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/update_service.dart';
import 'package:kikoeru_flutter/src/utils/app_links.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void setCurrentVersion(String version) {
    PackageInfo.setMockInitialValues(
      appName: 'ZakoFlu',
      packageName: 'com.zakoflu.app',
      version: version,
      buildNumber: '1',
      buildSignature: '',
    );
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'ZakoFlu',
      packageName: 'com.zakoflu.app',
      version: '3.8.2',
      buildNumber: '1',
      buildSignature: '',
    );
    AppLinks.repositoryUrlOverride = 'https://github.com/example/ZakoFlu';
  });

  tearDown(() {
    AppLinks.repositoryUrlOverride = null;
  });

  group('Release tag and version helpers', () {
    test('extracts versions from release tags', () {
      expect(UpdateService.extractVersionFromTag('v1.0.6'), '1.0.6');
      expect(UpdateService.extractVersionFromTag('1.0.6'), '1.0.6');
      expect(UpdateService.extractVersionFromTag('v1.0.6(1024)'), '1.0.6');
      expect(UpdateService.extractVersionFromTag('1.0.6(1024)'), '1.0.6');
      expect(UpdateService.extractVersionFromTag('v1.0.5(0721)'), '1.0.5');
      expect(UpdateService.extractVersionFromTag('  v2.0.0  '), '2.0.0');
    });

    test('compares dotted numeric versions', () {
      expect(UpdateService.compareVersions('1.0.5', '1.0.6'), -1);
      expect(UpdateService.compareVersions('1.0.5', '1.1.0'), -1);
      expect(UpdateService.compareVersions('1.0.5', '2.0.0'), -1);
      expect(UpdateService.compareVersions('1.0.6', '1.0.5'), 1);
      expect(UpdateService.compareVersions('1.1.0', '1.0.5'), 1);
      expect(UpdateService.compareVersions('2.0.0', '1.0.5'), 1);
      expect(UpdateService.compareVersions('1.0.5', '1.0.5'), 0);
      expect(UpdateService.compareVersions('1.0', '1.0.0'), 0);
      expect(UpdateService.compareVersions('1.0.0', '1.0.0.1'), -1);
    });
  });

  group('UpdateService cached result', () {
    Future<void> cacheRecentCheck(String version) async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('last_checked_version', version);
      await prefs.setInt(
        'last_check_time',
        DateTime.now().millisecondsSinceEpoch,
      );
    }

    test('does not report an update for an older cached version', () async {
      setCurrentVersion('3.8.3');
      await cacheRecentCheck('3.8.2');

      final info = await UpdateService().checkForUpdates();

      expect(info, isNull);
    });

    test('does not report an update for the same cached version', () async {
      await cacheRecentCheck('3.8.2');

      final info = await UpdateService().checkForUpdates();

      expect(info, isNull);
    });

    test('reports a newer cached version', () async {
      await cacheRecentCheck('3.8.3');

      final info = await UpdateService().checkForUpdates();

      expect(info, isNotNull);
      expect(info!.hasNewVersion, isTrue);
      expect(info.latestVersion, '3.8.3');
      expect(info.currentVersion, '3.8.2');
      expect(
        info.releaseUrl,
        'https://github.com/example/ZakoFlu/releases/latest',
      );
    });

    test('red dot follows the version comparison', () async {
      setCurrentVersion('3.8.2');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('last_checked_version', '3.8.3');

      expect(await UpdateService().shouldShowRedDot(), isTrue);

      await prefs.setString('last_notified_version', '3.8.3');
      expect(await UpdateService().shouldShowRedDot(), isFalse);

      setCurrentVersion('3.8.4');
      expect(await UpdateService().shouldShowRedDot(), isFalse);
    });
  });
}
