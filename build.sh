#!/bin/bash
# Builds ScreenshotTimer.app from src/ScreenshotTimer.swift
set -euo pipefail

cd "$(dirname "$0")"
APP="ScreenshotTimer.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>Screenshot Timer</string>
    <key>CFBundleDisplayName</key>       <string>Screenshot Timer</string>
    <key>CFBundleExecutable</key>        <string>ScreenshotTimer</string>
    <key>CFBundleIdentifier</key>        <string>local.screenshot-timer</string>
    <key>CFBundleVersion</key>           <string>1.0</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>LSMinimumSystemVersion</key>    <string>13.0</string>
    <key>NSHighResolutionCapable</key>   <true/>
    <key>LSUIElement</key>               <false/>
</dict>
</plist>
PLIST

echo "Compiling…"
swiftc -O -swift-version 5 -parse-as-library \
    -target arm64-apple-macos13.0 \
    -framework SwiftUI -framework AppKit \
    src/ScreenshotTimer.swift \
    -o "$APP/Contents/MacOS/ScreenshotTimer"

# Ad-hoc sign, but pin an explicit designated requirement that matches on the
# bundle identifier alone. The default ad-hoc requirement is the binary's
# cdhash, which changes on every rebuild -- macOS then treats each build as a
# brand new app and re-prompts for Screen Recording and Accessibility. Matching
# on the identifier keeps the granted permissions across rebuilds.
codesign --force --sign - \
    --identifier local.screenshot-timer \
    --requirements '=designated => identifier "local.screenshot-timer"' \
    "$APP"

echo "Designated requirement:"
codesign -d -r- "$APP" 2>&1 | tail -1

echo "Built $PWD/$APP"
