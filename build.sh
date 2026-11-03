#!/bin/bash
# Builds MenubarAI.app (ad-hoc signed). ./build.sh install → also copies to ~/Applications and launches it.
set -euo pipefail
cd "$(dirname "$0")"
# Build outside the project: iCloud's file provider can block reads under ~/Desktop (.build/manifest.pif hung swift-build).
B="$HOME/Library/Caches/menubarai-build"
swift run --scratch-path "$B" -c debug MenubarAI --selftest
swift build --scratch-path "$B" -c release
APP=MenubarAI.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$B/release/MenubarAI" "$APP/Contents/MacOS/"
[ -f AppIcon.icns ] || swift icon.swift
cp AppIcon.icns "$APP/Contents/Resources/"
# Now Playing helper for the widget (vendor/mediaremote-adapter, BSD-3-Clause); built once, then bundled
if [ ! -d "$B/mra"/MediaRemoteAdapter.framework ]; then
  cmake -S vendor/mediaremote-adapter -B "$B/mra" -DCMAKE_BUILD_TYPE=Release >/dev/null && cmake --build "$B/mra" >/dev/null
fi
mkdir -p "$APP/Contents/Frameworks"
cp -R "$B/mra"/MediaRemoteAdapter.framework "$APP/Contents/Frameworks/"
cp vendor/mediaremote-adapter/bin/mediaremote-adapter.pl "$APP/Contents/Resources/"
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
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>MenubarAI shows your upcoming events in the Calendar widget.</string>
  <key>NSAudioCaptureUsageDescription</key><string>MenubarAI taps an app's audio to change its volume or send it to another output in the volume mixer.</string>
  <key>NSAppleEventsUsageDescription</key><string>MenubarAI shows what's playing in Spotify or Music and controls playback.</string>
  <key>NSLocationUsageDescription</key><string>MenubarAI shows the weather where you are.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>MenubarAI shows the weather where you are.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>MenubarAI connects and disconnects your Bluetooth devices from the menu bar.</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
# A stable signing identity keeps macOS permissions (Documents for the Notepad, Accessibility) across rebuilds; ad-hoc changes every build.
SIGN_ID=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')
xattr -cr "$APP"  # iCloud Desktop adds xattrs that codesign rejects
codesign --force --sign "${SIGN_ID:--}" "$APP/Contents/Frameworks/MediaRemoteAdapter.framework"
# iCloud can re-add Finder info between steps; clear and retry once
for i in 1 2 3 4 5; do codesign --force --sign "${SIGN_ID:--}" "$APP" && break; [ $i = 5 ] && exit 1; sleep 1; xattr -cr "$APP"; done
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
