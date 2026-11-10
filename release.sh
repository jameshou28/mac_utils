#!/bin/bash
# Publishes a GitHub release that installed copies offer as an update: ./release.sh 1.2.0 ["notes"]
# Builds locally so it's signed with your identity (the updater only accepts builds signed like the running app).
set -euo pipefail
cd "$(dirname "$0")"
V="${1:?usage: ./release.sh <version, e.g. 1.2.0> [notes]}"; V="${V#v}"
[[ "$V" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "version must look like 1.2.0" >&2; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "commit or stash your changes first" >&2; exit 1; }
git fetch -q origin main
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "release from main, in sync with origin" >&2; exit 1; }
security find-identity -v -p codesigning | grep -q "Apple Development" || { echo "no Apple Development signing identity" >&2; exit 1; }
B="$HOME/Library/Caches/menubarai-build"
VERSION="$V" ./build.sh
ZIP="$B/Mac-Utils-$V.zip"
rm -f "$ZIP" && ditto -c -k --keepParent "$B/stage/Mac Utils.app" "$ZIP"
NOTES=(--generate-notes); [ -n "${2:-}" ] && NOTES=(--notes "$2")
gh release create "v$V" "$ZIP" --target "$(git rev-parse HEAD)" --title "Mac Utils $V" "${NOTES[@]}"
