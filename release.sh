#!/bin/bash
# Signed + notarized release build.
#
# One-time setup (stores an app-specific password in your keychain):
#   xcrun notarytool store-credentials MacFanControl --apple-id <you@example.com> --team-id <TEAMID>
#
#   SIGN_ID="Developer ID Application: …" ./release.sh
set -euo pipefail
cd "$(dirname "$0")"
: "${SIGN_ID:?set SIGN_ID to your Developer ID Application identity}"
PROFILE="${NOTARY_PROFILE:-MacFanControl}"
VERSION="${VERSION:-0.5.0}"

SIGN_ID="$SIGN_ID" VERSION="$VERSION" ./build.sh
ZIP="build/MacFanControl-$VERSION.zip"
ditto -c -k --keepParent build/MacFanControl.app "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
xcrun stapler staple build/MacFanControl.app
rm "$ZIP"
ditto -c -k --keepParent build/MacFanControl.app "$ZIP"
spctl --assess --type execute --verbose build/MacFanControl.app
echo "Release ready: $ZIP"
