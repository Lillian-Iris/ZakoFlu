import 'package:flutter/foundation.dart';

/// Central place for external project links.
///
/// [repositoryUrl] defaults to the public ZakoFlu repository and can be
/// overridden with `--dart-define=ZAKOFLU_REPO_URL=...`. Update checking is
/// disabled if a placeholder URL is supplied.
class AppLinks {
  AppLinks._();

  static const String repositoryUrl = String.fromEnvironment(
    'ZAKOFLU_REPO_URL',
    defaultValue: 'https://github.com/Lillian-Iris/ZakoFlu',
  );

  /// Upstream project this fork is based on (GPL-3.0).
  static const String upstreamRepositoryUrl =
      'https://github.com/pa-jesusf/KikoFlu';

  static const String upstreamAuthor = 'Meteor-Sage / pa-jesusf';

  static const String zakofluMaintainer = 'Lillian-Iris';

  static const String zakofluMaintainerUrl = 'https://github.com/Lillian-Iris';

  static const String kikoeruRepositoryUrl =
      'https://github.com/Number178/kikoeru-express';

  static const String asmrOneUrl = 'https://www.asmr.one';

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
