# QBTC ASIC Miner

Open-source mining hardware for **Quantum Bitcoin (QBTC)**, from RTL through an FPGA prototype to a real ASIC.

> QBTC is developed at [Q-Jack-core/quantum-btc](https://github.com/Q-Jack-core/quantum-btc). This miner implements the proof of work defined there, at reference commit [`cf2c93a`](https://github.com/Q-Jack-core/quantum-btc/commit/cf2c93a3f2ed356f55d24d92480a7bd60c3b6470) (2026-12-08).
> It is an independent community project. It is not affiliated with or endorsed by the QBTC core developers.

- Author: Kaito ([@kaito-zero](https://github.com/kaito-zero))
- Status (2026-12-12): **RTL, verification and synthesis done. Tiny Tapeout chip layout (GDS) done, not yet submitted. Not yet tested on real hardware.**

## What is done and what is not

| Item | Status |
|---|---|
| PoW analysis (single SHA-256, 120-byte header, 64-bit big-endian nonce) | Done: `docs/01` |
| Reference model | Reproduces the mainnet genesis hash from the source constants alone; matches the node's CUDA kernel math on 5,001 cases |
| RTL | Iterative engine, pipelined engine (one hash per clock), UART host link, multi-core top level |
| Simulation | All 34 tests pass on Icarus and Verilator (`docs/test_report.txt`). No missed or false hits over a 570k-nonce scan of the pipelined core. Includes job-preemption tests |
| Synthesized netlist checks | Iterative core: gate level, pass. Pipelined core: word level, pass |
| Host software | Stratum and solo mining, verified against a mock pool, a mock node, and cocotb (real host code driving the RTL) |
| CPU miner (Rust) | Multi-threaded miner that stands in for a board; matches the model exactly. 24.8 MH/s measured with 2 threads: `native/README.md` |
| Synthesis results | SKY130 / GF180MCU / IHP SG13G2, FPGA resources |
| **Live pool and node** | **Not yet tested** |
| **FPGA board** | **Not yet tested** (no board yet) |
| ASIC place and route (iterative chip for Tiny Tapeout) | **Done**: SKY130, 8×2 tiles, 0 DRC violations, LVS clean, hold met in all 9 corners, setup met at the typical corner (about 86 MHz max), Tiny Tapeout precheck passed, post-layout netlist finds the genesis nonce: `asic/tinytapeout/README.md` |
| **Chip submission, pipelined chip layout, measured power** | **Not done** (power figures are tool estimates only) |

## Key numbers

SKY130 (130 nm) standard-cell mapping, **before place and route**: `asic/reports/SUMMARY.md`

| | Cell area | Flip-flops | Register-to-register logic delay | Clocks per hash |
|---|---|---|---|---|
| Iterative mining core | 0.108 mm² | 1,951 | 3.69 ns | 135 |
| Pipelined mining core | 2.435 mm² | 55,014 | 3.90 ns | 1 |
| Reference: generic pipeline that ignores the header structure | 3.949 mm² | 106,242 | 3.84 ns | 1 |

- The pipeline that exploits the QBTC header structure uses 39.7% less cell area than the generic one.
- The delays are optimistic: no wires, no clock tree. The real clock is only known after place and route.
- Tiny Tapeout chip (one iterative core + UART, **after place and route**): 0.311 mm² die, 19,979 cells, about 370k hashes/s at 50 MHz. Power is a tool estimate of 12.7–17.5 mW assuming 5–20% data toggle rate, not a measurement: `asic/tinytapeout/README.md`
- FPGA: the iterative core routes at 79.1 MHz on an ECP5-85F. One pipelined core fills 80% of an ECP5-85F and times poorly (about 28 MHz estimated after placement). An Artix-7 100T or larger is recommended: `docs/07`

## Where to start

| Document | Contents |
|---|---|
| `docs/01_pow_analysis.md` | PoW, header and work-distribution analysis, with source references |
| `docs/02_asic_feasibility.md` | Feasibility, economics and risks. **A 130 nm shuttle chip is a proof of concept, not a source of income** |
| `docs/03_architecture.md` | Architecture options and choices, mapped to CUDA concepts |
| `docs/04_host_protocol.md` | UART protocol and host software |
| `docs/05_verification.md` | Verification log, what is not verified, tool issues |
| `docs/06_dev_environment.md` | Installation and running |
| `docs/07_fpga_plan.md` | FPGA board comparison and bring-up |
| `docs/08_asic_path.md` | Fabrication routes, prices, RTL-to-chip steps |
| `docs/09_roadmap.md` | Staged roadmap |

## Quick start (WSL2 / Linux)

```bash
sudo apt install -y build-essential git make python3 python3-pip python3-venv iverilog verilator yosys gtkwave
python3 -m venv ~/qbtc-venv && source ~/qbtc-venv/bin/activate && pip install cocotb pyserial

make test                                 # full verification suite (about 10 minutes)
python3 host/test_host.py                 # host tests only
cargo build --release --manifest-path native/softminer/Cargo.toml       # build the Rust CPU miner
python3 host/qbtc_miner.py --native --pool HOST:PORT --address qbtc1...  # connect to a pool without hardware
```

`make test` runs `bash scripts/run_tests.sh`; every `make` target is a thin wrapper around a script in `scripts/`.

## Layout

```
rtl/          synthesizable SystemVerilog (files.f gives the compile order)
testbench/    five self-checking testbenches + cocotb
model/        reference model (Python), CPU harness for the node's CUDA kernel math
native/       multi-threaded CPU miner (Rust), same protocol as the hardware
scripts/      vector generation, test runner, synthesis, netlist simulation, report collection
simulation/   test vectors (regenerated from a fixed seed), build and log output
host/         host software and its tests
bench/        modules for area/delay comparison only (not part of the miner)
fpga/         board wrappers, constraints, build scripts, resource and placement reports
asic/         synthesis reports (reports), draft LibreLane configs (librelane),
              the Tiny Tapeout chip project and its layout results (tinytapeout: GDS/OASIS, signoff reports)
docs/         documentation
```

## Things to know

- A nonce reported by the chip is a candidate. The host always re-hashes it before submitting.
- The header layout lives in one place, `rtl/qbtc_header.sv`. If the consensus rules change, an FPGA can be reprogrammed but an ASIC becomes useless. The node source still contains an unused KMAC hash, apparently meant to set QBTC apart from SHA-256 ASICs (`docs/01`, section 8).
- Files marked "draft" or "not run" (`asic/librelane`, `fpga/arty_a7/build.tcl`) have never been run. `asic/tinytapeout` was taken through place and route on 2026-12-12.
- Profitability numbers in this repository are inputs for your own judgment, not investment advice.

## License

MIT, see `LICENSE`. QBTC itself (Q-Jack-core/quantum-btc) is also MIT licensed. This repository does not include any of its code; the CUDA cross-check reads the upstream source at build time from a path you provide (`QBTC_UPSTREAM`).
