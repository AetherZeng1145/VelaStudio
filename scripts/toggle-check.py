#!/usr/bin/env python3
"""Verify the developer-controlled virtual phone.

The machine starts *without* a virtual phone.  The driver walks to the pairing
screen, flips `bt-virtual-phone` on through QMP, and expects the engine to open
the link at that point - which is the documented flow, and the reason the
switch had to become a runtime property instead of a startup flag.
"""
import argparse
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from oobe import Machine, looks_like_menu  # noqa: E402
from ppm2png import read_ppm  # noqa: E402


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--first", type=float, default=95)
    parser.add_argument("--gap", type=float, default=15)
    parser.add_argument("--taps", type=int, default=8)
    parser.add_argument("--settle", type=float, default=15)
    parser.add_argument("--wait", type=float, default=45,
                        help="seconds to wait for the link after switching on")
    parser.add_argument("--out", default="artifacts/ci/toggle")
    args = parser.parse_args()

    out = Path(args.out).resolve()
    machine = Machine(out, virtual_phone=False)
    off_log_clean = link = "fail"
    try:
        for index in range(args.taps):
            target = machine.started + args.first + index * args.gap
            wait = target - time.monotonic()
            if wait > 0:
                time.sleep(wait)
            machine.tap(130, 110)
            print(f"[{machine.el():6.1f}s] tap {index + 1}/{args.taps}", flush=True)

        time.sleep(args.settle)
        machine.shot("before-toggle")
        before = machine.phone_log()
        off_log_clean = "pass" if "link ready" not in before else "fail"
        print(f"[{machine.el():6.1f}s] before toggle: "
              f"{'no link (expected)' if off_log_clean == 'pass' else 'LINK EXISTED'}",
              flush=True)

        machine.set_virtual_phone(True)
        print(f"[{machine.el():6.1f}s] virtual phone switched on", flush=True)

        deadline = time.monotonic() + args.wait
        while time.monotonic() < deadline:
            if "link ready" in machine.phone_log():
                link = "pass"
                break
            time.sleep(1)

        machine.shot("after-toggle")
        log = machine.phone_log()
        (out / "phone.log").write_text(log)
        _, _, pixels = read_ppm((out / "after-toggle.ppm").read_bytes())
        activation = "fail" if looks_like_menu(pixels) else "pass"
        print(f"[{machine.el():6.1f}s] link={link} activation={activation}",
              flush=True)
    finally:
        machine.quit()

    print(f"RESULT off={off_log_clean} link={link} activation={activation}")
    return 0 if off_log_clean == "pass" and link == "pass" else 1


if __name__ == "__main__":
    raise SystemExit(main())
