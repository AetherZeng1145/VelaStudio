#!/usr/bin/env python3
"""Acceptance check for the emulated BLE link.

Two facts are asserted end to end, without any host-side Bluetooth:

1. the engine-side virtual phone brings the LE link up and discovers the
   vendor GATT table (the phone log reports `link ready` and a `fe95` service);
2. the wearable leaves its first out-of-box page and reaches the pairing /
   activation page while that link is up.

The screen is only sampled once at the end: taps on the boot animation and on
the pairing page are harmless, so the driver taps the language row repeatedly
instead of paying for a screenshot per attempt (a screendump can take tens of
seconds while the guest is busy).

Prints `RESULT link=<pass|fail> activation=<pass|fail>` and exits non-zero when
either fact fails.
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
    parser.add_argument("--first", type=float, default=95,
                        help="seconds before the first tap")
    parser.add_argument("--gap", type=float, default=15,
                        help="seconds between taps")
    parser.add_argument("--taps", type=int, default=8)
    parser.add_argument("--settle", type=float, default=15)
    parser.add_argument("--tap", default="130:110",
                        help="language row to select")
    parser.add_argument("--out", default="artifacts/ci/activation")
    parser.add_argument("--trace", action="store_true")
    args = parser.parse_args()

    out = Path(args.out).resolve()
    machine = Machine(out, trace=args.trace)
    link = activation = "fail"
    try:
        x, y = (int(value) for value in args.tap.split(":"))
        for index in range(args.taps):
            target = machine.started + args.first + index * args.gap
            wait = target - time.monotonic()
            if wait > 0:
                time.sleep(wait)
            machine.tap(x, y)
            print(f"[{machine.el():6.1f}s] tap {index + 1}/{args.taps} "
                  f"{x},{y}", flush=True)

        time.sleep(args.settle)
        machine.shot("activation")

        log = machine.phone_log()
        (out / "phone.log").write_text(log)
        link = "pass" if ("link ready" in log and "uuid=fe95" in log) else "fail"

        _, _, pixels = read_ppm((out / "activation.ppm").read_bytes())
        activation = "fail" if looks_like_menu(pixels) else "pass"
        print(f"[{machine.el():6.1f}s] captured the activation screen",
              flush=True)
    finally:
        machine.quit()

    print(f"RESULT link={link} activation={activation}")
    return 0 if link == "pass" and activation == "pass" else 1


if __name__ == "__main__":
    raise SystemExit(main())
