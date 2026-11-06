#!/usr/bin/env bash
# Assemble a runnable runtime directory:
#   runtime/
#     engine/qemu-system-arm + dylibs
#     firmware/{vela_ap.bin,vela_resource.bin}
#     factory/nor-seed.bin
#     models/band10pro/hardware.json
#
# Usage: scripts/make-runtime.sh [--engine PATH] [--firmware DIR] [--out DIR]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENGINE="${ENGINE:-$ROOT/work/engine/qemu-system-arm}"
FIRMWARE="${FIRMWARE:-$ROOT/work/p67/firmware}"
FACTORY="${FACTORY:-$ROOT/work/p67/config/factory-generated}"
OUT="${OUT:-$ROOT/runtime}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --engine) ENGINE="$2"; shift 2 ;;
    --firmware) FIRMWARE="$2"; shift 2 ;;
    --factory) FACTORY="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

[[ -x "$ENGINE" ]] || { echo "engine not executable: $ENGINE" >&2; exit 1; }
[[ -f "$FIRMWARE/vela_ap.bin" ]] || { echo "missing firmware: $FIRMWARE/vela_ap.bin" >&2; exit 1; }
[[ -f "$FACTORY/nor-seed.bin" ]] || { echo "missing factory seed: $FACTORY/nor-seed.bin" >&2; exit 1; }

mkdir -p "$OUT/engine" "$OUT/firmware" "$OUT/factory" "$OUT/models/band10pro" "$OUT/instances"

# Engine: binary plus its adjacent dylibs and QEMU data (keymaps).
ENGINE_DIR="$(dirname "$ENGINE")"
rsync -a --delete "$ENGINE_DIR/" "$OUT/engine/"
# Copying into a synced folder can attach FinderInfo/resource forks that make
# the kernel refuse the ad-hoc signature (SIGKILL before main).
"$ROOT/scripts/sign-engine.sh" "$OUT/engine/qemu-system-arm"

# Firmware: copy only what the board model needs.
cp -f "$FIRMWARE/vela_ap.bin" "$OUT/firmware/vela_ap.bin"
cp -f "$FIRMWARE/vela_resource.bin" "$OUT/firmware/vela_resource.bin"

# Factory seed (LittleFS inside the NOR image).
cp -f "$FACTORY/nor-seed.bin" "$OUT/factory/nor-seed.bin"

# Board configuration.
cp -f "$ROOT/ref/repo/models/band10pro/config/hardware.json" "$OUT/models/band10pro/hardware.json"

echo "runtime ready: $OUT"
du -sh "$OUT"/* 2>/dev/null || true
