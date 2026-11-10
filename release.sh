#!/bin/bash
# Publishes a GitHub release that installed copies offer as an update: ./release.sh 1.2.0 ["notes"]
# Builds locally, signed with your Developer ID (the updater only accepts builds signed like the running app), notarized + stapled
# so a first download opens without Gatekeeper warnings. One-time setup, see README "Releasing".
set -euo pipefail
cd "$(dirname "$0")"
V="${1:?usage: ./release.sh <version, e.g. 1.2.0> [notes]}"; V="${V#v}"
[[ "$V" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "version must look like 1.2.0" >&2; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "commit or stash your changes first" >&2; exit 1; }
git fetch -q origin main
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "release from main, in sync with origin" >&2; exit 1; }
security find-identity -v -p codesigning | grep -q "Developer ID Application" || { echo "no Developer ID Application certificate in the keychain" >&2; exit 1; }
xcrun notarytool history --keychain-profile mac-utils >/dev/null || { echo "store notary credentials first: xcrun notarytool store-credentials mac-utils" >&2; exit 1; }
B="$HOME/Library/Caches/menubarai-build"
VERSION="$V" ./build.sh
ZIP="$B/Mac-Utils-$V.zip"
APP="$B/stage/Mac Utils.app"
rm -f "$ZIP" && ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile mac-utils --wait | tee /dev/stderr | grep "status: Accepted" >/dev/null  # not -q: an early exit would SIGPIPE tee
xcrun stapler staple "$APP"
spctl -a -t exec -vv "$APP" 2>&1 | grep -q "Notarized Developer ID" || { echo "Gatekeeper doesn't accept the build" >&2; exit 1; }
rm -f "$ZIP" && ditto -c -k --keepParent "$APP" "$ZIP"  # re-zip with the stapled ticket
NOTES=(--generate-notes); [ -n "${2:-}" ] && NOTES=(--notes "$2")
gh release create "v$V" "$ZIP" --target "$(git rev-parse HEAD)" --title "Mac Utils $V" "${NOTES[@]}"
