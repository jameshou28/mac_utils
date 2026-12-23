#!/bin/bash
# Builds "Mac Utils.app" (signed). ./build.sh install → also copies to ~/Applications and launches it.
set -euo pipefail
cd "$(dirname "$0")"
# Build outside the project: iCloud's file provider can block reads under ~/Desktop (.build/manifest.pif hung swift-build).
B="$HOME/Library/Caches/menubarai-build"
# Version shown in the app and compared by the updater: VERSION=1.2.0 ./build.sh (release.sh sets it), else the latest tag.
VERSION="${VERSION:-$( (git describe --tags --abbrev=0 2>/dev/null || true) | sed 's/^v//')}"
VERSION="${VERSION:-0.0.0}"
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
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Mac Utils</string>
  <key>CFBundleDisplayName</key><string>Mac Utils</string>
  <key>CFBundleIdentifier</key><string>com.jameshou.macutils</string>
  <key>CFBundleExecutable</key><string>MacUtils</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Mac Utils shows your upcoming events.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Mac Utils changes per-app volume and output.</string>
  <key>NSAppleEventsUsageDescription</key><string>Mac Utils controls your terminal and what's playing.</string>
  <key>NSLocationUsageDescription</key><string>Mac Utils shows Wi-Fi network names and the weather where you are.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>Mac Utils shows Wi-Fi network names and the weather where you are.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Mac Utils connects your Bluetooth devices.</string>
  <key>NSMicrophoneUsageDescription</key><string>Mac Utils listens while you hold Fn to dictate.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Mac Utils transcribes dictation on this Mac.</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
# Reuse a stable identity so macOS can recognize updates (and the updater accepts them); Developer ID wins when installed,
# since that's what notarized releases ship with. Switching identity makes macOS ask for permissions again, once.
IDS=$(security find-identity -v -p codesigning)
SIGN_ID=$(awk '/Developer ID Application/ {print $2; exit}' <<<"$IDS")
SIGN_ID=${SIGN_ID:-$(awk '/Apple Development/ {print $2; exit}' <<<"$IDS")}
if [ "${1:-}" = install ] && [ -z "$SIGN_ID" ]; then
  echo "Install requires a Developer ID or Apple Development signing identity so updates can retain macOS permission grants." >&2
  exit 1
fi
# Hardened runtime (required for notarization) blocks these unless entitled.
cat > "$B/entitlements.plist" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.automation.apple-events</key><true/>
  <key>com.apple.security.device.audio-input</key><true/>
  <key>com.apple.security.personal-information.calendars</key><true/>
  <key>com.apple.security.personal-information.location</key><true/>
</dict></plist>
ENT
SIGN=(codesign --force --options runtime --sign "${SIGN_ID:--}")
[[ "$IDS" == *"Developer ID Application"* ]] && SIGN+=(--timestamp)  # notarization needs a secure timestamp
# Sign a copy outside iCloud: the Desktop's file provider keeps re-adding Finder info that codesign rejects.
rm -rf "$B/stage" && mkdir -p "$B/stage"
ditto --norsrc --noextattr "$APP" "$B/stage/$APP"
SIGNED="$B/stage/$APP"
xattr -cr "$SIGNED"
"${SIGN[@]}" "$SIGNED/Contents/Frameworks/MediaRemoteAdapter.framework"
"${SIGN[@]}" --entitlements "$B/entitlements.plist" "$SIGNED"
codesign --verify --deep --strict "$SIGNED"
echo "built $SIGNED"
if [ "${1:-}" = install ]; then
  pkill -x MacUtils || true
  pkill -x MenubarAI || true  # the app's old name; quit it so the two don't both run
  sleep 1  # let it exit, or open fails with -600
  mkdir -p ~/Applications
  rm -rf ~/Applications/"Mac Utils.app" && ditto "$SIGNED" ~/Applications/"Mac Utils.app"
  codesign --verify --deep --strict ~/Applications/"Mac Utils.app"
  # re-register so Finder/Notification Center pick up icon changes
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f ~/Applications/"Mac Utils.app"
  open ~/Applications/"Mac Utils.app"
  echo "installed + launched ~/Applications/Mac Utils.app"
fi
