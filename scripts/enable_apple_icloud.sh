#!/usr/bin/env bash
# Adds iCloud capability to the Mac Runner target entitlements files and opens
# the Xcode project so the user can finish enabling the capability + set a
# development team. iOS already has iCloud entitlements in Runner.entitlements.
#
# After this script:
#   1) In Xcode, open Runner → Signing & Capabilities.
#   2) Sign in with Apple ID under "Team" (a free Apple ID is fine for local dev).
#   3) Confirm the "iCloud" capability shows the same container ID.
#   4) Re-run scripts/run_memosquare_mac_latest.sh — Mac will now sync via iCloud.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONTAINER_ID="iCloud.com.rogan.memosquare"

# When the developer signs in to Xcode with their paid Apple Developer Apple
# ID, restore the iOS entitlements from the .icloud backup so iCloud sync is
# re-enabled. (The non-iCloud version lives in Runner.entitlements during the
# offline period so we can keep building + installing on the iPhone.)
ICLOUD_BACKUP="ios/Runner/Runner.icloud.entitlements"
LIVE_IOS_ENT="ios/Runner/Runner.entitlements"
if [[ -f "$ICLOUD_BACKUP" ]]; then
  cp "$ICLOUD_BACKUP" "$LIVE_IOS_ENT"
  echo "iOS Runner.entitlements restored to the iCloud-enabled version."
fi
DEV_TEAM_ID="${MEMO_SQUARE_DEV_TEAM_ID:-V3J8MR637G}"

# Inject DEVELOPMENT_TEAM into every Mac Runner build configuration that has
# CODE_SIGN_STYLE = Automatic but no team set yet. Without this the macOS
# build fails with "Signing for 'Runner' requires a development team" as
# soon as entitlements like iCloud are present.
PBX="macos/Runner.xcodeproj/project.pbxproj"
if [[ -f "$PBX" ]] && ! grep -q "DEVELOPMENT_TEAM = ${DEV_TEAM_ID};" "$PBX"; then
  /usr/bin/sed -i '' -E "s|(CODE_SIGN_STYLE = Automatic;)\$|\1\\
\t\t\t\tDEVELOPMENT_TEAM = ${DEV_TEAM_ID};|g" "$PBX"
  echo "Patched Mac Runner DEVELOPMENT_TEAM = ${DEV_TEAM_ID}"
fi

write_entitlements() {
  local file="$1"
  shift
  local extra_keys="$*"
  cat >"$file" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<true/>
${extra_keys}
	<key>com.apple.security.network.client</key>
	<true/>
	<key>com.apple.developer.icloud-container-identifiers</key>
	<array>
		<string>${CONTAINER_ID}</string>
	</array>
	<key>com.apple.developer.icloud-services</key>
	<array>
		<string>CloudDocuments</string>
	</array>
	<key>com.apple.developer.ubiquity-container-identifiers</key>
	<array>
		<string>${CONTAINER_ID}</string>
	</array>
</dict>
</plist>
PLIST
}

write_entitlements "macos/Runner/DebugProfile.entitlements" '
	<key>com.apple.security.cs.allow-jit</key>
	<true/>
	<key>com.apple.security.network.server</key>
	<true/>'

write_entitlements "macos/Runner/Release.entitlements" ""

echo "Updated Mac entitlements with iCloud capability."
echo
echo "Next: opening Xcode. In the workspace:"
echo "  Runner target → Signing & Capabilities tab"
echo "  Set Team (Apple ID), then confirm 'iCloud > iCloud Documents' is checked"
echo "  Container ID should be: ${CONTAINER_ID}"
echo
echo "After Xcode confirms signing is valid, close Xcode and re-run:"
echo "  bash scripts/run_memosquare_mac_latest.sh"
echo

if command -v open >/dev/null 2>&1; then
  open "macos/Runner.xcodeproj"
fi
