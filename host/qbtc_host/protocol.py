"""
Byte protocol between the host and the miner (mirror of rtl/host_uart.sv).

Host -> device:  0x51 | CMD  | payload           | CRC8(CMD..payload)
Device -> host:  0x71 | TYPE | 9 payload bytes   | CRC8(TYPE..payload)

CRC8: polynomial 0x07, init 0x00, MSB first.
"""
from __future__ import annotations

import struct
from dataclasses import dataclass
from typing import List, Tuple

import qbtc_ref as q   # model/qbtc_ref.py; the package __init__ puts it on sys.path

SOF_HOST = 0x51
SOF_DEV = 0x71

CMD_JOB = 0x01
CMD_STOP = 0x02
CMD_STATUS = 0x03
CMD_PING = 0x04

T_FOUND = 0x81
T_STATUS = 0x82
T_ACK = 0x83
T_INFO = 0x84

ACK_OK = 0
ACK_BAD_CRC = 1
ACK_UNKNOWN_CMD = 2

DEV_FRAME_LEN = 12
JOB_PAYLOAD_LEN = 129


def crc8(data: bytes, crc: int = 0) -> int:
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = ((crc << 1) ^ 0x07) & 0xFF if crc & 0x80 else (crc << 1) & 0xFF
    return crc


@dataclass(frozen=True)
class Job:
    """One unit of work for the hardware."""
    job_id: int              # 0..255, echoed in FOUND frames
    timestamp: int
    previous_hash: bytes
    merkle_root: bytes
    commit_merkle_root: bytes
    hdr_target: int          # target field inside the hashed header (network target)
    cmp_target: int          # threshold for reporting (share target; == hdr_target when solo)
    start_nonce: int

    def payload(self) -> bytes:
        out = (bytes([self.job_id & 0xFF]) + struct.pack(">Q", self.timestamp)
               + self.previous_hash + self.merkle_root + self.commit_merkle_root
               + struct.pack(">QQQ", self.hdr_target, self.cmp_target, self.start_nonce))
        assert len(out) == JOB_PAYLOAD_LEN
        return out

    @staticmethod
    def from_payload(p: bytes) -> "Job":
        assert len(p) == JOB_PAYLOAD_LEN
        hdr_t, cmp_t, start = struct.unpack(">QQQ", p[105:129])
        return Job(p[0], struct.unpack(">Q", p[1:9])[0], p[9:41], p[41:73], p[73:105],
                   hdr_t, cmp_t, start)

    def header(self, nonce: int) -> q.Header:
        """The full block header this job hashes for a given nonce."""
        return q.Header(self.timestamp, self.previous_hash, self.merkle_root,
                        self.commit_merkle_root, nonce, self.hdr_target)

    def check(self, nonce: int) -> Tuple[bool, bool, bytes]:
        """Re-hash a reported nonce on the host.

        Returns (is_share, is_block, hash). The hardware is treated as an
        untrusted accelerator: nothing is submitted without this check.
        """
        h = self.header(nonce)
        prefix = h.pow_prefix()
        return prefix <= self.cmp_target, prefix <= self.hdr_target, h.pow_hash()


def encode_frame(cmd: int, payload: bytes = b"") -> bytes:
    body = bytes([cmd]) + payload
    return bytes([SOF_HOST]) + body + bytes([crc8(body)])


def encode_job(job: Job) -> bytes:
    return encode_frame(CMD_JOB, job.payload())


def encode_dev_frame(ftype: int, payload9: bytes) -> bytes:
    """Device-side encoder (used by the software miner and the tests)."""
    assert len(payload9) == 9
    body = bytes([ftype]) + payload9
    return bytes([SOF_DEV]) + body + bytes([crc8(body)])


@dataclass(frozen=True)
class Found:
    job_id: int
    nonce: int


@dataclass(frozen=True)
class Status:
    job_id: int
    running: bool
    overflow: bool
    hash_count: int


@dataclass(frozen=True)
class Ack:
    cmd: int
    status: int


@dataclass(frozen=True)
class Info:
    version: int
    engine: int       # 1 = pipelined, 0 = iterative
    cores: int


def decode_dev_payload(ftype: int, p: bytes):
    if ftype == T_FOUND:
        return Found(p[0], struct.unpack(">Q", p[1:9])[0])
    if ftype == T_STATUS:
        return Status(p[0], bool(p[1] & 1), bool(p[1] & 2), int.from_bytes(p[2:9], "big"))
    if ftype == T_ACK:
        return Ack(p[0], p[1])
    if ftype == T_INFO:
        return Info(p[0], p[1], p[2])
    return None


class FrameParser:
    """Incremental parser for device -> host frames with resynchronisation."""

    def __init__(self) -> None:
        self._buf = bytearray()
        self.bad_frames = 0

    def feed(self, data: bytes) -> List[object]:
        self._buf += data
        out: List[object] = []
        while True:
            # Drop everything in front of the next start-of-frame byte.
            idx = self._buf.find(bytes([SOF_DEV]))
            if idx < 0:
                self._buf.clear()
                break
            if idx:
                del self._buf[:idx]
            if len(self._buf) < DEV_FRAME_LEN:
                break
            frame = bytes(self._buf[:DEV_FRAME_LEN])
            if crc8(frame[1:11]) == frame[11]:
                msg = decode_dev_payload(frame[1], frame[2:11])
                if msg is not None:
                    out.append(msg)
                del self._buf[:DEV_FRAME_LEN]
            else:
                # Not a frame: skip this start byte and look for the next one.
                self.bad_frames += 1
                del self._buf[:1]
        return out
