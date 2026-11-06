#!/bin/bash
# Builds "Mac Utils.app" (signed). ./build.sh install → also copies to ~/Applications and launches it.
set -euo pipefail
cd "$(dirname "$0")"
# Build outside the project: iCloud's file provider can block reads under ~/Desktop (.build/manifest.pif hung swift-build).
B="$HOME/Library/Caches/menubarai-build"
swift run --scratch-path "$B" -c debug MacUtils --selftest
"$B/debug/MacUtils" --files-selftest
swift build --scratch-path "$B" -c release
APP="Mac Utils.app"
rm -rf "Mac Utils.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$B/release/MacUtils" "$APP/Contents/MacOS/"
[ -f AppIcon.icns ] || swift icon.swift
cp AppIcon.icns "$APP/Contents/Resources/"
cp vendor/SwiftTerm-LICENSE.txt "$APP/Contents/Resources/"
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
  <key>CFBundleName</key><string>Mac Utils</string>
  <key>CFBundleDisplayName</key><string>Mac Utils</string>
  <key>CFBundleIdentifier</key><string>com.jameshou.macutils</string>
  <key>CFBundleExecutable</key><string>MacUtils</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Mac Utils shows your upcoming events.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Mac Utils changes per-app volume and output.</string>
  <key>NSAppleEventsUsageDescription</key><string>Mac Utils reads and controls your selected terminal sessions and media playback.</string>
  <key>NSLocationUsageDescription</key><string>Mac Utils shows the weather where you are.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>Mac Utils shows the weather where you are.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Mac Utils connects your Bluetooth devices.</string>
  <key>NSMicrophoneUsageDescription</key><string>Mac Utils listens while you hold Fn to dictate.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Mac Utils transcribes dictation on this Mac.</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
# Reuse a stable identity so macOS can recognize updates; macOS still controls permission grants.
SIGN_ID=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
if [ "${1:-}" = install ] && [ -z "$SIGN_ID" ]; then
  echo "Install requires an Apple Development signing identity so updates can retain macOS permission grants." >&2
  exit 1
fi
xattr -cr "$APP"  # iCloud Desktop adds xattrs that codesign rejects
codesign --force --sign "${SIGN_ID:--}" "$APP/Contents/Frameworks/MediaRemoteAdapter.framework"
# iCloud can re-add Finder info between steps; clear and retry once
for i in 1 2 3 4 5; do codesign --force --sign "${SIGN_ID:--}" "$APP" && break; [ $i = 5 ] && exit 1; sleep 1; xattr -cr "$APP"; done
codesign --verify --deep --strict "$APP"
echo "built $PWD/$APP"
if [ "${1:-}" = install ]; then
  pkill -x MacUtils || true
  pkill -x MenubarAI || true  # the app's old name; quit it so the two don't both run
  mkdir -p ~/Applications
  rm -rf ~/Applications/"Mac Utils.app" && cp -R "Mac Utils.app" ~/Applications/
  # re-register so Finder/Notification Center pick up icon changes
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f ~/Applications/"Mac Utils.app"
  open ~/Applications/"Mac Utils.app"
  echo "installed + launched ~/Applications/Mac Utils.app"
fi
