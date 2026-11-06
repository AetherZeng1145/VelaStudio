#!/usr/bin/env python3
"""Install a watchface .bin through the MASS channel and look at the result."""
import argparse, sys, time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from oobe import Machine  # noqa: E402

DEFAULT = Path("/Users/aether/Downloads/六花(动态)9P_六花&勇太日常.bin")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=str(DEFAULT))
    ap.add_argument("--wait", type=float, default=58)
    ap.add_argument("--out", default="artifacts/packages")
    args = ap.parse_args()

    seed = ROOT / "artifacts/bypass/nor-seed-awake.bin"
    live = ROOT / "runtime/factory/nor-seed.bin"
    backup = Path("/tmp/seed-for-watchface.bin")
    backup.write_bytes(live.read_bytes())
    live.write_bytes(seed.read_bytes())

    out = (ROOT / args.out).resolve()
    machine = None
    try:
        machine = Machine(out, virtual_phone=False)
        while machine.el() < args.wait:
            time.sleep(1)
        machine.shot("wf-before")
        payload = f"16:{Path(args.bin).resolve()}"
        machine.call("qom-set", {"path": "/machine", "property": "install-file", "value": payload})
        print("catalog:", machine.call("qom-get", {"path": "/machine", "property": "install-catalog"}))
        machine.call("system_reset")
        time.sleep(args.wait)
        machine.shot("wf-after")
        # open the watchface picker: long-press on the watch face
        machine.tap(168, 240, hold=1.4)
        time.sleep(2)
        machine.shot("wf-picker")
    finally:
        if machine is not None:
            try: machine.quit()
            except Exception: pass
        live.write_bytes(backup.read_bytes())

if __name__ == "__main__":
    main()
