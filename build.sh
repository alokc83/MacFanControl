#!/bin/bash
# Builds MacFanControl.app: Rust agent (macfan library) + SwiftUI front end.
#
#   ./build.sh                  ad-hoc signed build for local use
#   SIGN_ID="Developer ID Application: …" ./build.sh
#                               hardened-runtime build ready for notarization
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${VERSION:-0.5.0}"
BUILD="${BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
SIGN_ID="${SIGN_ID:--}"
BUNDLE_ID="${BUNDLE_ID:-com.mtaden.MacFanControl}"
APP=build/MacFanControl.app

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

(cd agent && cargo build --release --locked)
cp agent/target/release/macfan-agent "$APP/Contents/MacOS/"

swiftc -O -parse-as-library -target arm64-apple-macos14.0 \
  -framework SwiftUI -framework Charts -framework ServiceManagement \
  Sources/*.swift -o "$APP/Contents/MacOS/MacFanControl"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>MacFanControl</string>
  <key>CFBundleDisplayName</key><string>MacFanControl</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleExecutable</key><string>MacFanControl</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHumanReadableCopyright</key><string>MIT License. Built on macfan by Ramin Sharifi.</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
cp AppIcon.icns "$APP/Contents/Resources/"

if [ "$SIGN_ID" = "-" ]; then
  codesign --force --sign - "$APP/Contents/MacOS/macfan-agent"
  codesign --force --sign - "$APP"
else
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP/Contents/MacOS/macfan-agent"
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
fi
codesign --verify --strict --verbose=1 "$APP"
echo "Built $APP ($VERSION build $BUILD)"
