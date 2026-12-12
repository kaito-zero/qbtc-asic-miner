# 09. Staged roadmap

Money and time for the next stage are spent only once the current stage's pass criteria are met. The stages are split so that there is a decision point wherever the cost goes up.

## Stage 0: analysis and baseline RTL ✅ (done 2026-12-10)

| Deliverable | Status |
|---|---|
| Analysis of the PoW, header and work distribution | `docs/01` |
| Reference model (reproduces the genesis checkpoint, cross-checked with the CUDA kernel math) | `model/` |
| RTL: iterative and pipelined engines, UART, multi-core top level | `rtl/` |
| Verification: two simulators, netlists, cocotb, host tests (28 tests at the time, 34 as of 2026-12-12) | `docs/05`, `docs/test_report.txt` |
| Synthesis results: SKY130 / GF180 / IHP, FPGA resources | `asic/reports/SUMMARY.md` |
| Host software (Stratum, solo) | `host/` |

## Stage 1: reproduce on your own PC (no cost, half a day)

1. Install the tools in WSL2 + Ubuntu 24.04 (`docs/06`), plus Rust (<https://rustup.rs>).
2. `bash scripts/run_tests.sh` → check that everything passes.
3. Build the CPU miner and measure its speed (`native/README.md`).
4. **Connect to a real pool** with `python host/qbtc_miner.py --native --pool <pool> --address <address>`. This is the first real check that the host software interprets the pool protocol correctly.
5. Turn real blocks from your node into vectors with `python host/fetch_vectors.py --from <height> --count 50`. This also gives the current target and network hashrate.

Pass criteria: the pool accepts at least one share. The hashes of 50 real blocks match the chain.

Time per share: the public pool code fixes the share target at "block target × 1000" (see "Note on the pool code" below). So one share takes on average `network hashrate × 0.6 s` worth of hashes. At 190 GH/s (the median estimate) that is about 114 billion hashes.

| Miner | Hashrate | Average time per share (assuming 190 GH/s) |
|---|---|---|
| Python `--sim` | 0.69 MH/s (measured) | about 46 hours |
| Rust `--native`, 2 threads | 24.8 MH/s (measured, 2-core server with SHA-NI) | about 77 minutes |
| Rust `--native`, 8 threads | about 100 MH/s (estimate, PC with SHA-NI) | about 19 minutes |

If it fails: fix `host/qbtc_host/work.py` (protocol handling). The RTL is not affected.

## Stage 2: FPGA validation (one board, about $300)

1. Put the iterative engine on an Arty A7-100T (recommended) or a board you already have (`docs/07`, section 4).
2. Validate the hardware on real pool work: with `--check-target 0x0000ffffffffffff` the board reports about one result per 65 thousand nonces and the host re-checks every one. Even one iterative core (79 MHz, about 0.59 MH/s) gives about 9 checks per second. Only real shares go to the pool.
3. Add the pipelined engine and set the clock from the Vivado timing report.
4. Run on a real pool for at least 24 hours.

Pass criteria: `hw errors` is 0, the `checked` count statistically matches `hashrate × 24 h ÷ 65,536`, and the hashrate matches `cores × clock`. Pool share acceptance is already covered in stage 1 by the same host code (one iterative core would need more than two days per share).

Also at this stage: adder structure (CSA + prefix adder), K+W pre-addition, handling of the job-constant paths. Rerun `run_tests.sh` after every change.

### Note on the pool code (qbtc-stratum-pool `5ab0d9f`, `src/stratum.rs`)

- Every connection starts with a share target of `block target × 1000` (line 79).
- There is code meant to make the target harder (multiplier ÷2) when more than 3 shares arrive in a 10-second window, and easier (multiplier ×2) when none arrive (lines 194–203).
- But the check only runs right after a share is submitted, and the counter is incremented just before it (line 193). So the "none arrived, make it easier" branch can never run, and slow miners stay fixed at ×1000.
- This cannot be fixed on the miner side. It is worth reporting to the pool developers.

## Stage 3: learn the open-source ASIC flow (no cost) ✅ iterative core done (2026-12-12)

1. ~~Install LibreLane + the sky130A PDK.~~ Done (LibreLane 3.0.17, open_pdks `8afc834`).
2. ~~Take the iterative top level to GDSII.~~ Done: a chip for Tiny Tapeout 8×2 tiles. 0 DRC violations, LVS clean, hold met in all 9 corners, setup met at the tt corner (about 86 MHz max), all 19 Tiny Tapeout precheck items pass, chip test passes on the post-layout netlist. `asic/tinytapeout/README.md`
3. Run `sha256_pipeline` or the pipelined top level through the same flow. **Not done.** At 2.4 mm² of cells it does not fit on Tiny Tapeout; it needs a chipIgnite- or wafer.space-sized die.

Pass criteria: 0 DRC/LVS violations, positive setup/hold slack. Met for the iterative chip (setup at the tt corner; at the ss corner it reaches about 44 MHz). Remaining warnings: slew violations on high-fanout signals.

## Stage 4: first real chip on Tiny Tapeout (about €1,100–1,400, 5–6 months to delivery)

1. ~~Build a reduced iterative version.~~ Done. The protocol is unchanged; removing the duplicated storage (1,536 FFs) made it fit in 8×2 tiles.
2. If useful, unroll to 2–4 rounds per clock. The current layout is at 70% utilization, so there is not much room. **Not done.**
3. Put `asic/tinytapeout/project/` in a public GitHub repository and pass the Tiny Tapeout CI (layout generation, precheck, gate-level test).
4. Buy tiles on the next SKY130 shuttle (TTSKY27a, deadline expected May 2027) and submit.

Pass criteria: the delivered chip reports the genesis nonce and produces pool shares with the same host software as the FPGA.

What it means: only 0.37 MH/s (at 50 MHz), but it proves that "a QBTC-specific ASIC really works". The chip also gives the first measured power figure (today there is only a tool estimate of 12.7–17.5 mW).

## Stage 5: pipelined chip (about $8,000–15,000) ⚠ decision point

Check before going ahead

| Question | Evidence |
|---|---|
| Are there no plans to change the PoW or header? | Ask the developers and the community. The intent behind `kmac256.rs` |
| What hashrate and power per chip do the stage-3 measurements give? | LibreLane reports |
| What is the network hashrate at that point, and what share would this hardware have? | `fetch_vectors.py` |
| Is it better than buying GPUs? | Update the table in `docs/02`, section 4 with measurements |

Route: chipIgnite (SKY130, 100 chips, packaged) or wafer.space (GF180, 1,000 dies, packaging separate).

## Stage 6: multi-chip board

Only once the chips work as planned. Hash-board PCB (power, clock distribution, SPI daisy chain), cooling, controller firmware. The host protocol gains chip addresses and SPI transport.

## Open technical work

| Item | Stage |
|---|---|
| Validation against a live pool and node (ready with `--native`) | 1 |
| Post-routing timing (FPGA, pipelined ASIC) | 2, 3 |
| Power analysis and power grid | 3 |
| Adder structure, K+W pre-addition | 2 |
| Latches/SRLs for the delay lines | 2, 3 |
| ~~Reduced Tiny Tapeout version~~ (done) / clean up slew violations on high-fanout signals | 4 |
| Gate-level and formal verification of the pipelined core | 3 |
| SPI interface, multi-chip addressing | 6 |

## Development log

| Date | Work |
|---|---|
| 2026-12-12 | Removed 1,536 FFs of duplicated storage from the iterative core (−23% area, same function) and added preemption tests. Tiny Tapeout 8×2 chip placed and routed: 0 DRC, LVS clean, hold met in all corners, setup met at tt, precheck passed, gate-level chip test passed (17.4 ms simulated in 33 minutes). All 34 tests pass. Run history in `asic/tinytapeout/README.md`, section 4 |
| 2026-12-11 | Multi-threaded Rust CPU miner (`native/softminer`, 24.8 MH/s measured with 2 threads), host options `--native` and `--check-target`, tests in `host/test_native.py`. Found the fixed share difficulty in the pool code (note under stage 2). Confirmed no changes in the upstream repository |
| 2026-12-10 | Analysis of the upstream repository (`cf2c93a`), reference model, 14 RTL modules, five testbenches + cocotb, synthesis results, host software, documentation. 28 tests pass. The tool issues found are in `docs/05`, section 4 |
