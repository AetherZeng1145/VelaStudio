#!/usr/bin/env python3
"""One-shot boot diagnostic: frame timeline + UART capture.

Boots the firmware, samples the framebuffer every 400 ms, hashes each sample
and records the first appearance of each distinct screen, and simultaneously
captures both UART streams. Everything lands in artifacts/diag/.

Usage: scripts/diagnose.py [--seconds 75] [--out artifacts/diag]
"""
import argparse
import hashlib
import json
import os
import socket
import struct
import subprocess
import threading
import time
import zlib
from pathlib import Path


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class QMP:
    def __init__(self, port, process, timeout=20):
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


class UARTSink:
    """Listens on a port and records everything QEMU sends."""

    def __init__(self, index):
        self.index = index
        self.listener = socket.socket()
        self.listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(1)
        self.port = self.listener.getsockname()[1]
        self.data = bytearray()
        self.connected = False
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def run(self):
        try:
            connection, _ = self.listener.accept()
        except OSError:
            return
        self.connected = True
        connection.settimeout(0.5)
        while True:
            try:
                chunk = connection.recv(8192)
            except socket.timeout:
                continue
            except OSError:
                break
            if not chunk:
                break
            self.data.extend(chunk)

    def close(self):
        try:
            self.listener.close()
        except OSError:
            pass


def ppm_png(data, path):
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

    Path(path).write_bytes(b"\x89PNG\r\n\x1a\n"
                           + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                           + chunk(b"IDAT", zlib.compress(raw, 6))
                           + chunk(b"IEND", b""))
    return width, height


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--runtime", default="runtime")
    parser.add_argument("--engine", default=None)
    parser.add_argument("--seconds", type=float, default=75)
    parser.add_argument("--interval", type=float, default=0.4)
    parser.add_argument("--out", default="artifacts/diag")
    parser.add_argument("--click", default=None, help="x,y pressed once at 60s")
    parser.add_argument("--bridge", default="off", choices=["on", "off"])
    args = parser.parse_args()

    runtime = Path(args.runtime).resolve()
    engine = Path(args.engine).resolve() if args.engine else runtime / "engine/qemu-system-arm"
    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    state = out / "flash.journal"
    for stale in (state, Path(str(state) + ".lock")):
        if stale.exists():
            stale.unlink()

    uarts = [UARTSink(i) for i in range(2)]
    qmp_port = free_port()
    machine = ",".join([
        "bes1503",
        f"hardware-config={runtime}/models/band10pro/hardware.json",
        f"resource-image={runtime}/firmware/vela_resource.bin",
        f"nor-fs-image={runtime}/factory/nor-seed.bin",
        f"flash-state={state}",
        f"gpu-scanout-bridge={args.bridge}",
        "display-rotation=0",
    ])
    command = [
        str(engine), "-L", str(engine.parent / "share/qemu"),
        "-M", machine,
        "-kernel", f"{runtime}/firmware/vela_ap.bin",
        "-S",
        "-display", "vnc=127.0.0.1:42",
        "-monitor", "none",
        "-qmp", f"tcp:127.0.0.1:{qmp_port},server=on,wait=off",
        "-d", "guest_errors",
        "-D", str(out / "guest-errors.log"),
    ]
    for index, sink in enumerate(uarts):
        command += ["-chardev", f"socket,id=uart{index},host=127.0.0.1,port={sink.port}",
                    "-serial", f"chardev:uart{index}"]

    env = dict(os.environ)
    env["DYLD_LIBRARY_PATH"] = str(engine.parent)
    log = (out / "qemu.log").open("w")
    started = time.monotonic()
    process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, env=env)

    timeline = []
    try:
        qmp = QMP(qmp_port, process)
        qmp.call("cont")
        print(f"cont at {time.monotonic() - started:.2f}s; uart ports {[u.port for u in uarts]}")
        last_hash = None
        clicked = False
        index = 0
        while time.monotonic() - started < args.seconds:
            time.sleep(args.interval)
            elapsed = time.monotonic() - started
            if args.click and not clicked and elapsed > 58:
                clicked = True
                x, y = (int(v) for v in args.click.split(","))
                ax = round(x * 32767 / 335)
                ay = round(y * 32767 / 479)
                for down in (True, False):
                    qmp.call("input-send-event", {"events": [
                        {"type": "abs", "data": {"axis": "x", "value": ax}},
                        {"type": "abs", "data": {"axis": "y", "value": ay}},
                        {"type": "btn", "data": {"button": "left", "down": down}}]})
                print(f"click {x},{y} at {elapsed:.1f}s")
            shot = out / "sample.ppm"
            qmp.call("screendump", {"filename": str(shot)})
            data = shot.read_bytes()
            digest = hashlib.sha256(data).hexdigest()[:16]
            if digest != last_hash:
                last_hash = digest
                png = out / f"screen-{index:03d}.png"
                width, height = ppm_png(data, png)
                timeline.append({"t": round(elapsed, 2), "hash": digest,
                                 "png": png.name, "size": [width, height]})
                index += 1
        qmp.call("quit")
    finally:
        try:
            process.wait(timeout=8)
        except subprocess.TimeoutExpired:
            process.kill()
        log.close()
        for sink in uarts:
            sink.close()

    for sink in uarts:
        (out / f"uart{sink.index}.bin").write_bytes(bytes(sink.data))
        print(f"uart{sink.index}: {len(sink.data)} bytes connected={sink.connected}")

    summary = {"timeline": timeline,
               "uart": [{"index": s.index, "bytes": len(s.data)} for s in uarts],
               "first_frame": timeline[0]["t"] if timeline else None,
               "last_frame": timeline[-1]["t"] if timeline else None,
               "distinct_frames": len(timeline)}
    (out / "timeline.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False))
    print(json.dumps({k: summary[k] for k in ("first_frame", "last_frame", "distinct_frames")}))
    for entry in timeline:
        print(f"  {entry['t']:6.2f}s  {entry['png']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
