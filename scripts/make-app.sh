#!/usr/bin/env bash
# Build VelaStudio.app from the SwiftPM package.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT/app"

export TMPDIR="$ROOT/app/.build/tmp"
export CLANG_MODULE_CACHE_PATH="$ROOT/app/.build/modulecache"
export SWIFT_MODULECACHE_PATH="$ROOT/app/.build/modulecache"
mkdir -p "$TMPDIR" "$CLANG_MODULE_CACHE_PATH"

swift build --disable-sandbox -c release --scratch-path .build --cache-path .build/cache "$@"

BIN="$(swift build --disable-sandbox -c release --scratch-path .build --cache-path .build/cache --show-bin-path)/VelaStudio"
APP="$ROOT/build/VelaStudio.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/VelaStudio"
# CLI used by the acceptance scripts (seed generation, headless probing).
PROBE="$(dirname "$BIN")/vela-probe"
[[ -x "$PROBE" ]] && cp "$PROBE" "$APP/Contents/MacOS/vela-probe"
cp "$ROOT/app/Resources/Info.plist" "$APP/Contents/Info.plist"
if [[ -f "$ROOT/app/Resources/AppIcon.icns" ]]; then
  cp "$ROOT/app/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

# Optional self-contained runtime (engine + firmware + factory seed).
if [[ "${VELA_BUNDLE_RUNTIME:-0}" == "1" && -d "$ROOT/runtime" ]]; then
  mkdir -p "$APP/Contents/Resources/runtime"
  rsync -a --delete "$ROOT/runtime/" "$APP/Contents/Resources/runtime/" \
    --exclude "instances/"
  "$ROOT/scripts/sign-engine.sh" \
    "$APP/Contents/Resources/runtime/engine/qemu-system-arm"
fi

# Ad-hoc signature keeps Gatekeeper quiet for a locally built app.
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "built $APP"
