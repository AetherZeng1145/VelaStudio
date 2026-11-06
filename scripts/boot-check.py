#!/usr/bin/env python3
"""Headless boot smoke test.

Launches the engine with the p67 firmware, resumes the guest and samples the
framebuffer, reporting how much of the screen is non-black. Writes PNGs so the
result can be inspected visually.

Usage: scripts/boot-check.py --engine runtime/engine/qemu-system-arm --runtime runtime [--seconds 12]
"""
import argparse
import json
import os
import socket
import struct
import subprocess
import sys
import time
import zlib
from pathlib import Path


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class QMP:
    def __init__(self, port, process, timeout=15):
        deadline = time.monotonic() + timeout
        while True:
            try:
                self.sock = socket.create_connection(("127.0.0.1", port), 1)
                break
            except OSError:
                if process.poll() is not None:
                    raise RuntimeError(f"QEMU exited: {process.returncode}")
                if time.monotonic() > deadline:
                    raise TimeoutError("QMP not ready")
                time.sleep(0.1)
        # A busy host can delay the greeting or the first reply well past the
        # default socket timeout, which used to fail the whole boot check.
        self.sock.settimeout(30)
        self.stream = self.sock.makefile("rwb")
        json.loads(self.stream.readline())
        for attempt in range(3):
            try:
                self.call("qmp_capabilities")
                break
            except (socket.timeout, OSError):
                if attempt == 2:
                    raise
                time.sleep(2)

    def call(self, name, arguments=None):
        message = {"execute": name}
        if arguments:
            message["arguments"] = arguments
        self.stream.write((json.dumps(message) + "\n").encode())
        self.stream.flush()
        while True:
            line = self.stream.readline()
            if not line:
                raise RuntimeError("QMP closed")
            reply = json.loads(line)
            if "error" in reply:
                raise RuntimeError(reply["error"])
            if "return" in reply:
                return reply["return"]

    def close(self):
        try:
            self.stream.close()
            self.sock.close()
        except Exception:
            pass


def ppm_to_png(path_in, path_out):
    data = Path(path_in).read_bytes()
    index = 0

    def token():
        nonlocal index
        while data[index:index + 1].isspace():
            index += 1
        start = index
        while not data[index:index + 1].isspace():
            index += 1
        return data[start:index]

    assert token() == b"P6"
    width, height = int(token()), int(token())
    int(token())
    index += 1
    pixels = data[index:]
    raw = b"".join(b"\x00" + pixels[y * width * 3:(y + 1) * width * 3] for y in range(height))

    def chunk(kind, payload):
        return (struct.pack(">I", len(payload)) + kind + payload
                + struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF))

    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(raw, 6))
           + chunk(b"IEND", b""))
    Path(path_out).write_bytes(png)
    return width, height, pixels


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--engine", required=True)
    parser.add_argument("--runtime", default="runtime")
    parser.add_argument("--seconds", type=float, default=12)
    parser.add_argument("--out", default="artifacts/boot")
    parser.add_argument("--skip-binding", action="store_true")
    args = parser.parse_args()

    runtime = Path(args.runtime).resolve()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    state = out / "flash.journal"
    for stale in (state, Path(str(state) + ".lock")):
        if stale.exists():
            stale.unlink()

    machine = ",".join([
        "bes1503",
        f"hardware-config={runtime}/models/band10pro/hardware.json",
        f"resource-image={runtime}/firmware/vela_resource.bin",
        f"nor-fs-image={runtime}/factory/nor-seed.bin",
        f"flash-state={state}",
        "gpu-scanout-bridge=off",
        "display-rotation=0",
    ] + (["diag-skip-binding=on"] if args.skip_binding else []))

    qmp_port = free_port()
    display = 40
    command = [
        str(Path(args.engine).resolve()),
        "-L", str(Path(args.engine).resolve().parent / "share/qemu"),
        "-M", machine,
        "-kernel", f"{runtime}/firmware/vela_ap.bin",
        "-S",
        "-display", f"vnc=127.0.0.1:{display}",
        "-monitor", "none",
        "-qmp", f"tcp:127.0.0.1:{qmp_port},server=on,wait=off",
        "-d", "guest_errors",
        "-D", str(out / "guest-errors.log"),
    ]
    env = dict(os.environ)
    env.setdefault("DYLD_LIBRARY_PATH", str(Path(args.engine).resolve().parent))
    log = (out / "qemu.log").open("w")
    process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, env=env)
    try:
        qmp = QMP(qmp_port, process)
        qmp.call("cont")
        start = time.monotonic()
        best = 0.0
        while time.monotonic() - start < args.seconds:
            time.sleep(2)
            shot = out / "frame.ppm"
            qmp.call("screendump", {"filename": str(shot)})
            width, height, pixels = ppm_to_png(shot, out / "frame.png")
            sample = pixels[::97]
            ratio = sum(1 for value in sample if value) / max(len(sample), 1)
            best = max(best, ratio)
            print(f"t={time.monotonic()-start:5.1f}s  {width}x{height}  non-black={ratio:.3f}")
            if ratio > 0.05:
                break
        qmp.call("quit")
        print("RESULT", "PASS" if best > 0.05 else "FAIL", f"best={best:.3f}")
        return 0 if best > 0.05 else 1
    finally:
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
        log.close()


if __name__ == "__main__":
    sys.exit(main())
