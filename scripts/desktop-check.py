#!/usr/bin/env python3
"""Acceptance check for the activation bypass ("skip binding → desktop").

Three facts, asserted without any Bluetooth or cloud account:

1. a seed whose `/misc/factory.prop` carries `persist.setup_wizard=1` makes the
   firmware skip `com.xiaomi.miwear.setupwizard`;
2. the home/watch-face app comes up (`[home] ... on_resume` in the console log);
3. the panel really shows pixels while that app is in the foreground.

The seed also pins `persist.screen.dimmer_timeout` so the panel stays lit for
the whole run (the real device dims after a few seconds).

Usage: scripts/desktop-check.py [--seconds 62] [--out artifacts/ci/desktop]
Prints `RESULT bypass=<pass|fail> home=<pass|fail> pixels=<pass|fail>`.
"""
import argparse
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from oobe import Machine  # noqa: E402
from ppm2png import read_ppm, write_png  # noqa: E402

PROPS = """ro.factory.did=1000000010
ro.factory.psn=00000/DEMO10P000001
ro.factory.key=0000000000000000
ro.factory.mac_bt=02:00:00:10:00:01
ro.factory.sku=BHR08WICN
ro.factory.gnss.chip=AG3335M
persist.setup_wizard=1
persist.screen.dimmer_timeout=100000000
"""


def build_seed(workdir: Path) -> Path:
    """Ask the app's own seed builder for a bypass image."""
    props = workdir / "factory.prop"
    props.write_text(PROPS)
    seed = workdir / "nor-seed.bin"
    probe = ROOT / "build/VelaStudio.app/Contents/MacOS/vela-probe"
    if not probe.exists():
        probe = Path(subprocess.run(
            ["swift", "build", "--package-path", str(ROOT / "app"),
             "--show-bin-path"], capture_output=True, text=True, check=True).stdout.strip()) / "vela-probe"
    subprocess.run([str(probe), "--runtime", str(ROOT / "runtime"),
                    "--seed-prop", str(props), "--seed-out", str(seed)],
                   check=True, capture_output=True)
    return seed


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--seconds", type=float, default=62)
    parser.add_argument("--out", default="artifacts/ci/desktop")
    args = parser.parse_args()

    out = (ROOT / args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    seed = build_seed(out)
    print(f"seed: {seed} ({seed.stat().st_size} bytes)", flush=True)

    # oobe.Machine always boots runtime/factory/nor-seed.bin; swap it for the
    # bypass image for the duration of the run.
    live = ROOT / "runtime/factory/nor-seed.bin"
    backup = out / "nor-seed.original.bin"
    backup.write_bytes(live.read_bytes())
    live.write_bytes(seed.read_bytes())

    machine = None
    home = bypass = pixels = "fail"
    try:
        machine = Machine(out, virtual_phone=False)
        target = machine.started + args.seconds
        while time.monotonic() < target:
            time.sleep(0.5)
        machine.tap(168, 240)
        time.sleep(1.2)
        ppm = out / "desktop.ppm"
        machine.call("screendump", {"filename": str(ppm)})
        width, height, px = read_ppm(ppm.read_bytes())
        write_png(out / "desktop.png", width, height, px)
        lit = sum(1 for i in range(0, len(px), 4) if px[i] or px[i + 1] or px[i + 2])
        pixels = "pass" if lit > (width * height) // 20 else "fail"
        machine.quit()
        machine = None
    finally:
        if machine is not None:
            try:
                machine.quit()
            except Exception:
                pass
        live.write_bytes(backup.read_bytes())

    journal = Path("/tmp/oobe.journal")
    raw = journal.read_bytes() if journal.exists() else b""
    blob = raw.decode("latin-1")
    home = "pass" if "[home] on_resume" in blob or "[home] on_create" in blob else "fail"
    bypass = "pass" if "[launcher] load_app_info" in blob else "fail"
    print(f"home_resume={home} launcher_loaded={bypass} lit_pixels={pixels} (log {len(raw)} bytes)")
    print(f"RESULT bypass={bypass} home={home} pixels={pixels}")
    return 0 if "fail" not in (bypass, home, pixels) else 1


if __name__ == "__main__":
    raise SystemExit(main())
