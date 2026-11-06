#!/usr/bin/env python3
"""End-to-end check: MASS package install / remove on the emulated wearable.

Stages
  1. boot to the desktop with the activation-bypass seed
  2. install a quick-app package (MASS type 64) and confirm the catalog entry
  3. reset, open the app list, screenshot
  4. remove it again, reset, screenshot

Usage: scripts/package-check.py [--rpk PATH] [--wait 58]
"""
import argparse, json, sys, time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from oobe import Machine  # noqa: E402

DEFAULT_RPK = next((c for c in (
    Path.home() / "Dev/sanguo/11/sanguo_v2/dist/com.sixone.sanguo.debug.2.0.1.rpk",
    Path.home() / "aether/Dev/sanguo/11/sanguo_v2/dist/com.sixone.sanguo.debug.2.0.1.rpk",
) if c.exists()), Path("com.sixone.sanguo.debug.2.0.1.rpk"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpk", default=str(DEFAULT_RPK))
    ap.add_argument("--wait", type=float, default=58)
    ap.add_argument("--out", default="artifacts/packages")
    args = ap.parse_args()

    seed = ROOT / "artifacts/bypass/nor-seed-awake.bin"
    live = ROOT / "runtime/factory/nor-seed.bin"
    backup = Path("/tmp/seed-for-packages.bin")
    backup.write_bytes(live.read_bytes())
    live.write_bytes(seed.read_bytes())

    out = (ROOT / args.out).resolve()
    machine = None
    try:
        machine = Machine(out, virtual_phone=False)
        print(f"[{machine.el():6.1f}s] boot", flush=True)
        while machine.el() < args.wait:
            time.sleep(1)
        machine.shot("home")

        catalog = machine.call("qom-get", {"path": "/machine", "property": "install-catalog"})
        print(f"catalog before: {catalog!r}")
        payload = f"64:{Path(args.rpk).resolve()}"
        machine.call("qom-set", {"path": "/machine", "property": "install-file", "value": payload})
        catalog = machine.call("qom-get", {"path": "/machine", "property": "install-catalog"})
        print(f"catalog after install: {catalog!r}")

        machine.call("system_reset")
        print(f"[{machine.el():6.1f}s] reset after install", flush=True)
        time.sleep(args.wait)
        machine.swipe(168, 430, 168, 120)
        time.sleep(2)
        machine.shot("apps-installed")

        if catalog and isinstance(catalog, str) and catalog.startswith("64:"):
            digest = catalog.split(":")[2]
            machine.call("qom-set", {"path": "/machine", "property": "remove-file",
                                     "value": f"64:{digest}"})
            after = machine.call("qom-get", {"path": "/machine", "property": "install-catalog"})
            print(f"catalog after remove: {after!r}")
            machine.call("system_reset")
            print(f"[{machine.el():6.1f}s] reset after remove", flush=True)
            time.sleep(args.wait)
            machine.swipe(168, 430, 168, 120)
            time.sleep(2)
            machine.shot("apps-removed")
    finally:
        if machine is not None:
            try: machine.quit()
            except Exception: pass
        live.write_bytes(backup.read_bytes())

if __name__ == "__main__":
    main()
