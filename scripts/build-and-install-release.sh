#!/bin/sh
# Build Release (-O Whole-Module Optimization + Rust libxfinder_core.a + Dead-Code Stripping)
# -> sign with stable "XFinder Dev" identity -> install to /Applications/XFinder.app.
#
# Unlike Debug builds, Release omits XFinder.debug.dylib, strips dead code, enables full LLVM -O WMO
# across Swift + Rust staticlib, and stores L10n in read-only __TEXT,__const pages.
set -e

ROOT=${XF_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}
OUT=${XF_OUT:-/tmp/xfinder-release-build}
STAGE=/tmp/xf-final-release/XFinder.app

rm -rf "$OUT" /tmp/xf-final-release
mkdir -p "$OUT" /tmp/xf-final-release
cd "$ROOT"

echo "--- building Release (-O WMO + Rust libxfinder_core.a) ---"
xcodebuild -project XFinder.xcodeproj -scheme XFinder -configuration Release \
  -derivedDataPath "$OUT/dd" \
  CONFIGURATION_BUILD_DIR="$OUT/out" \
  build > "$OUT/build.log" 2>&1 || {
    echo "--- compiler errors ---"; grep -E "error:" "$OUT/build.log" | sort -u | head -40
    tail -20 "$OUT/build.log"; exit 1; }

grep -m1 "BUILD SUCCEEDED" "$OUT/build.log" || { echo "Release build did not succeed"; exit 1; }

SRC="$OUT/out/XFinder.app"
for r in L10n.strings.json L10n.allowlist.json xfinder-agent-hook.zsh xfinder-claude-statusline.sh xfinder-crew.zsh; do
  if [ ! -f "$SRC/Contents/Resources/$r" ]; then
    echo "FATAL: missing bundled resource $r"; exit 1
  fi
done
if [ ! -f "$SRC/Contents/Helpers/XFinderNowPlaying.dylib" ]; then
  echo "FATAL: missing XFinderNowPlaying.dylib"; exit 1
fi
if [ -f "$SRC/Contents/MacOS/XFinder.debug.dylib" ]; then
  echo "FATAL: XFinder.debug.dylib should not exist in Release build"; exit 1
fi

ditto --norsrc --noextattr --noacl "$SRC" "$STAGE"
xattr -cr "$STAGE"
# Strip unexported local symbols from the Release binary (~50 MB __LINKEDIT -> ~1.4 MB) before signing.
strip -x "$STAGE/Contents/MacOS/XFinder"

APPEX="$STAGE/Contents/PlugIns/XFinderSync.appex"
if [ -d "$APPEX" ]; then
  ENT=/tmp/xf-appex-rel.entitlements
  cat > "$ENT" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.files.user-selected.read-only</key><true/>
</dict>
</plist>
PLIST
  codesign --force --sign "XFinder Dev" --identifier com.xfinder.app.XFinderSync \
    --entitlements "$ENT" "$APPEX"
fi

HELPER="$STAGE/Contents/Helpers/XFinderNowPlaying.dylib"
codesign --force --sign "XFinder Dev" --identifier com.xfinder.app.nowplaying-adapter "$HELPER"
codesign --force --sign "XFinder Dev" --identifier com.xfinder.app "$STAGE"

pkill -x XFinder 2>/dev/null || true
rm -rf /Applications/XFinder.app
ditto --norsrc --noextattr --noacl "$STAGE" /Applications/XFinder.app
xattr -cr /Applications/XFinder.app

LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSR" -u "$SRC"   >/dev/null 2>&1 || true
"$LSR" -u "$STAGE" >/dev/null 2>&1 || true
"$LSR" -f /Applications/XFinder.app 2>/dev/null || true
pluginkit -a /Applications/XFinder.app/Contents/PlugIns/XFinderSync.appex >/dev/null 2>&1 || true

codesign --verify --strict --verbose=1 /Applications/XFinder.app
echo "--- archs ---"
lipo -archs /Applications/XFinder.app/Contents/MacOS/XFinder
echo "--- binary size ---"
ls -lh /Applications/XFinder.app/Contents/MacOS/XFinder

pkill -9 XFinder 2>/dev/null || true
sleep 1
open /Applications/XFinder.app
echo "Release app launched from /Applications/XFinder.app"

rm -rf /tmp/xf-final-release /tmp/xf-appex-rel.entitlements
if [ "${XF_KEEP_BUILD:-0}" != "1" ]; then
  rm -rf "$OUT"
fi
