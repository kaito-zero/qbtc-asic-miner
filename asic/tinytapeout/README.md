# QBTC mining chip for Tiny Tapeout (SKY130, 8×2 tiles)

A **placed-and-routed layout (GDS)** of a QBTC-specific chip: one iterative SHA-256 core plus a UART host link. The goal is not mining performance. It is the cheapest possible proof that "a dedicated chip that takes a QBTC header and finds the winning nonce works in silicon".

![Full layout](layout_overview.png)

1,378 µm wide × 226 µm high. Below is a close-up of the left part (cell rows and wiring).

![Layout close-up](layout_detail.png)

## 1. Results

LibreLane 3.0.17, SKY130A (open_pdks `8afc834`), Tiny Tapeout `ttsky27a` template. The numbers in this table are **real post-layout results**, except power, which is a tool estimate based on assumptions (section 1.3).

| Item | Value |
|---|---|
| Die | 1378.16 × 225.76 µm = 0.311 mm² (Tiny Tapeout 8×2 tiles, the largest size on this shuttle) |
| Cells | 19,979 (excluding fill and tap cells), 3,427 flip-flops |
| Placement utilization | 70.3% (LibreLane; 64.9% by Tiny Tapeout's statistics) |
| Wire length | 567 mm (metal 1–4) |
| Design rule check (Magic DRC) | **0 violations** |
| Layout vs schematic (Netgen LVS) | **Match** ("Circuits match uniquely") |
| Routing DRC / antenna | 0 violations / 0 violations |
| Hold timing (all 9 corners) | **0 violations**, worst slack +0.034 ns (ff corner) |
| Setup timing, tt (25°C, 1.80 V) | +8.37 ns at a 20 ns period → about 86 MHz max |
| Setup timing, ss (100°C, 1.60 V) | −2.53 ns → about 44 MHz max under these conditions |
| Setup timing, ff (−40°C, 1.95 V) | +12.4 ns |
| Hash speed | 134.6 clocks per hash (measured in RTL simulation) → about 370k hashes/s at 50 MHz |

### 1.1 Signoff criteria

LibreLane's default signoff checks setup at the typical (tt) corner and hold at all 9 corners. By these criteria the flow finished without errors ("Flow complete").

The slow corner (ss) does not make 50 MHz. That corner means a hot chip at low voltage, the worst case. At room temperature there is plenty of margin at 50 MHz; to be safe, run the clock at 40 MHz instead. The UART baud rate scales with the clock and becomes 92,166 baud.

### 1.2 Remaining warnings (not part of signoff, listed for completeness)

- **Slew violations:** 288 at the tt corner, 2,721 at the ss corner (limit 0.75 ns). Control signals with fanouts of hundreds to a thousand, such as the job-load signal, get slow edges through their buffer trees. Timing analysis accounts for these slow edges, so the setup slacks above are valid. Fixing them means denser buffer trees (post-routing design repair) or splitting the fanout in RTL.
- **20 max-capacitance and 243 max-fanout violations:** same cause.
- **Hold slack of +0.034 ns at the ff corner:** passes, but it is small.

### 1.3 Power (tool estimate, not a measurement)

| Assumption | 50 MHz, tt corner |
|---|---|
| Flow default (no data toggling, clock only) | 11.1 mW |
| Data signals toggle 5% per clock | 12.7 mW |
| 10% | 14.3 mW |
| 20% | 17.5 mW |

The flow report's default includes no data toggling, so it is a lower bound. Clock power is large because every flip-flop is clocked every cycle, including those that only hold a value, like the job registers (no clock gating). The rest of the chip (pads, Tiny Tapeout shared circuitry) is not included.

## 2. Verification

| Check | Result |
|---|---|
| Chip-level test, RTL (`test/test.py`, cocotb + Icarus) | Pass. Over the UART: PING → INFO, genesis block job → nonce 6759977 reported (hash `00000039ed2593…` matches) → STATUS → STOP |
| Same test, post-layout gate-level netlist (`make GATES=yes`, SKY130 cell models) | **Pass.** INFO → FOUND nonce 6759977 (hash matches) → STATUS 866 hashes (same as RTL) → STOP. 17.4 ms simulated in 33 minutes. `results/gl_test.log` |
| Tiny Tapeout precheck | **All 19 items pass** (Magic DRC, KLayout FEOL/BEOL, grid, pins, boundary, power pins, forbidden layers, cell names and more). `results/precheck/` |
| Full project test suite (`scripts/run_tests.sh`) | **All 34 tests pass** (`docs/test_report.txt`) |
| Synthesized netlist simulation (`scripts/gls.sh iterative`, Yosys generic gates) | Pass (normal + preemption) |
| Preemption test (a new job arriving in 10 different states of the core) | Pass. A variant with the restart connection deliberately broken fails, which shows the test really exercises that path |

## 3. Design changes made to fit (2026-12-12)

The first design did not fit in 8×2 tiles (0.222 mm² synthesized, placement failed). 70% of the area was storage (flip-flops and the multiplexers in front of them), and some values were stored twice. Only the duplication was removed; behaviour is unchanged.

| Change | Flip-flops saved |
|---|---|
| Removed the input staging registers between the iterative core and the SHA core; the SHA core captures its inputs when it starts anyway | 768 |
| Removed the SHA core's copy of the chaining value (`HOLD_CV=0`); in the iterative engine the input stays constant for the whole computation, so it can be read again | 256 |
| Removed the copy of block 1 (timestamp, previous hash, first part of the Merkle root); the midstate computation starts in the very clock a new job arrives (new `restart` input on the SHA core) | 512 |

Flip-flops went from 4,962 to 3,427 and synthesized area from 0.222 to 0.171 mm² (−23%). The pipelined engine used on FPGAs is unchanged.

## 4. Layout configuration (`project/src/config.json`)

Changes from the Tiny Tapeout defaults, and why.

| Setting | Value | Reason |
|---|---|---|
| `PL_RESIZER_HOLD_SLACK_MARGIN` | 0.1 → 0.0 | Meeting a 0.1 ns hold margin at placement inserted more than 4,000 delay buffers and ran out of space, while there was only one real violation |
| `RUN_POST_GRT_RESIZER_TIMING` | on | Repair hold right after global routing, with realistic wire information |
| `GRT_RESIZER_HOLD_SLACK_MARGIN` | 0.05 → 0.08 | With a 0.02 margin, 33 hold violations (worst −0.023 ns) remained at the ff corner after detailed routing. The extra margin absorbs the change from detailed routing |
| `EXTRA_EXCLUDED_CELLS` | three delay-cell types excluded | Slow delay cells were used as fanout buffers and cost about 6 ns on the worst ss path alone |

Run history. Each row is one full run.

| Run | Design / settings | Result |
|---|---|---|
| d80 | Original design, 80% placement density | Failed: no room for buffers after clock-tree synthesis (detailed placement failure) |
| d65 | Reduced design, 65% density | Failed: 4,313 hold buffers pushed utilization to 79%, detailed placement failed at diode insertion |
| h05 | Placement hold margin 0.05 (run up to the hold repair step only) | 3,604 hold buffers, still too many, so the margin went to 0 |
| h0 | Placement hold margin 0 | Completed. 114 hold buffers. 84 hold violations at ff, setup −3.2 ns at ss |
| x1 | Delay cells excluded + post-routing hold repair (margin 0.02) | Completed. 33 hold violations at ff |
| **x2** | Post-routing hold margin 0.08 | **Completed, signoff clean (final).** 4,050 hold buffers after routing |

## 5. How to rebuild

The easiest way is to put the `project/` folder in its own public GitHub repository. Tiny Tapeout's GitHub Actions run layout generation, the precheck and the gate-level test automatically, with the same LibreLane 3.0.17.

To run it yourself on Linux (including WSL2):

1. Install LibreLane 3.0.17 with Nix. With the FOSSi binary cache (`nix-cache.fossi-foundation.org`) the prebuilt OpenROAD, Magic and KLayout (about 830 MiB) are simply downloaded.
2. Get SKY130 PDK `8afc834` with `ciel enable --pdk-family sky130 8afc8346a57fe1ab7934ba5a6056ea8b43078e71`.
3. Run from this folder:

```bash
cd asic/tinytapeout/project
git clone https://github.com/TinyTapeout/tt-support-tools tt
pip install -r tt/requirements.txt
./tt/tt_tool.py --create-user-config --pdk sky130A
librelane --pdk-root ~/.ciel --run-tag wokwi --force-run-dir runs/wokwi src/config_merged.json
./tt/tt_tool.py --create-tt-submission --pdk sky130A     # creates tt_submission/
export PDK_ROOT=~/.ciel
cp runs/wokwi/final/pnl/tt_um_kaito_qbtc_miner.pnl.v test/gate_level_netlist.v
cd test && make && make GATES=yes PLUSARGS=+nodump      # RTL / gate-level test
```

If your network blocks GitHub archive downloads, you can override the Nix flake inputs with git URLs of the same commits (`--override-input`) and download the PDK release files directly (`--manual-pdk`).

The RTL in `rtl/` is the original; `project/src/` holds copies. After changing the RTL, copy it over with `asic/tinytapeout/sync_rtl.sh`. `scripts/run_tests.sh` checks that the copies are up to date.

## 6. Not done yet / next steps

- **Not submitted yet.** Remaining steps:
  1. Put `project/` in its own public GitHub repository (Tiny Tapeout builds from the repository root).
  2. Optionally rename the module `tt_um_kaito_qbtc_miner` to include the GitHub username, the recommended way to keep top-module names unique on a shuttle.
  3. Buy 8×2 tiles for the SKY130 shuttle (TTSKY27a, deadline expected May 2027) at app.tinytapeout.com and submit. On 2026-12-10 a tile cost €70 (€1,120 for 16 tiles); check the price at submission time.
- **Measured power and the real maximum clock** are only known once the chip arrives.

## 7. Files

| Path | Contents |
|---|---|
| `project/` | The complete Tiny Tapeout project (info.yaml, src/, test/, docs/, .github/) |
| `project/src/config.json` | Layout configuration (section 4) |
| `project/test/test.py` | UART chip test (shared by RTL and gate-level runs) |
| `layout/tt_um_kaito_qbtc_miner.oas` | Layout in the submission format (OASIS) |
| `layout/tt_um_kaito_qbtc_miner.gds.gz` | GDSII layout (compressed) |
| `layout/tt_um_kaito_qbtc_miner.v` | Post-layout gate-level netlist (with power pins) |
| `layout/tt_um_kaito_qbtc_miner.lef` | Macro outline and pins |
| `results/metrics.json` | All final LibreLane metrics |
| `results/sta/` | Per-corner timing and power reports (first part) |
| `results/signoff/` | Magic DRC and Netgen LVS reports |
| `results/precheck/` | Tiny Tapeout precheck results (`results.md`) |
| `results/gl_test.log` | Gate-level chip test log |
| `layout_overview.png`, `layout_detail.png` | Layout images |
| `sync_rtl.sh` | Copies and checks `rtl/` → `project/src/` |

## Run log

| Time (KST, UTC+9) | Run | Result |
|---|---|---|
| 12-12 01:18–01:50 | Final LibreLane run x2 | Flow complete. Numbers in section 1 |
| 12-12 01:55–02:02 | Tiny Tapeout precheck (tt-support-tools `a329b99`, sky130A) | All 19 items pass |
| 12-12 01:51–02:24 | Gate-level chip test (x2 netlist, cocotb 2.1.0 + Icarus 12.0) | Pass. 1 test, 17,439,380 ns simulated, 1,975 s wall time |
| 12-12 02:06 | `scripts/gls.sh iterative` (Yosys generic gates, normal + preemption) | Pass (40 / 40 hits) |
| 12-12 02:09 | `scripts/gls.sh pipeline` (word level, normal + preemption) | Pass (40 / 40 hits) |
| 12-12 02:13–02:27 | `scripts/run_tests.sh`, full mode | 34 passed, 0 failed, 0 skipped |
