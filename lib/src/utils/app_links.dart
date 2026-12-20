import 'package:flutter/foundation.dart';

/// Central place for external project links.
///
/// Replace [repositoryUrl] with the real repository before publishing, or pass
/// `--dart-define=ZAKOFLU_REPO_URL=https://github.com/<owner>/ZakoFlu` at build
/// time. Update checking is disabled while the placeholder is still in place.
class AppLinks {
  AppLinks._();

  static const String repositoryUrl = String.fromEnvironment(
    'ZAKOFLU_REPO_URL',
    defaultValue: 'https://github.com/your-account/ZakoFlu',
  );

  /// Upstream project this fork is based on (GPL-3.0).
  static const String upstreamRepositoryUrl =
      'https://github.com/pa-jesusf/KikoFlu';

  static const String upstreamAuthor = 'Meteor-Sage / pa-jesusf';

  /// Test-only override for [repositoryUrl]; production builds use the
  /// compile-time value.
  @visibleForTesting
  static String? repositoryUrlOverride;

  static String get _effectiveRepositoryUrl =>
      repositoryUrlOverride ?? repositoryUrl;

  static bool get isRepositoryConfigured =>
      !_effectiveRepositoryUrl.contains('your-account');

  static String get releasesUrl => '$_effectiveRepositoryUrl/releases/latest';

  static String? get latestReleaseApiUrl {
    if (!isRepositoryConfigured) return null;
    final segments =
        Uri.tryParse(_effectiveRepositoryUrl)?.pathSegments ?? const [];
    if (segments.length < 2) return null;
    return 'https://api.github.com/repos/${segments[0]}/${segments[1]}'
        '/releases/latest';
  }
}
