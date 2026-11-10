#!/bin/bash
# End-to-end updater check, offline: builds 0.0.1 and 0.0.2 (signed), serves a fake GitHub "latest release" for 0.0.2,
# runs the 0.0.1 app's --update-selftest against a copy, and expects the copy to become 0.0.2. Then an ad-hoc signed
# 0.0.3 must be refused. Doesn't touch ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."
B="$HOME/Library/Caches/menubarai-build"; T="$(mktemp -d)"; PORT=8765
trap 'kill $SERVER 2>/dev/null || true; rm -rf "$T"' EXIT
VERSION=0.0.1 ./build.sh >/dev/null && ditto "$B/stage/Mac Utils.app" "$T/old.app"
VERSION=0.0.2 ./build.sh >/dev/null && ditto -c -k --keepParent "$B/stage/Mac Utils.app" "$T/good.zip"
ditto "$B/stage/Mac Utils.app" "$T/bad/Mac Utils.app"
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString 0.0.3" "$T/bad/Mac Utils.app/Contents/Info.plist"
codesign --force --deep --sign - "$T/bad/Mac Utils.app" 2>/dev/null
ditto -c -k --keepParent "$T/bad/Mac Utils.app" "$T/bad.zip"
for n in good bad; do v=$([ $n = good ] && echo 0.0.2 || echo 0.0.3)
  echo "{\"tag_name\":\"v$v\",\"body\":\"test\",\"assets\":[{\"name\":\"Mac-Utils.zip\",\"size\":1,\"browser_download_url\":\"http://127.0.0.1:$PORT/$n.zip\"}]}" > "$T/$n.json"
done
(cd "$T" && exec python3 -m http.server $PORT --bind 127.0.0.1 >/dev/null 2>&1) & SERVER=$!
sleep 1
ditto "$T/old.app" "$T/target.app"
MACUTILS_UPDATE_URL="http://127.0.0.1:$PORT/good.json" MACUTILS_UPDATE_TARGET="$T/target.app" "$T/old.app/Contents/MacOS/MacUtils" --update-selftest
sleep 2  # the swap runs after the test process exits
GOT=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$T/target.app/Contents/Info.plist")
[ "$GOT" = 0.0.2 ] || { echo "FAIL: target is $GOT, expected 0.0.2" >&2; exit 1; }
codesign --verify --deep --strict "$T/target.app"
[ ! -e "$T/target.app.old" ] || { echo "FAIL: backup left behind" >&2; exit 1; }
ditto "$T/old.app" "$T/target.app.2"
MACUTILS_UPDATE_URL="http://127.0.0.1:$PORT/bad.json" MACUTILS_UPDATE_TARGET="$T/target.app.2" MACUTILS_UPDATE_EXPECT=refuse "$T/old.app/Contents/MacOS/MacUtils" --update-selftest
echo "update e2e ok: 0.0.1 → 0.0.2 swapped in, ad-hoc 0.0.3 refused"
