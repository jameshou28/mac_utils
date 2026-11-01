#!/bin/bash
# Builds MenubarAI.app (ad-hoc signed). ./build.sh install → also copies to ~/Applications and launches it.
set -euo pipefail
cd "$(dirname "$0")"
swift run -c debug MenubarAI --selftest
swift build -c release
APP=MenubarAI.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/MenubarAI "$APP/Contents/MacOS/"
[ -f AppIcon.icns ] || swift icon.swift
cp AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>MenubarAI</string>
  <key>CFBundleIdentifier</key><string>com.jameshou.menubarai</string>
  <key>CFBundleExecutable</key><string>MenubarAI</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
echo "built $PWD/$APP"
if [ "${1:-}" = install ]; then
  pkill -x MenubarAI || true
  mkdir -p ~/Applications
  rm -rf ~/Applications/$APP && cp -R "$APP" ~/Applications/
  # re-register so Finder/Notification Center pick up icon changes
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f ~/Applications/$APP
  open ~/Applications/$APP
  echo "installed + launched ~/Applications/$APP"
fi
