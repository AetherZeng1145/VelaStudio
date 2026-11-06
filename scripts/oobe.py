#!/usr/bin/env python3
"""Walk the wearable's out-of-box experience with the virtual phone attached.

The boot animation covers the panel for a while, so this driver polls the
framebuffer and only starts acting once the image stops being the boot logo.
Each step is captured as PNG next to the phone conversation log.
"""
import argparse
import hashlib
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


class Machine:
    def __init__(self, out: Path, trace: bool = False, virtual_phone: bool = True):
        self.out = out
        self.out.mkdir(parents=True, exist_ok=True)
        self.state = Path("/tmp/oobe.journal")
        for suffix in ("", ".lock"):
            target = Path(str(self.state) + suffix)
            if target.exists():
                target.unlink()
        port = free_port()
        machine = (
            f"bes1503,hardware-config={RUNTIME}/models/band10pro/hardware.json,"
            f"resource-image={RUNTIME}/firmware/vela_resource.bin,"
            f"nor-fs-image={RUNTIME}/factory/nor-seed.bin,flash-state={self.state},"
            f"gpu-scanout-bridge=off" +
            (",bt-virtual-phone=on" if virtual_phone else "")
        )
        env = dict(os.environ)
        extra = []
        if trace:
            extra = ["-d", "unimp"]
            env["MIBAND_HCI_HEX_TRACE"] = "1"
        if not env.get("MIBAND_PHONE_PROBE"):
            env.pop("MIBAND_PHONE_PROBE", None)
        command = [
            str(ENGINE), "-L", str(ENGINE.parent / "share/qemu"), "-M", machine,
            "-kernel", f"{RUNTIME}/firmware/vela_ap.bin",
            "-display", "vnc=127.0.0.1:0", "-monitor", "none",
            "-qmp", f"tcp:127.0.0.1:{port},server=on,wait=off",
            "-serial", "null", "-serial", "null",
        ] + extra
        self.stderr = open("/tmp/oobe.err", "w")
        self.process = subprocess.Popen(command, stdout=subprocess.DEVNULL,
                                        stderr=self.stderr, env=env)
        self.port = port
        self.started = time.monotonic()
        self.stream = None
        self._connect()

    def _connect(self):
        for attempt in range(150):
            try:
                connection = socket.create_connection(("127.0.0.1", self.port), 1)
                connection.settimeout(30)
                self.stream = connection.makefile("rwb")
                print(f"[{self.el():6.1f}s] qmp connected after {attempt} tries",
                      flush=True)
                self.stream.readline()
                print(f"[{self.el():6.1f}s] qmp greeting", flush=True)
                self.call("qmp_capabilities")
                print(f"[{self.el():6.1f}s] qmp capabilities", flush=True)
                self.call("cont")
                print(f"[{self.el():6.1f}s] guest running", flush=True)
                return
            except OSError:
                if self.process.poll() is not None:
                    raise SystemExit("QEMU exited: " +
                                     Path("/tmp/oobe.err").read_text()[:900])
                time.sleep(0.2)
        raise SystemExit("no QMP endpoint")

    def call(self, name, arguments=None):
        message = {"execute": name}
        if arguments:
            message["arguments"] = arguments
        self.stream.write((json.dumps(message) + "\n").encode())
        self.stream.flush()
        while True:
            reply = json.loads(self.stream.readline() or b"{}")
            if "event" in reply:
                continue
            if "error" in reply:
                raise RuntimeError(reply["error"])
            return reply.get("return")

    def el(self):
        return time.monotonic() - self.started

    def shot(self, label: str):
        ppm = self.out / f"{label}.ppm"
        self.call("screendump", {"filename": str(ppm)})
        data = ppm.read_bytes()
        width, height, pixels = read_ppm(data)
        write_png(self.out / f"{label}.png", width, height, pixels)
        return hashlib.sha256(pixels).hexdigest()

    def tap(self, x: int, y: int, width=336, height=480, hold=0.09):
        ax = int(x * 32767 / (width - 1))
        ay = int(y * 32767 / (height - 1))
        events = [
            {"type": "abs", "data": {"axis": "x", "value": ax}},
            {"type": "abs", "data": {"axis": "y", "value": ay}},
            {"type": "btn", "data": {"button": "left", "down": True}},
        ]
        self.call("input-send-event", {"events": events})
        time.sleep(hold)
        events.append({"type": "btn", "data": {"button": "left", "down": False}})
        self.call("input-send-event", {"events": events})

    def swipe(self, x: int, y0: int, y1: int, steps=8):
        for step in range(steps + 1):
            y = y0 + (y1 - y0) * step // steps
            ax = int(x * 32767 / 335)
            ay = int(y * 32767 / 479)
            down = step == 0
            events = [
                {"type": "abs", "data": {"axis": "x", "value": ax}},
                {"type": "abs", "data": {"axis": "y", "value": ay}},
            ]
            if down:
                events.append({"type": "btn",
                               "data": {"button": "left", "down": True}})
            self.call("input-send-event", {"events": events})
            time.sleep(0.02)
        self.call("input-send-event", {"events": [
            {"type": "btn", "data": {"button": "left", "down": False}}]})

    def set_virtual_phone(self, enabled: bool):
        self.call("qom-set", {"path": "/machine", "property": "bt-virtual-phone",
                              "value": bool(enabled)})

    def phone_log(self):
        try:
            return self.call("qom-get", {"path": "/machine",
                                         "property": "bt-phone-log"}) or ""
        except RuntimeError:
            return ""

    def send(self, payload: str):
        self.call("qom-set", {"path": "/machine", "property": "bt-phone-send",
                              "value": payload})

    def quit(self):
        try:
            self.call("quit")
        except Exception:
            pass
        try:
            self.process.wait(timeout=8)
        except Exception:
            self.process.kill()
        self.stderr.close()


def looks_like_menu(pixels: bytes) -> bool:
    """The OOBE menus are flat grey cards over black; the boot animation is a
    logo on black.  Count grey card pixels rather than trusting frame changes,
    because the animation animates."""
    grey = 0
    total = len(pixels) // 3
    for index in range(0, len(pixels), 3 * 7):
        r, g, b = pixels[index], pixels[index + 1], pixels[index + 2]
        if 24 <= r <= 72 and abs(r - g) < 10 and abs(g - b) < 10:
            grey += 1
    return grey * 100 >= total / 7 * 12


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--seconds", type=float, default=240)
    parser.add_argument("--poll", type=float, default=6)
    parser.add_argument("--tap", action="append", default=[],
                        help="X:Y tapped once the boot animation ends")
    parser.add_argument("--settle", type=float, default=8)
    parser.add_argument("--send", action="append", default=[],
                        help="HEX written to the phone characteristic after the taps")
    parser.add_argument("--trace", action="store_true")
    parser.add_argument("--out", default="artifacts/oobe")
    args = parser.parse_args()

    machine = Machine(Path(args.out).resolve(), trace=args.trace)
    try:
        logo = None
        deadline = machine.started + args.seconds
        label_index = 0
        detected = False
        while label_index < 400 and time.monotonic() < deadline:
            label = f"poll{label_index:02d}"
            label_index += 1
            digest = machine.shot(label)
            ppm = Path(args.out) / f"{label}.ppm"
            _, _, pixels = read_ppm(ppm.read_bytes())
            if logo is None:
                logo = digest
                print(f"[{machine.el():6.1f}s] baseline {label}", flush=True)
            elif looks_like_menu(pixels):
                print(f"[{machine.el():6.1f}s] oobe menu detected ({label})",
                      flush=True)
                detected = True
                break
            else:
                print(f"[{machine.el():6.1f}s] still booting ({label})",
                      flush=True)
            time.sleep(args.poll)
        if not detected:
            print("boot animation never ended", flush=True)
            return 1

        for item in args.tap:
            x, y = (int(value) for value in item.split(":"))
            machine.tap(x, y)
            print(f"[{machine.el():6.1f}s] tap {x},{y}")
            time.sleep(1.2)

        time.sleep(args.settle)
        machine.shot("after-taps")
        print(f"[{machine.el():6.1f}s] captured after-taps")

        for payload in args.send:
            machine.send(payload)
            print(f"[{machine.el():6.1f}s] sent {payload}")
            time.sleep(3)
        if args.send:
            machine.shot("after-send")

        text = machine.phone_log()
        (Path(args.out) / "phone.log").write_text(text)
        print("=" * 70)
        print(text)
        print("=" * 70)
        return 0
    finally:
        machine.quit()


if __name__ == "__main__":
    raise SystemExit(main())
