#!/bin/bash
# Compile et assemble "LLM Helper.app" (dans ./dist).
# Usage : ./build.sh [--install] [--zip]
set -euo pipefail
cd "$(dirname "$0")"

VERSION="$(tr -d '[:space:]' < VERSION)"

swift build -c release

APP="dist/LLM Helper.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/LLMHelper "$APP/Contents/MacOS/LLMHelper"
cp -R extension "$APP/Contents/Resources/extension"
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp assets/pricing-supplement.json "$APP/Contents/Resources/pricing-supplement.json"
cp assets/litellm-seed.json "$APP/Contents/Resources/litellm-seed.json"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>LLM Helper</string>
  <key>CFBundleDisplayName</key><string>LLM Helper</string>
  <key>CFBundleIdentifier</key><string>com.simon.llmhelper</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>LLMHelper</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
echo "✓ $APP (v${VERSION})"

for arg in "$@"; do
  if [[ "$arg" == "--zip" ]]; then
    rm -f dist/LLM-Helper.zip dist/LLM-Helper_Extension.zip dist/LLM-Helper-Extension.zip dist/LLM-Helper-Firefox.zip
    (cd dist && ditto -c -k --keepParent "LLM Helper.app" "LLM-Helper.zip")
    ditto -c -k --keepParent "extension" "dist/LLM-Helper_Extension.zip"
    rm -rf dist/.firefox-stage && mkdir -p dist/.firefox-stage
    cp extension/background.js extension/inject.js extension/relay.js dist/.firefox-stage/
    cp -R extension/icons dist/.firefox-stage/icons
    cp extension-firefox/manifest.json dist/.firefox-stage/manifest.json
    (cd dist/.firefox-stage && zip -rq ../LLM-Helper-Firefox.zip .)
    rm -rf dist/.firefox-stage
    echo "✓ dist/LLM-Helper.zip"
    echo "✓ dist/LLM-Helper_Extension.zip"
    echo "✓ dist/LLM-Helper-Firefox.zip"
  fi
  if [[ "$arg" == "--install" ]]; then
    pkill -x LLMHelper 2>/dev/null || true
    sleep 1
    rm -rf "/Applications/LLM Helper.app"
    cp -R "$APP" "/Applications/LLM Helper.app"
    open "/Applications/LLM Helper.app"
    echo "✓ Installé dans /Applications et lancé"
  fi
done
