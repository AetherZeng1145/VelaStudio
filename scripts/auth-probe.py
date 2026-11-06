#!/usr/bin/env python3
"""Probe the Xiaomi auth protobuf schema against the running firmware.

The SPP v2 framing is known (A5 A5 / type / seq / length / crc16), and the
wearable answers a session-config packet with its own.  What is *not* known is
how `Command { type, subtype, auth }` numbers its fields, so this walks the
plausible combinations and stops as soon as the wearable answers with a data
packet - that answer is the device-verify message and pins the schema down.

Every candidate is a channel-1/opcode-1 data frame carrying
`Command{type=1, subtype=26, auth={app_verify={nonce}}}` with guessed field
numbers.
"""
import argparse
import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from oobe import Machine  # noqa: E402

NONCE = bytes(range(1, 17))


def varint(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def field(number: int, wire: int, payload: bytes) -> bytes:
    key = varint((number << 3) | wire)
    if wire == 0:
        return key + varint(int.from_bytes(payload, "little"))
    return key + varint(len(payload)) + payload


def crc16_arc(payload: bytes) -> int:
    crc = 0
    for byte in payload:
        for bit in range(8):
            crc <<= 1
            if ((crc >> 16) & 1) ^ ((byte >> bit) & 1):
                crc ^= 0x8005
    crc &= 0xFFFF
    reversed_crc = 0
    for bit in range(16):
        reversed_crc = (reversed_crc << 1) | ((crc >> bit) & 1)
    return reversed_crc


def frame(sequence: int, payload: bytes) -> bytes:
    header = bytes([0xA5, 0xA5, 0x03, sequence & 0xFF,
                    len(payload) & 0xFF, (len(payload) >> 8) & 0xFF])
    checksum = crc16_arc(payload)
    return header + bytes([checksum & 0xFF, checksum >> 8]) + payload


def candidates():
    """Most likely numbering first."""
    for type_field in (1, 2):
        for subtype_field in (1, 2, 3):
            if subtype_field == type_field:
                continue
            for auth_field in range(3, 10):
                for verify_field in range(1, 5):
                    for nonce_field in (1, 2):
                        yield type_field, subtype_field, auth_field, verify_field, nonce_field


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--seconds", type=float, default=300)
    parser.add_argument("--gap", type=float, default=0.45)
    parser.add_argument("--out", default="artifacts/auth")
    args = parser.parse_args()

    out = Path(args.out).resolve()
    machine = Machine(out)
    found = None
    sent = 0
    try:
        deadline = machine.started + 60
        while time.monotonic() < deadline:
            if "link ready" in machine.phone_log():
                break
            time.sleep(1)
        print(f"[{machine.el():6.1f}s] link ready", flush=True)

        sequence = 1
        for index, (t, s, a, v, n) in enumerate(candidates(), start=1):
            if machine.el() > args.seconds:
                break
            app_verify = field(n, 2, NONCE)
            account = field(v, 2, app_verify)
            head = frame(sequence, b"\x01\x01" + field(t, 0, bytes([1])) +
                         field(s, 0, bytes([26])) + field(a, 2, account))
            account = field(v, 2, app_verify)
            if index == 1:
                print("  first frame:", head.hex(" "))
            before = machine.phone_log().count("V2 < data")
            try:
                machine.send(head.hex())
            except RuntimeError as error:
                print("send failed:", error, flush=True)
                break
            sent += 1
            sequence += 1
            time.sleep(args.gap)
            log = machine.phone_log()
            if log.count("V2 < data") > before:
                found = (t, s, a, v, n)
                print(f"[{machine.el():6.1f}s] ANSWER for "
                      f"type={t} subtype={s} auth={a} verify={v} nonce={n}",
                      flush=True)
                for line in log.splitlines():
                    if "V2 <" in line:
                        print("   ", line, flush=True)
                break
            if index % 40 == 0:
                print(f"[{machine.el():6.1f}s] tried {index} "
                      f"(last t={t} s={s} a={a} v={v} n={n})", flush=True)

        log = machine.phone_log()
        (out / "phone.log").write_text(log)
        if found is None:
            print(f"no answer after {sent} candidates", flush=True)
    finally:
        machine.quit()

    print("RESULT", "found " + repr(found) if found else "not-found")
    return 0 if found else 1


if __name__ == "__main__":
    raise SystemExit(main())
