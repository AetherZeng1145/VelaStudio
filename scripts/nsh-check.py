#!/usr/bin/env python3
"""Probe the UART channels for an NSH prompt.

Boots the firmware, then sends a bare CR to both UARTs and reports whether a
shell prompt (``nsh>``) appears. Used to decide which channel the console
transaction layer should own.

Usage: scripts/nsh-check.py [--seconds 70]
"""
import argparse
import json
import os
import socket
import subprocess
import threading
import time
from pathlib import Path


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Channel:
    def __init__(self, index):
        self.listener = socket.socket()
        self.listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(1)
        self.port = self.listener.getsockname()[1]
        self.data = bytearray()
        self.connection = None
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        try:
            connection, _ = self.listener.accept()
        except OSError:
            return
        self.connection = connection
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

    def send(self, payload: bytes):
        if self.connection:
            self.connection.sendall(payload)

    def close(self):
        try:
            self.listener.close()
        except OSError:
            pass


def qmp_connect(port, process):
    deadline = time.monotonic() + 15
    while True:
        try:
            sock = socket.create_connection(("127.0.0.1", port), 1)
            break
        except OSError:
            if process.poll() is not None:
                raise RuntimeError("QEMU exited")
            if time.monotonic() > deadline:
                raise
            time.sleep(0.1)
    stream = sock.makefile("rwb")
    json.loads(stream.readline())

    def call(name, arguments=None):
        message = {"execute": name}
        if arguments:
            message["arguments"] = arguments
        stream.write((json.dumps(message) + "\n").encode())
        stream.flush()
        while True:
            reply = json.loads(stream.readline())
            if "error" in reply:
                raise RuntimeError(reply["error"])
            if "return" in reply:
                return reply["return"]

    call("qmp_capabilities")
    return call


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--runtime", default="runtime")
    parser.add_argument("--seconds", type=float, default=70)
    args = parser.parse_args()
    runtime = Path(args.runtime).resolve()
    engine = runtime / "engine/qemu-system-arm"
    state = Path("/tmp/nsh.journal")
    for stale in (state, Path(str(state) + ".lock")):
        if stale.exists():
            stale.unlink()

    channels = [Channel(0), Channel(1)]
    qmp_port = free_port()
    machine = ",".join([
        "bes1503",
        f"hardware-config={runtime}/models/band10pro/hardware.json",
        f"resource-image={runtime}/firmware/vela_resource.bin",
        f"nor-fs-image={runtime}/factory/nor-seed.bin",
        f"flash-state={state}",
        "gpu-scanout-bridge=off",
    ])
    command = [str(engine), "-L", str(engine.parent / "share/qemu"), "-M", machine,
               "-kernel", f"{runtime}/firmware/vela_ap.bin", "-S",
               "-display", "vnc=127.0.0.1:45", "-monitor", "none",
               "-qmp", f"tcp:127.0.0.1:{qmp_port},server=on,wait=off"]
    for index, channel in enumerate(channels):
        command += ["-chardev", f"socket,id=uart{index},host=127.0.0.1,port={channel.port}",
                    "-serial", f"chardev:uart{index}"]

    process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        call = qmp_connect(qmp_port, process)
        call("cont")
        time.sleep(args.seconds)
        marks = [len(c.data) for c in channels]
        for channel in channels:
            channel.send(b"\r")
        time.sleep(3)
        for index, channel in enumerate(channels):
            fresh = bytes(channel.data[marks[index]:])
            text = fresh.decode("utf-8", "replace")
            has_prompt = "nsh>" in text
            print(f"uart{index}: +{len(fresh)} bytes prompt={has_prompt}")
            print("   tail:", repr(text[-160:]))
            Path(f"/tmp/nsh-uart{index}.bin").write_bytes(bytes(channel.data))
        call("quit")
    finally:
        try:
            process.wait(timeout=6)
        except subprocess.TimeoutExpired:
            process.kill()
        for channel in channels:
            channel.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
