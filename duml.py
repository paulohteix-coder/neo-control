"""
DUML packet codec for DJI drones.

DUML ("DJI Universal Markup Language", a.k.a. the DJI MB protocol) is the
framing DJI uses on its serial/USB/Wi-Fi control links. Every command and
telemetry message is a DUML packet. This module encodes and decodes them.

Packet layout (all multi-byte fields little-endian):

    +------+-------------+--------+--------+--------+--------+--------+ ...
    | 0x55 | ver/length  | hdrCRC | sender | recvr  | seq (2 bytes)   |
    +------+-------------+--------+--------+--------+--------+--------+ ...
      0      1    2         3        4        5        6      7
    ... +----------+---------+--------+-- payload --+----------------+
    ... | cmd_type | cmd_set | cmd_id | data ...    | pktCRC (2 bytes)|
    ...   8           9        10       11 ..             last 2

  - byte 0:        magic start-of-frame, always 0x55
  - bytes 1..2:    16-bit LE value; length = low 10 bits, version = high 6 bits
                   (length counts the WHOLE packet including the trailing CRC16)
  - byte 3:        CRC-8 over bytes [0..2]  (header check)
  - byte 4:        sender id    (device type << 3 | index-ish; opaque to us)
  - byte 5:        receiver id
  - bytes 6..7:    16-bit LE sequence counter
  - byte 8:        cmd_type / flags (bit7 = ack/response, bits0-4 = type)
  - byte 9:        cmd_set   (which subsystem, e.g. flight controller)
  - byte 10:       cmd_id    (which command within the set)
  - bytes 11..n-2: payload data
  - last 2 bytes:  CRC-16 over everything before it (the whole packet)

CRC details (matched to dji-firmware-tools):
  - header CRC-8 : reflected, poly 0x31 (table form 0x8C, "Dallas/Maxim"),
                   init 0x77
  - packet CRC-16: reflected, poly 0x1021 (table form 0x8408, "CRC-16/CCITT"),
                   init 0x3692

NOTE: framing + CRC are confirmed from public DJI reverse-engineering work.
The *meaning* of cmd_set/cmd_id for the Neo is what you still have to discover
from your own captures — that's the whole point of the capture/decode phase.
"""

from __future__ import annotations
from dataclasses import dataclass, field

SOF = 0x55

# ---------------------------------------------------------------------------
# CRC primitives (reflected, computed directly so there are no hand-typed
# 256-entry tables to get subtly wrong).
# ---------------------------------------------------------------------------

def crc8(data: bytes, init: int = 0x77) -> int:
    crc = init
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0x8C if (crc & 1) else (crc >> 1)
    return crc & 0xFF


def crc16(data: bytes, init: int = 0x3692) -> int:
    crc = init
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0x8408 if (crc & 1) else (crc >> 1)
    return crc & 0xFFFF


# ---------------------------------------------------------------------------
# Packet
# ---------------------------------------------------------------------------

@dataclass
class DumlPacket:
    sender: int
    receiver: int
    seq: int
    cmd_type: int
    cmd_set: int
    cmd_id: int
    payload: bytes = b""
    version: int = 1  # high 6 bits of the length field; 1 is typical

    def encode(self) -> bytes:
        # total length = 11 header/cmd bytes + payload + 2 byte CRC16
        length = 11 + len(self.payload) + 2
        if length > 0x3FF:
            raise ValueError(f"packet too long: {length} (max 1023)")
        ver_len = (self.version << 10) | length
        head = bytes([SOF, ver_len & 0xFF, (ver_len >> 8) & 0xFF])
        head += bytes([crc8(head)])
        body = head + bytes([
            self.sender & 0xFF,
            self.receiver & 0xFF,
            self.seq & 0xFF, (self.seq >> 8) & 0xFF,
            self.cmd_type & 0xFF,
            self.cmd_set & 0xFF,
            self.cmd_id & 0xFF,
        ]) + self.payload
        c = crc16(body)
        return body + bytes([c & 0xFF, (c >> 8) & 0xFF])

    @classmethod
    def decode(cls, raw: bytes) -> "DumlPacket":
        if len(raw) < 13:
            raise ValueError("too short to be a DUML packet")
        if raw[0] != SOF:
            raise ValueError(f"bad SOF: 0x{raw[0]:02x}")
        if crc8(raw[0:3]) != raw[3]:
            raise ValueError("header CRC-8 mismatch")
        ver_len = raw[1] | (raw[2] << 8)
        length = ver_len & 0x3FF
        version = ver_len >> 10
        if len(raw) < length:
            raise ValueError(f"truncated: have {len(raw)}, header says {length}")
        pkt = raw[:length]
        want = crc16(pkt[:-2])
        got = pkt[-2] | (pkt[-1] << 8)
        if want != got:
            raise ValueError(f"packet CRC-16 mismatch: want {want:#06x} got {got:#06x}")
        return cls(
            sender=pkt[4], receiver=pkt[5],
            seq=pkt[6] | (pkt[7] << 8),
            cmd_type=pkt[8], cmd_set=pkt[9], cmd_id=pkt[10],
            payload=pkt[11:-2], version=version,
        )

    def __str__(self) -> str:
        return (f"DUML set=0x{self.cmd_set:02x} id=0x{self.cmd_id:02x} "
                f"type=0x{self.cmd_type:02x} {self.sender:#04x}->{self.receiver:#04x} "
                f"seq={self.seq} len={len(self.payload)} "
                f"data={self.payload.hex()}")


def find_packets(blob: bytes):
    """Scan a byte blob for valid DUML packets (a UDP payload may hold >1,
    or have leading/trailing junk). Yields (offset, DumlPacket)."""
    i = 0
    n = len(blob)
    while i < n:
        if blob[i] != SOF:
            i += 1
            continue
        # need at least the 4-byte header to read length
        if i + 4 > n or crc8(blob[i:i+3]) != blob[i+3]:
            i += 1
            continue
        ver_len = blob[i+1] | (blob[i+2] << 8)
        length = ver_len & 0x3FF
        if length < 13 or i + length > n:
            i += 1
            continue
        try:
            pkt = DumlPacket.decode(blob[i:i+length])
        except ValueError:
            i += 1
            continue
        yield i, pkt
        i += length


if __name__ == "__main__":
    # self-test: round-trip a synthetic packet and prove framing/CRC consistency
    p = DumlPacket(sender=0x2a, receiver=0x28, seq=0x1234,
                   cmd_type=0x40, cmd_set=0x04, cmd_id=0x09,
                   payload=bytes.fromhex("deadbeef"))
    raw = p.encode()
    print("encoded:", raw.hex())
    back = DumlPacket.decode(raw)
    assert back == p, "round-trip mismatch!"
    # corrupt a byte -> CRC must reject
    bad = bytearray(raw); bad[7] ^= 0xFF
    try:
        DumlPacket.decode(bytes(bad)); raise SystemExit("FAIL: corruption not caught")
    except ValueError:
        pass
    # find_packets with junk padding around it
    found = list(find_packets(b"\x00\x01" + raw + b"\xff"))
    assert len(found) == 1 and found[0][1] == p, "find_packets failed"
    print("self-test OK — framing + CRC8 + CRC16 round-trip and corruption check pass")
