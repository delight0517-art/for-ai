/// Single product line for MemoSquare — prevents building the wrong repo or bundle.
///
/// **Data lives in the OS app container** tied to [iosBundleId]. Do not change that
/// ID without explicit migration; agents must not "simplify" to production bundle.
library;

/// Absolute or relative folder name of the only Flutter repo we ship from.
const String kCanonicalRepoFolderName = '22appmemosquare';

/// Human-facing iPhone home-screen name (Info.plist CFBundleDisplayName).
const String kCanonicalIosDisplayName = 'MemoSky';

/// iPhone / iPad Runner bundle — **do not change** without user-approved migration.
const String kCanonicalIosBundleId = 'com.rogan.memosquare.dfbeta12';

/// macOS Runner bundle (separate local container; same iCloud container in entitlements).
const String kCanonicalMacBundleId = 'com.rogan.memosquare';

/// Shared iCloud Documents container (see ios/Runner.entitlements).
const String kCanonicalICloudContainerId = 'iCloud.com.rogan.memosquare';

/// UI fingerprint: sticky-note board + "Double-click to open the memo window."
const String kCanonicalBoardUiMarker = 'sticky-board-v1';

/// Sibling folders under `note_app_memo/` that must **not** be built or installed by agents.
const List<String> kForbiddenSiblingRepoFolderNames = <String>[
  '18Note',
];

/// Production bundle on some older installs — installing over [kCanonicalIosBundleId]
/// does not merge on-device JSON; keep as separate icon or migrate via backup code.
const String kLegacyProductionIosBundleId = 'com.rogan.memosquare';

/// One-line summary for logs and Cursor.
String canonicalProductSummary() {
  return 'canonical=$kCanonicalRepoFolderName '
      'ios=$kCanonicalIosBundleId '
      'mac=$kCanonicalMacBundleId '
      'display=$kCanonicalIosDisplayName '
      'board=$kCanonicalBoardUiMarker';
}
