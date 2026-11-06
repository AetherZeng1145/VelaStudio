#!/usr/bin/env bash
# CI smoke test: unit tests + seed determinism + end-to-end boot.
# Writes artifacts/ci/report.json.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/artifacts/ci"
mkdir -p "$OUT"
REPORT="$OUT/report.json"
: > "$REPORT"

pass=0
fail=0
record() {
  local name="$1" status="$2" detail="${3:-}"
  printf '{"check":"%s","status":"%s","detail":"%s"}\n' "$name" "$status" "$detail" >> "$REPORT"
  if [[ "$status" == "pass" ]]; then pass=$((pass+1)); else fail=$((fail+1)); fi
  printf '%-24s %s %s\n' "$name" "$status" "$detail"
}

cd "$ROOT/app"
export TMPDIR="$ROOT/app/.build/tmp"
export CLANG_MODULE_CACHE_PATH="$ROOT/app/.build/modulecache"
export SWIFT_MODULECACHE_PATH="$ROOT/app/.build/modulecache"

if swift build --disable-sandbox -c release --scratch-path .build --cache-path .build/cache \
     > "$OUT/build.log" 2>&1 \
   && swift test --disable-sandbox --scratch-path .build --cache-path .build/cache \
     > "$OUT/tests.log" 2>&1; then
  record "unit-tests" "pass" "$(grep -c "passed (" "$OUT/tests.log" | tr -d '\n') assertions"
else
  record "unit-tests" "fail" "see artifacts/ci/tests.log"
fi

cd "$ROOT"
if ./.venv/bin/python scripts/boot-check.py --engine runtime/engine/qemu-system-arm \
     --runtime runtime --seconds 70 --out "$OUT/boot" > "$OUT/boot.log" 2>&1; then
  record "boot-to-ui" "pass" "$(grep RESULT "$OUT/boot.log")"
else
  record "boot-to-ui" "fail" "see artifacts/ci/boot.log"
fi

if ./app/.build/out/Products/Release/vela-probe --seed-prop work/p67/config/factory-generated/factory.prop \
     --seed-out "$OUT/seed.bin" > "$OUT/seed.log" 2>&1; then
  size=$(stat -f%z "$OUT/seed.bin" 2>/dev/null || echo 0)
  record "seed-image" "pass" "${size} bytes"
else
  record "seed-image" "fail" "see artifacts/ci/seed.log"
fi

# The BLE link is emulated inside the engine, so this check covers both the
# link itself and the wearable reaching its activation screen.
# caffeinate keeps the host awake: an idle sleep freezes the emulated guest
# mid-boot and every timing assumption in the driver with it.
if caffeinate -is ./.venv/bin/python scripts/activation-check.py --out "$OUT/activation" \
     > "$OUT/activation.log" 2>&1 \
   && grep -q "RESULT link=pass activation=pass" "$OUT/activation.log"; then
  record "ble-activation" "pass" "$(grep -o 'RESULT.*' "$OUT/activation.log" | head -1)"
else
  record "ble-activation" "fail" "see artifacts/ci/activation.log"
fi

# The virtual phone is opt-in: this proves the runtime switch attaches the
# phone from the pairing screen instead of at boot.
if caffeinate -is ./.venv/bin/python scripts/toggle-check.py --out "$OUT/toggle" \
     > "$OUT/toggle.log" 2>&1 \
   && grep -q "RESULT off=pass link=pass activation=pass" "$OUT/toggle.log"; then
  record "virtual-phone-toggle" "pass" "$(grep -o 'RESULT.*' "$OUT/toggle.log" | head -1)"
else
  record "virtual-phone-toggle" "fail" "see artifacts/ci/toggle.log"
fi

# Activation bypass: a seed carrying persist.setup_wizard=1 must boot straight
# into the launcher/home app without any bond or cloud account.
if caffeinate -is ./.venv/bin/python scripts/desktop-check.py --out "$OUT/desktop" \
     > "$OUT/desktop.log" 2>&1 \
   && grep -q "RESULT bypass=pass home=pass pixels=pass" "$OUT/desktop.log"; then
  record "desktop-bypass" "pass" "$(grep -o 'RESULT.*' "$OUT/desktop.log" | head -1)"
else
  record "desktop-bypass" "fail" "see artifacts/ci/desktop.log"
fi

printf '\n{"summary":{"pass":%d,"fail":%d}}\n' "$pass" "$fail" >> "$REPORT"
echo
echo "pass=$pass fail=$fail  report=$REPORT"
[[ "$fail" -eq 0 ]]
