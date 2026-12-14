import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../config/app_release_label.dart';
import '../config/canonical_product_identity.dart';

/// Single source of truth for the human-facing app name and version/build
/// strings. Seeded from [PackageInfo] as early as possible in [main], then
/// again when the home page finishes deferred bootstrap (idempotent).
///
/// Used for on-screen fingerprints, [EventLog] lines, and [MemoSafetyNet]
/// recovery logs so support / AI can match screenshots to binaries.
class AppBuildIdentity {
  AppBuildIdentity._();

  static final AppBuildIdentity instance = AppBuildIdentity._();

  /// Bumps whenever [seed] runs so UI overlays can rebuild.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  String appName = 'MemoSquare';
  String packageName = '';
  String version = '';
  String buildNumber = '';

  bool get isSeeded =>
      version.isNotEmpty && buildNumber.isNotEmpty;

  /// Bracketed tag for plain-text logs (event log, safety net, FlutterError).
  String get logTag {
    if (!isSeeded) {
      return '[$appName pre-version]';
    }
    return '[$appName $releaseLabel v$version+$buildNumber]';
  }

  /// YYMMDD-style train label (see [kAppReleaseLabel]).
  String get releaseLabel => kAppReleaseLabel;

  /// `v1.2.0+109` — semver and integer build together.
  String get semverBuildLine {
    if (!isSeeded) {
      return '…';
    }
    return 'v$version+$buildNumber';
  }

  /// Primary on-screen line: release train first so narrow iPhones do not
  /// ellipsize down to only the build integer.
  String get compactUiLabel {
    if (!isSeeded) {
      return '$releaseLabel · …';
    }
    return '$releaseLabel · $semverBuildLine';
  }

  /// One-line paste target for support / Logos (tap copy on [BuildIdentityChip]).
  String get copyableFingerprint {
    final pkg = packageName.isEmpty ? 'unknown' : packageName;
    if (!isSeeded) {
      return '$appName release=$releaseLabel package=$pkg (pre-version)';
    }
    return '$appName release=$releaseLabel version=$version build=$buildNumber '
        'semver=$semverBuildLine package=$pkg '
        'canonicalIos=$kCanonicalIosBundleId '
        'board=$kCanonicalBoardUiMarker';
  }

  /// Desktop AppBar second line (extra context kept from earlier copy).
  String longStatusLine(String suffix) {
    if (!isSeeded) {
      return '$releaseLabel — $suffix';
    }
    return '$releaseLabel · $semverBuildLine — $suffix';
  }

  void seed(PackageInfo p) {
    final nextName = p.appName.trim().isEmpty ? 'MemoSquare' : p.appName.trim();
    final changed =
        nextName != appName ||
        p.packageName != packageName ||
        p.version != version ||
        p.buildNumber != buildNumber;
    appName = nextName;
    packageName = p.packageName;
    version = p.version;
    buildNumber = p.buildNumber;
    if (changed) {
      revision.value = revision.value + 1;
    }
  }
}
