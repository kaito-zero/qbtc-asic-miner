## How it works

This is the proof-of-work hash engine of Quantum Bitcoin (QBTC). QBTC's proof
of work is a single SHA-256 over a 120-byte block header (not Bitcoin's
double SHA-256):

    timestamp(8) | previous_hash(32) | merkle_root(32) | commit_merkle_root(32) | nonce(8) | target(8)

all big-endian. A header is valid when the first 8 bytes of its hash, read as a
big-endian 64-bit number, are less than or equal to the target.

The 120 bytes are three SHA-256 blocks. The first one does not depend on the
nonce, so the chip compresses it once per job (the "midstate"); every nonce
then costs two compressions: block 2 (which holds the nonce) and block 3 (a
constant padding block). One SHA-256 round is computed per clock by a single
shared round circuit, so a hash takes about 135 clocks: about 370,000 hashes
per second at 50 MHz.

The host sends a job over the UART: the header fields, the target that goes
into the header, the (usually easier) target a result must meet to be
reported, and a start nonce. The chip counts up from the start nonce and sends
back every nonce whose hash prefix meets the report target. The host re-hashes
each reported nonce before it uses it, so the chip is never trusted blindly.

Frames (CRC8 polynomial 0x07 over everything after the start byte):

| Direction   | Frame                                             |
|-------------|---------------------------------------------------|
| host → chip | `0x51` CMD payload CRC8                           |
| chip → host | `0x71` TYPE 9 payload bytes CRC8 (always 12 bytes) |

| CMD  | Name   | Payload                                                                                                    | Answer |
|------|--------|------------------------------------------------------------------------------------------------------------|--------|
| 0x01 | JOB    | job id (1), timestamp (8), previous hash (32), merkle root (32), commit root (32), header target (8), report target (8), start nonce (8) | ACK |
| 0x02 | STOP   | -                                                                                                          | ACK |
| 0x03 | STATUS | -                                                                                                          | STATUS |
| 0x04 | PING   | -                                                                                                          | INFO |

| TYPE | Name   | Payload                                                     |
|------|--------|-------------------------------------------------------------|
| 0x81 | FOUND  | job id, nonce (8, big-endian)                               |
| 0x82 | STATUS | job id, flags (bit 0 running, bit 1 result lost), hash count (7) |
| 0x83 | ACK    | command, status (0 ok, 1 bad CRC, 2 unknown command)        |
| 0x84 | INFO   | protocol version (1), engine (0 = iterative), cores (1)     |

A new JOB (or STOP) replaces the running job at once; results of the old job
that have not been sent yet are dropped.

## How to test

1. Set the project clock to 50 MHz. The UART runs at 115200 baud 8N1 at that
   clock; at any other clock the baud rate scales with it
   (baud = clock / 434).
2. Connect a USB-UART bridge (for example the RP2040 on the demo board) to
   ui_in[3] (chip RX) and uo_out[4] (chip TX).
3. Send PING (`51 04 1C`): the chip answers INFO
   (`71 84 01 00 01 00 00 00 00 00 00 8D`).
4. Send the QBTC mainnet genesis block as a job, starting a few nonces before
   6759977: the chip reports nonce 6759977, whose SHA-256 is
   `00000039ed259365a978de048e4c3d22a75e07573035e00ef4d0f1ea1b934402`.
   `test/test.py` does exactly this and is a complete reference for the frames.
5. For real mining, the host program of the project (`host/qbtc_miner.py`)
   connects the chip to a QBTC Stratum pool or node.

Outputs: uo_out[0] is high while a job runs; uo_out[1] goes high with the
first result of a job and is cleared by the next job.

## External hardware

A USB-UART bridge (the RP2040 on the Tiny Tapeout demo board can act as one)
and a computer running the host program.
