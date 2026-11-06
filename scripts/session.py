#!/usr/bin/env python3
"""Boot the wearable with the in-engine virtual phone and drive a timeline.

Timeline actions (repeatable):
  --tap   SECONDS:X:Y     absolute pointer tap / press
  --shot  SECONDS:LABEL   screendump to artifacts/phone/LABEL.ppm
  --send  SECONDS:HEX     bytes for the writable characteristic
  --log   SECONDS         mark the current phone log position

The virtual phone lives inside the machine (`bt-virtual-phone=on`); the host
never speaks HCI itself.
"""
import argparse
import json
import os
import socket
import subprocess
import sys
import time
from pathlib import Path

RUNTIME = Path("runtime").resolve()
ENGINE = RUNTIME / "engine/qemu-system-arm"
sys.path.insert(0, str(Path(__file__).resolve().parent))
from ppm2png import read_ppm, write_png  # noqa: E402


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def parse_action(items, fields, name):
    parsed = []
    for item in items:
        parts = item.split(":")
        if len(parts) != fields:
            raise SystemExit(f"{name} expects {fields} fields, got {item!r}")
        parsed.append((float(parts[0]), *parts[1:]))
    return sorted(parsed)


class Session:
    def __init__(self, args):
        self.args = args
        self.out = Path(args.out).resolve()
        self.out.mkdir(parents=True, exist_ok=True)

    def run(self):
        args = self.args
        state = Path("/tmp/session.journal")
        for suffix in ("", ".lock"):
            target = Path(str(state) + suffix)
            if target.exists():
                target.unlink()

        qmp = free_port()
        machine = (
            f"bes1503,hardware-config={RUNTIME}/models/band10pro/hardware.json,"
            f"resource-image={RUNTIME}/firmware/vela_resource.bin,"
            f"nor-fs-image={RUNTIME}/factory/nor-seed.bin,flash-state={state},"
            f"gpu-scanout-bridge=off,bt-virtual-phone=on"
        )
        env = dict(os.environ)
        if args.trace:
            cmd_extra = ["-d", "unimp"]
            env["MIBAND_HCI_HEX_TRACE"] = "1"
        else:
            cmd_extra = []
        if args.probe:
            env["MIBAND_PHONE_PROBE"] = args.probe
        else:
            env.pop("MIBAND_PHONE_PROBE", None)

        cmd = [
            str(ENGINE), "-L", str(ENGINE.parent / "share/qemu"), "-M", machine,
            "-kernel", f"{RUNTIME}/firmware/vela_ap.bin",
            "-display", "vnc=127.0.0.1:0", "-monitor", "none",
            "-qmp", f"tcp:127.0.0.1:{qmp},server=on,wait=off",
            "-serial", "null", "-serial", "null",
        ] + cmd_extra
        stderr = open("/tmp/session.err", "w")
        process = subprocess.Popen(cmd, stdout=subprocess.DEVNULL,
                                   stderr=stderr, env=env)
        started = time.monotonic()
        try:
            connection = None
            for _ in range(150):
                try:
                    connection = socket.create_connection(("127.0.0.1", qmp), 1)
                    break
                except OSError:
                    if process.poll() is not None:
                        print("QEMU exited:",
                              Path("/tmp/session.err").read_text()[:900])
                        return 1
                    time.sleep(0.2)
            if connection is None:
                print("no QMP endpoint")
                return 1
            stream = connection.makefile("rwb")

            def read():
                while True:
                    message = json.loads(stream.readline() or b"{}")
                    if "event" in message:
                        continue
                    return message

            def call(name, arguments=None):
                message = {"execute": name}
                if arguments:
                    message["arguments"] = arguments
                stream.write((json.dumps(message) + "\n").encode())
                stream.flush()
                reply = read()
                if "error" in reply:
                    raise RuntimeError(reply["error"])
                return reply.get("return")

            def phone_log():
                try:
                    return call("qom-get", {"path": "/machine",
                                            "property": "bt-phone-log"}) or ""
                except RuntimeError:
                    return ""

            stream.readline()
            call("qmp_capabilities")
            call("cont")

            taps = parse_action(args.tap, 3, "--tap")
            shots = parse_action(args.shot, 2, "--shot")
            sends = parse_action(args.send, 2, "--send")
            marks = sorted((float(item), "") for item in args.log)

            timeline = []
            for second, x, y in taps:
                timeline.append((second, "tap", (int(x), int(y))))
            for second, label in shots:
                timeline.append((second, "shot", label))
            for second, payload in sends:
                timeline.append((second, "send", payload))
            for second, _ in marks:
                timeline.append((second, "log", ""))
            timeline.sort(key=lambda item: item[0])

            width, height = 336, 480
            last_log = ""
            while timeline:
                second, kind, payload = timeline[0]
                wait = started + second - time.monotonic()
                if wait > 0:
                    time.sleep(min(wait, 1.0))
                    text = phone_log()
                    if text != last_log:
                        last_log = text
                    continue
                timeline.pop(0)
                stamp = f"{time.monotonic()-started:6.1f}s"
                if kind == "tap":
                    x, y = payload
                    ax = int(x * 32767 / (width - 1))
                    ay = int(y * 32767 / (height - 1))
                    events = [
                        {"type": "abs", "data": {"axis": "x", "value": ax}},
                        {"type": "abs", "data": {"axis": "y", "value": ay}},
                        {"type": "btn", "data": {"button": "left", "down": True}},
                    ]
                    call("input-send-event", {"events": events})
                    time.sleep(0.08)
                    events.append({"type": "btn",
                                   "data": {"button": "left", "down": False}})
                    call("input-send-event", {"events": events})
                    print(f"[{stamp}] tap {x},{y}")
                elif kind == "shot":
                    ppm = self.out / f"{payload}.ppm"
                    call("screendump", {"filename": str(ppm)})
                    if ppm.exists():
                        w, h, pixels = read_ppm(ppm.read_bytes())
                        write_png(self.out / f"{payload}.png", w, h, pixels)
                        print(f"[{stamp}] shot {payload}")
                elif kind == "send":
                    try:
                        call("qom-set", {"path": "/machine",
                                         "property": "bt-phone-send",
                                         "value": payload})
                        print(f"[{stamp}] send {payload}")
                    except RuntimeError as error:
                        print(f"[{stamp}] send failed: {error}")
                elif kind == "log":
                    print(f"[{stamp}] --- log marker ---")

            text = phone_log()
            (self.out / "phone.log").write_text(text)
            print("=" * 70)
            print(text)
            print("=" * 70)
            process_quit = True
            call("quit")
            return 0
        finally:
            try:
                process.wait(timeout=8)
            except Exception:
                process.kill()
            stderr.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--probe", default=os.environ.get("MIBAND_PHONE_PROBE", ""))
    parser.add_argument("--tap", action="append", default=[],
                        help="SECONDS:X:Y pointer tap")
    parser.add_argument("--shot", action="append", default=[],
                        help="SECONDS:LABEL screenshot")
    parser.add_argument("--send", action="append", default=[],
                        help="SECONDS:HEX bytes for the writable characteristic")
    parser.add_argument("--log", action="append", default=[],
                        help="SECONDS print the phone log so far")
    parser.add_argument("--trace", action="store_true",
                        help="enable -d unimp and the HCI hex trace")
    parser.add_argument("--out", default="artifacts/phone")
    return Session(parser.parse_args()).run()


if __name__ == "__main__":
    raise SystemExit(main())
