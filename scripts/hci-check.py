#!/usr/bin/env python3
"""Check whether the firmware talks HCI on the chardev backend."""
import json, os, socket, subprocess, threading, time
from pathlib import Path

RUNTIME = Path("runtime").resolve()
ENGINE = RUNTIME / "engine/qemu-system-arm"

def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0)); return s.getsockname()[1]

class Sink:
    def __init__(self):
        self.l = socket.socket(); self.l.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.l.bind(("127.0.0.1", 0)); self.l.listen(1)
        self.port = self.l.getsockname()[1]; self.data = bytearray(); self.conn = None
        threading.Thread(target=self.run, daemon=True).start()
    def run(self):
        try: c, _ = self.l.accept()
        except OSError: return
        self.conn = c; c.settimeout(0.5)
        while True:
            try: chunk = c.recv(4096)
            except socket.timeout: continue
            except OSError: break
            if not chunk: break
            self.data.extend(chunk)
    def send(self, b):
        if self.conn: self.conn.sendall(b)

state = Path("/tmp/hci.journal")
for p in (state, Path(str(state) + ".lock")):
    if p.exists(): p.unlink()
sink = Sink(); qmp = free_port()
machine = (f"bes1503,hardware-config={RUNTIME}/models/band10pro/hardware.json,"
           f"resource-image={RUNTIME}/firmware/vela_resource.bin,"
           f"nor-fs-image={RUNTIME}/factory/nor-seed.bin,flash-state={state},"
           f"gpu-scanout-bridge=off,bt-backend=chardev:hci")
cmd = [str(ENGINE), "-L", str(ENGINE.parent / "share/qemu"), "-M", machine,
       "-kernel", f"{RUNTIME}/firmware/vela_ap.bin", "-S",
       "-display", "vnc=127.0.0.1:46", "-monitor", "none",
       "-qmp", f"tcp:127.0.0.1:{qmp},server=on,wait=off",
       "-chardev", f"socket,id=hci,host=127.0.0.1,port={sink.port}",
       "-serial", "null", "-serial", "null"]
pr = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=open("/tmp/hci.err","w"))
t0 = time.time()
try:
    for _ in range(100):
        try:
            s = socket.create_connection(("127.0.0.1", qmp), 1); break
        except OSError:
            if pr.poll() is not None:
                print("QEMU exited:", pr.stderr.read()[:300]); raise SystemExit(1)
            time.sleep(0.1)
    f = s.makefile("rwb"); f.readline()
    def call(n, a=None):
        m = {"execute": n}
        if a: m["arguments"] = a
        f.write((json.dumps(m) + "\n").encode()); f.flush()
        while True:
            r = json.loads(f.readline())
            if "error" in r: raise RuntimeError(r["error"])
            if "return" in r: return r["return"]
    try:
        call("qmp_capabilities")
    except Exception as e:
        print("QMP failed:", e, open("/tmp/hci.err").read()[:400]); raise SystemExit(1)
    call("cont")
    time.sleep(55)
    print(f"t={time.time()-t0:.0f}s hci bytes={len(sink.data)}")
    print("head:", bytes(sink.data[:48]).hex(' '))
    Path("/tmp/hci.bin").write_bytes(bytes(sink.data))
    call("quit")
finally:
    try: pr.wait(timeout=5)
    except Exception: pr.kill()
