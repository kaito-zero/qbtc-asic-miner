"""
cocotb test: the real host software against the real RTL.

The frames are built and parsed by host/qbtc_host/protocol.py - the same code
the PC runs against an FPGA board - and travel through the simulated UART
pins of rtl/miner_top.sv. Nothing in between is mocked.

  PING                -> INFO
  JOB (mainnet genesis header, start nonce shortly before the real one)
                      -> ACK, FOUND; the nonce is re-hashed by the host code
                         and must give the genesis block hash
  STATUS              -> running, hash counter > 0
  JOB with a bit flip -> NAK (bad CRC)
  STOP                -> ACK, STATUS shows idle
"""
import os
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "host"))

from qbtc_host import protocol as p  # noqa: E402
import qbtc_ref as q                  # noqa: E402

CPB = 8   # clocks per UART bit; must match CLK_HZ / BAUD of the build


class UartLink:
    def __init__(self, dut):
        self.dut = dut
        self.rx = bytearray()
        self.parser = p.FrameParser()
        self.msgs = []

    async def send(self, data: bytes) -> None:
        for byte in data:
            await FallingEdge(self.dut.clk)
            self.dut.uart_rxd.value = 0
            await ClockCycles(self.dut.clk, CPB, FallingEdge)
            for i in range(8):
                self.dut.uart_rxd.value = (byte >> i) & 1
                await ClockCycles(self.dut.clk, CPB, FallingEdge)
            self.dut.uart_rxd.value = 1
            await ClockCycles(self.dut.clk, CPB, FallingEdge)

    async def monitor(self) -> None:
        while True:
            await FallingEdge(self.dut.uart_txd)
            await ClockCycles(self.dut.clk, CPB // 2, FallingEdge)
            byte = 0
            for i in range(8):
                await ClockCycles(self.dut.clk, CPB, FallingEdge)
                byte |= int(self.dut.uart_txd.value) << i
            await ClockCycles(self.dut.clk, CPB, FallingEdge)
            assert int(self.dut.uart_txd.value) == 1, "UART framing error"
            self.msgs += self.parser.feed(bytes([byte]))

    async def expect(self, kind, timeout_clks: int = 60000):
        """Next message of the given type; FOUND frames in between are skipped."""
        for _ in range(timeout_clks // 16):
            while self.msgs:
                m = self.msgs.pop(0)
                if isinstance(m, kind):
                    return m
                assert isinstance(m, p.Found), "unexpected frame %r while waiting for %s" % (m, kind)
            await ClockCycles(self.dut.clk, 16)
        raise AssertionError("timeout waiting for %s" % kind.__name__)


@cocotb.test()
async def host_software_talks_to_rtl(dut):
    engine = int(os.environ.get("QBTC_ENGINE", "1"))
    cocotb.start_soon(Clock(dut.clk, 10, "ns").start())
    dut.uart_rxd.value = 1
    dut.rst_n_in.value = 0
    await ClockCycles(dut.clk, 8)
    dut.rst_n_in.value = 1
    await ClockCycles(dut.clk, 8)

    link = UartLink(dut)
    cocotb.start_soon(link.monitor())

    await link.send(p.encode_frame(p.CMD_PING))
    info = await link.expect(p.Info)
    assert (info.version, info.engine, info.cores) == (1, engine, 1), info

    g = q.genesis_header()
    job = p.Job(0x42, g.timestamp, g.previous_hash, g.merkle_root, g.commit_merkle_root,
                g.target, g.target, g.nonce - 40)

    # A single flipped bit on the wire must be rejected.
    bad = bytearray(p.encode_job(job))
    bad[50] ^= 0x10
    await link.send(bytes(bad))
    ack = await link.expect(p.Ack)
    assert ack == p.Ack(p.CMD_JOB, p.ACK_BAD_CRC), ack
    assert int(dut.led_running.value) == 0

    await link.send(p.encode_job(job))
    ack = await link.expect(p.Ack)
    assert ack == p.Ack(p.CMD_JOB, p.ACK_OK), ack

    found = await link.expect(p.Found, timeout_clks=400000)
    dut._log.info("FOUND job_id=0x%02x nonce=%d", found.job_id, found.nonce)
    assert found == p.Found(0x42, g.nonce), found
    is_share, is_block, digest = job.check(found.nonce)
    assert is_share and is_block
    assert digest.hex() == q.GENESIS_HASH_HEX
    dut._log.info("host re-hash of the reported nonce: %s", digest.hex())

    await link.send(p.encode_frame(p.CMD_STATUS))
    st = await link.expect(p.Status)
    assert st.job_id == 0x42 and st.running and st.hash_count > 0 and not st.overflow, st

    await link.send(p.encode_frame(p.CMD_STOP))
    ack = await link.expect(p.Ack)
    assert ack == p.Ack(p.CMD_STOP, p.ACK_OK), ack
    await link.send(p.encode_frame(p.CMD_STATUS))
    st = await link.expect(p.Status)
    assert not st.running, st
