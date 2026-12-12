"""Miner device driver: commands in, events out, over any byte link."""
from __future__ import annotations

import time
from typing import List, Optional

from . import protocol as p


class SerialLink:
    """UART link through pyserial (pip install pyserial)."""

    def __init__(self, port: str, baud: int = 115200) -> None:
        import serial  # imported lazily so the tests run without pyserial
        self._ser = serial.Serial(port, baud, timeout=0)

    def write(self, data: bytes) -> None:
        self._ser.write(data)

    def read(self, timeout: float = 0.05) -> bytes:
        self._ser.timeout = timeout
        return self._ser.read(4096)

    def close(self) -> None:
        self._ser.close()


class ProcessLink:
    """Byte link to a child process that speaks the device protocol on
    stdin/stdout, e.g. native/softminer (the multi-threaded CPU miner)."""

    def __init__(self, argv: List[str]) -> None:
        import queue
        import subprocess
        import threading
        self._q: "queue.Queue[bytes]" = queue.Queue()
        self._empty = queue.Empty
        self._p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        threading.Thread(target=self._reader, daemon=True).start()

    def _reader(self) -> None:
        while True:
            data = self._p.stdout.read(4096)    # raw pipe: returns what is available
            if not data:
                return
            self._q.put(data)

    def write(self, data: bytes) -> None:
        self._p.stdin.write(data)
        self._p.stdin.flush()

    def read(self, timeout: float = 0.05) -> bytes:
        try:
            out = [self._q.get(timeout=timeout)]
        except self._empty:
            if self._p.poll() is not None:
                raise IOError("miner process exited with code %d" % self._p.returncode)
            return b""
        while True:
            try:
                out.append(self._q.get_nowait())
            except self._empty:
                return b"".join(out)

    def close(self) -> None:
        try:
            self._p.stdin.close()            # EOF on stdin ends the miner process
            self._p.wait(timeout=3)
        except Exception:
            self._p.kill()


class MinerDevice:
    """Request/response helper on top of a link.

    FOUND frames can arrive at any time, also in the middle of a
    request/response exchange; they are queued and returned by poll().
    """

    def __init__(self, link, timeout: float = 2.0) -> None:
        self.link = link
        self.timeout = timeout
        self._parser = p.FrameParser()
        self._found: List[p.Found] = []

    def _pump(self, wait: float = 0.02) -> List[object]:
        msgs = self._parser.feed(self.link.read(wait))
        rest = []
        for m in msgs:
            if isinstance(m, p.Found):
                self._found.append(m)
            else:
                rest.append(m)
        return rest

    def _request(self, frame: bytes, want: type):
        self.link.write(frame)
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            for m in self._pump():
                if isinstance(m, want):
                    return m
                if isinstance(m, p.Ack) and m.status != p.ACK_OK:
                    raise IOError("device rejected command 0x%02x (status %d)" % (m.cmd, m.status))
        raise TimeoutError("no %s from device" % want.__name__)

    def ping(self) -> p.Info:
        return self._request(p.encode_frame(p.CMD_PING), p.Info)

    def status(self) -> p.Status:
        return self._request(p.encode_frame(p.CMD_STATUS), p.Status)

    def load_job(self, job: p.Job, retries: int = 3) -> None:
        last: Optional[Exception] = None
        for _ in range(retries):
            try:
                self._found = [f for f in self._found if f.job_id == job.job_id]
                self._request(p.encode_job(job), p.Ack)
                return
            except (IOError, TimeoutError) as exc:   # CRC error on the wire: send again
                last = exc
        raise IOError("could not load job: %s" % last)

    def stop(self) -> None:
        self._request(p.encode_frame(p.CMD_STOP), p.Ack)

    def poll(self, wait: float = 0.02) -> List[p.Found]:
        self._pump(wait)
        out, self._found = self._found, []
        return out
