#!/usr/bin/env python3
"""Drive the QEMU-side virtual phone and report the link conversation.

The virtual phone lives inside the machine (`bt-virtual-phone=on`), so this
script only boots the firmware, waits, then reads the phone trace and a
screenshot over QMP.  Nothing is injected from the host.
"""
import argparse
import json
import os
import socket
import subprocess
import time
from pathlib import Path

RUNTIME = Path("runtime").resolve()
ENGINE = RUNTIME / "engine/qemu-system-arm"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def ppm_to_png(ppm: Path, png: Path):
    data = ppm.read_bytes()
    parts, index = [], 0
    while len(parts) < 4:
        while index < len(data) and data[index:index + 1].isspace():
            index += 1
        if data[index:index + 1] == b"#":
            while index < len(data) and data[index] != 0x0A:
                index += 1
            continue
        start = index
        while index < len(data) and not data[index:index + 1].isspace():
            index += 1
        parts.append(data[start:index])
    index += 1
    width, height = int(parts[1]), int(parts[2])
    pixel_bytes = data[index:index + width * height * 3]
    try:
        from PIL import Image
    except ImportError:
        return False
    image = Image.frombytes("RGB", (width, height), pixel_bytes)
    image.save(png)
    return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--seconds", type=float, default=95)
    parser.add_argument("--probe", default=os.environ.get("MIBAND_PHONE_PROBE", ""))
    parser.add_argument("--shot", default="artifacts/phone/frame.ppm")
    parser.add_argument("--send", action="append", default=[],
                        help="hex bytes pushed to the phone after the link is up")
    parser.add_argument("--send-at", type=float, default=2.5,
                        help="seconds after the link became ready to send")
    parser.add_argument("--send-gap", type=float, default=3.0,
                        help="seconds between queued payloads")
    parser.add_argument("--log", default="artifacts/phone/run.log")
    args = parser.parse_args()

    shot = Path(args.shot).resolve()
    shot.parent.mkdir(parents=True, exist_ok=True)
    log_path = Path(args.log).resolve()
    log_path.parent.mkdir(parents=True, exist_ok=True)

    state = Path("/tmp/phone-state.journal")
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
    env["MIBAND_HCI_HEX_TRACE"] = "1"
    if args.probe:
        env["MIBAND_PHONE_PROBE"] = args.probe
    else:
        env.pop("MIBAND_PHONE_PROBE", None)

    cmd = [
        str(ENGINE), "-L", str(ENGINE.parent / "share/qemu"), "-M", machine,
        "-kernel", f"{RUNTIME}/firmware/vela_ap.bin",
        "-display", "vnc=127.0.0.1:0", "-monitor", "none",
        "-qmp", f"tcp:127.0.0.1:{qmp},server=on,wait=off",
        "-d", "unimp", "-serial", "null", "-serial", "null",
    ]
    stderr = open("/tmp/phone.err", "w")
    process = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=stderr,
                               env=env)
    started = time.monotonic()
    try:
        stream = None
        for _ in range(120):
            try:
                connection = socket.create_connection(("127.0.0.1", qmp), 1)
                break
            except OSError:
                if process.poll() is not None:
                    print("QEMU exited:", Path("/tmp/phone.err").read_text()[:800])
                    return 1
                time.sleep(0.2)
        else:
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

        stream.readline()  # greeting
        call("qmp_capabilities")
        call("cont")

        deadline = started + args.seconds
        queue = list(args.send)
        next_send = None
        link_at = None
        last_log = ""
        while time.monotonic() < deadline:
            time.sleep(1)
            try:
                text = call("qom-get", {"path": "/machine", "property": "bt-phone-log"})
            except RuntimeError:
                continue
            if text and text != last_log:
                last_log = text
                if link_at is None and "link ready" in text:
                    link_at = time.monotonic()
                    next_send = link_at + args.send_at
                    print(f"[{time.monotonic()-started:6.1f}s] link ready")
            if next_send and queue and time.monotonic() >= next_send:
                chunk = queue.pop(0)
                try:
                    call("qom-set", {"path": "/machine",
                                     "property": "bt-phone-send",
                                     "value": chunk})
                    print(f"[{time.monotonic()-started:6.1f}s] sent {chunk}")
                except RuntimeError as error:
                    print("send failed:", error)
                next_send = time.monotonic() + args.send_gap

        call("screendump", {"filename": str(shot)})
        text = call("qom-get", {"path": "/machine", "property": "bt-phone-log"})
        Path(log_path).write_text(text or "")
        print("=" * 70)
        print(text or "(empty phone log)")
        print("=" * 70)
        call("quit")
        png = shot.with_suffix(".png")
        if shot.exists() and ppm_to_png(shot, png):
            print("screenshot:", png)
        return 0
    finally:
        try:
            process.wait(timeout=5)
        except Exception:
            process.kill()
        stderr.close()


if __name__ == "__main__":
    raise SystemExit(main())
