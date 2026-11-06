#!/usr/bin/env python3
"""Measure time-to-UI for a boot with extra machine options.

Boots headless, samples the screen once per second, and stops as soon as the
framebuffer is mostly non-black (the language page). Prints seconds.

Usage: scripts/bench-boot.py --extra "lcdc-worker=on" [--seconds 90]
"""
import argparse
import json
import os
import socket
import subprocess
import sys
import time
from pathlib import Path


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class QMP:
    def __init__(self, port, process=None):
        deadline = time.monotonic() + 10
        while True:
            try:
                self.sock = socket.create_connection(("127.0.0.1", port), 1)
                break
            except OSError:
                if process is not None and process.poll() is not None:
                    raise RuntimeError("QEMU exited early: " + Path("/tmp/bench.err").read_text()[:400])
                if time.monotonic() > deadline:
                    raise
                time.sleep(0.1)
        self.stream = self.sock.makefile("rwb")
        json.loads(self.stream.readline())
        self.call("qmp_capabilities")

    def call(self, name, arguments=None):
        message = {"execute": name}
        if arguments:
            message["arguments"] = arguments
        self.stream.write((json.dumps(message) + "\n").encode())
        self.stream.flush()
        while True:
            reply = json.loads(self.stream.readline())
            if "error" in reply:
                raise RuntimeError(reply["error"])
            if "return" in reply:
                return reply["return"]


def non_black(path):
    data = Path(path).read_bytes()
    header = data.split(b"\n", 3)
    pixels = header[3]
    sample = pixels[::101]
    return sum(1 for value in sample if value) / max(len(sample), 1)


def run(runtime, engine, extra, seconds, qemu_args=()):
    state = Path("/tmp/bench.journal")
    for stale in (state, Path(str(state) + ".lock")):
        if stale.exists():
            stale.unlink()
    qmp_port = free_port()
    machine = ",".join([
        "bes1503",
        f"hardware-config={runtime}/models/band10pro/hardware.json",
        f"resource-image={runtime}/firmware/vela_resource.bin",
        f"nor-fs-image={runtime}/factory/nor-seed.bin",
        f"flash-state={state}",
        "gpu-scanout-bridge=off",
    ] + ([extra] if extra else []))
    command = [engine, "-L", f"{runtime}/engine/share/qemu", "-M", machine,
               "-kernel", f"{runtime}/firmware/vela_ap.bin", "-S",
               "-display", "vnc=127.0.0.1:43", "-monitor", "none",
               "-qmp", f"tcp:127.0.0.1:{qmp_port},server=on,wait=off", *qemu_args]
    err = open("/tmp/bench.err", "w")
    process = subprocess.Popen(command, stdout=err, stderr=subprocess.STDOUT)
    start = time.monotonic()
    try:
        qmp = QMP(qmp_port, process)
        qmp.call("cont")
        while time.monotonic() - start < seconds:
            time.sleep(0.8)
            qmp.call("screendump", {"filename": "/tmp/bench.ppm"})
            if non_black("/tmp/bench.ppm") > 0.4:
                elapsed = time.monotonic() - start
                qmp.call("quit")
                return elapsed
        qmp.call("quit")
        return None
    finally:
        try:
            process.wait(timeout=6)
        except subprocess.TimeoutExpired:
            process.kill()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--runtime", default="runtime")
    parser.add_argument("--extra", default="")
    parser.add_argument("--seconds", type=float, default=90)
    parser.add_argument("--qemu-arg", action="append", default=[])
    args = parser.parse_args()
    runtime = str(Path(args.runtime).resolve())
    engine = f"{runtime}/engine/qemu-system-arm"
    elapsed = run(runtime, engine, args.extra, args.seconds, args.qemu_arg)
    print(f"{args.extra or 'baseline'}: " + (f"{elapsed:.1f}s" if elapsed else "timeout"))
    return 0 if elapsed else 1


if __name__ == "__main__":
    sys.exit(main())
