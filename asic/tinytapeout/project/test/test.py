# SPDX-License-Identifier: Apache-2.0
#
# Chip-level test of the QBTC miner through its only interface, the UART on
# ui_in[3] (RX, into the chip) and uo_out[4] (TX, out of the chip).
#
# Runs on the RTL (make) and on the gate-level netlist from the layout flow
# (make GATES=yes). The frames follow host/qbtc_host/protocol.py and
# rtl/host_uart.sv:
#   host -> chip : 0x51 | CMD  | payload        | CRC8(CMD..payload)
#   chip -> host : 0x71 | TYPE | 9 payload bytes | CRC8(TYPE..payload)
#
# The job is the real QBTC mainnet genesis block. The chip starts three nonces
# before the genesis nonce and must report exactly 6759977 - the nonce the
# network accepted - whose single SHA-256 is 00000039ed2593...

import hashlib
import struct

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge

CLK_PERIOD_NS = 20          # 50 MHz, the clock_hz in info.yaml
CLKS_PER_BIT = 50_000_000 // 115_200   # same integer division as rtl/miner_top.sv

SOF_HOST, SOF_DEV = 0x51, 0x71
CMD_JOB, CMD_STOP, CMD_STATUS, CMD_PING = 0x01, 0x02, 0x03, 0x04
T_FOUND, T_STATUS, T_ACK, T_INFO = 0x81, 0x82, 0x83, 0x84

# QBTC mainnet genesis header (quantum-btc src/consensus/genesis.rs).
GENESIS_TIMESTAMP = 1778976000
GENESIS_PREV = bytes(32)
GENESIS_MERKLE = bytes.fromhex("dc9f7d4e41d580ea14a80f10403af4074317bd28a924380c33f7c35dea4a6d39")
GENESIS_COMMIT = bytes.fromhex("e09f5df080f9908dd878c965dced7dc409c154e12ca1000920b238fc36038a80")
GENESIS_TARGET = 0x000000FFFFFFFFFF
GENESIS_NONCE = 6759977
GENESIS_HASH = "00000039ed259365a978de048e4c3d22a75e07573035e00ef4d0f1ea1b934402"


def crc8(data: bytes) -> int:
    crc = 0
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = ((crc << 1) ^ 0x07) & 0xFF if crc & 0x80 else (crc << 1) & 0xFF
    return crc


def frame(cmd: int, payload: bytes = b"") -> bytes:
    body = bytes([cmd]) + payload
    return bytes([SOF_HOST]) + body + bytes([crc8(body)])


def header(nonce: int) -> bytes:
    return (struct.pack(">Q", GENESIS_TIMESTAMP) + GENESIS_PREV + GENESIS_MERKLE
            + GENESIS_COMMIT + struct.pack(">QQ", nonce, GENESIS_TARGET))


class Uart:
    """Bit-level UART at CLKS_PER_BIT clocks per bit, 8N1."""

    def __init__(self, dut):
        self.dut = dut
        self.rx = []                      # bytes received from the chip

    def _set_rx_pin(self, bit: int):
        v = int(self.dut.ui_in.value)
        self.dut.ui_in.value = (v & ~0x08) | (bit << 3)

    async def send(self, data: bytes):
        for byte in data:
            bits = [0] + [(byte >> i) & 1 for i in range(8)] + [1]
            for b in bits:
                self._set_rx_pin(b)
                await ClockCycles(self.dut.clk, CLKS_PER_BIT)

    async def monitor(self):
        """Collect every byte the chip sends on uo_out[4]."""
        clk = self.dut.clk
        while True:
            await RisingEdge(clk)
            if (int(self.dut.uo_out.value) >> 4) & 1:
                continue
            # Start bit: sample in the middle of each bit.
            await ClockCycles(clk, CLKS_PER_BIT // 2)
            if (int(self.dut.uo_out.value) >> 4) & 1:
                continue                  # glitch
            byte = 0
            for i in range(8):
                await ClockCycles(clk, CLKS_PER_BIT)
                byte |= ((int(self.dut.uo_out.value) >> 4) & 1) << i
            await ClockCycles(clk, CLKS_PER_BIT)   # stop bit
            self.rx.append(byte)

    def frames(self):
        """Parse the received bytes into (type, payload) device frames."""
        out, buf = [], bytes(self.rx)
        i = 0
        while i + 12 <= len(buf):
            if buf[i] == SOF_DEV and crc8(buf[i + 1:i + 11]) == buf[i + 11]:
                out.append((buf[i + 1], buf[i + 2:i + 11]))
                i += 12
            else:
                i += 1
        return out

    async def wait_frame(self, ftype: int, max_clocks: int):
        seen = len(self.frames())
        for _ in range(max_clocks // 1000):
            fr = self.frames()
            for t, p in fr[seen:]:
                if t == ftype:
                    return p
            await ClockCycles(self.dut.clk, 1000)
        raise AssertionError("no frame of type 0x%02x within %d clocks" % (ftype, max_clocks))


@cocotb.test()
async def test_genesis_block(dut):
    clock = Clock(dut.clk, CLK_PERIOD_NS, unit="ns")
    cocotb.start_soon(clock.start())

    dut.ena.value = 1
    dut.ui_in.value = 0x08                # UART line idles high
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 10)

    uart = Uart(dut)
    cocotb.start_soon(uart.monitor())
    frame_clocks = 14 * 10 * CLKS_PER_BIT     # one device frame plus margin

    # 1. PING -> INFO (protocol 1, iterative engine, one core)
    await uart.send(frame(CMD_PING))
    info = await uart.wait_frame(T_INFO, 3 * frame_clocks)
    assert info[:3] == bytes([1, 0, 1]), info.hex()
    dut._log.info("INFO: protocol %d, engine %d, %d core(s)" % (info[0], info[1], info[2]))

    # 2. JOB = mainnet genesis block, three nonces before the real one
    job_id = 0x2A
    start = GENESIS_NONCE - 3
    payload = (bytes([job_id]) + struct.pack(">Q", GENESIS_TIMESTAMP) + GENESIS_PREV
               + GENESIS_MERKLE + GENESIS_COMMIT
               + struct.pack(">QQQ", GENESIS_TARGET, GENESIS_TARGET, start))
    assert len(payload) == 129
    await uart.send(frame(CMD_JOB, payload))
    ack = await uart.wait_frame(T_ACK, 3 * frame_clocks)
    assert ack[:2] == bytes([CMD_JOB, 0]), ack.hex()

    # 3. FOUND: about 135 clocks per hash, then one device frame
    found = await uart.wait_frame(T_FOUND, 3 * frame_clocks + 20 * 140)
    nonce = struct.unpack(">Q", found[1:9])[0]
    assert found[0] == job_id, found.hex()
    assert nonce == GENESIS_NONCE, nonce
    digest = hashlib.sha256(header(nonce)).hexdigest()
    assert digest == GENESIS_HASH, digest
    dut._log.info("FOUND nonce %d, sha256 %s" % (nonce, digest))
    assert int(dut.uo_out.value) & 0x03 == 0x03, "running and found outputs should be high"

    # 4. STATUS: running, hashes counted
    await uart.send(frame(CMD_STATUS))
    st = await uart.wait_frame(T_STATUS, 3 * frame_clocks)
    hashes = int.from_bytes(st[2:9], "big")
    assert st[0] == job_id and st[1] & 1 == 1 and hashes >= 4, st.hex()
    dut._log.info("STATUS: %d hashes since the job was loaded" % hashes)

    # 5. STOP
    await uart.send(frame(CMD_STOP))
    ack = await uart.wait_frame(T_ACK, 3 * frame_clocks)
    assert ack[:2] == bytes([CMD_STOP, 0]), ack.hex()
    await ClockCycles(dut.clk, 10)
    assert int(dut.uo_out.value) & 0x01 == 0, "running output should be low after STOP"

    # The bidirectional pins are not used.
    assert int(dut.uio_oe.value) == 0
