# 07. FPGA prototype plan

The goal is to run the same RTL on an FPGA and earn shares on a real pool before building an ASIC. An FPGA is a "reprogrammable chip", so a design error costs almost nothing.

## 1. Measurements so far

Yosys 0.33 synthesis results (`fpga/reports/*.rpt`) and nextpnr-ecp5 0.6 place-and-route results (`fpga/reports/ecp5_place_route.rpt`).

| Build | ECP5 (LUT4) | Xilinx 7 series (LUT6) |
|---|---|---|
| Iterative top, 1 core | LUT 3,558 / FF 4,837 | LUT 2,897 / FF 4,841 |
| Pipelined top, 1 core | LUT 66,816 / FF 56,365 | LUT 46,371 / FF 39,057 + SRL 2,240 |

- The ECP5 LUT count is `LUT4 + 2 × carry cells` (one carry cell takes two LUTs of a slice).
- The Xilinx LUT count is the sum of LUT1–6 primitives before packing; Vivado's actual usage will be slightly lower.
- Why Xilinx uses fewer FFs: the delay lines (64-bit chaining values × 64 stages and so on) merge into shift-register LUTs.

**Place and route (ECP5 LFE5U-85F, speed grade 6)**

| Build | Utilization | Result |
|---|---|---|
| Iterative, 1 core | LUT 4%, FF 5% | **79.1 MHz** (fully routed). At 135 clocks per hash, about 0.59 MH/s |
| Pipelined, 1 core | LUT 80%, FF 67% | **28.4 MHz** estimated after placement. Routing did not converge within a 40-minute limit and was stopped (about 40k overused wires left) |

What the pipelined result says

- **The ECP5-85F is too small for this core.** At 80% utilization, placement spreads out and routing congests. Compare the iterative core at 79 MHz on the same chip. For reference, the iterative core's post-placement estimate was 62.7 MHz and it reached 79.1 MHz after routing, so the pipelined core may end up somewhat better than 28 MHz once routed.
- ECP5 synthesis turns multi-input additions into chains of carry chains, 4–5 in a row per round. Writing 3:2 compression (CSA) directly in RTL to reduce this to two chains is the first FPGA optimization.
- The slow paths are concentrated in a fraction of the endpoints (per the slack histogram, most endpoints are under 4 ns). It may be the wiring that fans the job constants out to every stage. The next run should enable path reports to confirm this.

## 2. Boards an individual can buy

Prices as searched on 2026-12-10; they vary by seller. "Pipelined cores" compares the synthesis numbers above with the board's LUT count; **whether timing is met is only known after place and route for that board.** Hashrate is `cores × achieved clock (MHz)` MH/s.

| Board | FPGA | LUT / FF | Price | Tools | Pipelined cores | Assessment |
|---|---|---|---|---|---|---|
| Sipeed Tang Nano 9K class | Gowin GW1NR-9 | 8,640 LUT4 / 6,480 FF | low tens of dollars (not checked) | Gowin EDA (free), partial open-source support | 0 (iterative only) | Cheapest entry board. Enough to validate the UART and host software |
| **Radiona ULX3S 85F** | Lattice ECP5 LFE5U-85F | 83,640 LUT4 / 83,640 FF | around €200 (sellers range $145–257) | **Fully open source** (Yosys + nextpnr) | 1 (80%, poor timing, see above) | Easiest flow, but too small for this core |
| **Digilent Arty A7-100T** | Xilinx XC7A100T | 63,400 LUT6 / 126,800 FF | $299 (DigiKey list price, $258–311 by seller) | Free Vivado edition | 1 (73% before packing) | **Recommended starting point.** Well documented, and 28 nm is faster than ECP5 |
| Sipeed Tang Mega 138K | Gowin GW5AST-138 (22 nm) | 138,240 LUT4 | launch price $119 for the module, $195 with the Pro Dock; current prices vary widely | Gowin EDA | 2 by LUT count | Most capacity for the money. Free-tool coverage and open-source support need checking |
| Kintex-7 325T board (Chinese core board) | Xilinx XC7K325T | 203,800 LUT6 / 407,600 FF | $316–379 (2025 auction and listing prices) | Covered by the free Vivado edition as of December 2026 (all 7-series devices); openXC7 also possible | 4 by LUT count | Best capacity and speed. Chips may be recycled and documentation is poor |

Power: one FPGA board is expected to draw a few watts, but this has not been measured. Measure it with a USB power meter once a board arrives.

Reality check against GPUs: a GTX 1060 does 785 MH/s. Beating it with one FPGA would take four cores running near 200 MHz on a Kintex-class part. **The point of the FPGA stage is real-hardware validation before an ASIC, not hashrate.**

## 3. Files ready

| File | Contents | Status |
|---|---|---|
| `fpga/ulx3s/ulx3s_top.sv`, `ulx3s.lpf`, `build.sh` | ULX3S wrapper, pins, open-source build | Run through synthesis and placement. Bitstream generation and board operation not yet checked |
| `fpga/arty_a7/arty_top.sv`, `arty_a7.xdc`, `build.tcl` | Arty A7-100T wrapper, pins, Vivado script | Yosys synthesis checked only. **Vivado not run** |
| `host/qbtc_miner.py` | Host software | Verified with the soft miner and the mock pool/node |

Pin names follow each board's official constraint file. They can differ between board revisions, so compare against the official file before programming.

## 4. Bring-up order

1. **Start with the iterative engine,** at the board's own clock (ULX3S 25 MHz, Arty 50 MHz). It is small and has plenty of timing margin.
   - Before running `python host/qbtc_miner.py --port <port> ...`, check that PING gets an INFO reply.
   - Send the genesis job and check that nonce 6759977 comes back (the same scenario as `tb_miner_top` in simulation).
2. **Pipelined engine at a low clock.** Repeat the same checks. In pool mode, check that shares come in and that `hw errors` stays at 0.
3. **Raise the clock** with the PLL up to the maximum frequency in the place-and-route report. Going beyond the report produces `hw errors`; back off 10–15% from that point.
4. **Add cores.** Increase `QBTC_CORES` and rebuild. The top level splits the nonce space between cores.
5. **Network.** A local node or test setup first, then a pool.

## 5. Optimizations for the FPGA stage

| Item | Why |
|---|---|
| CSA (3:2 compression) to get two carry chains per round | The suspected main cause of the ECP5 result above |
| Multicycle constraints or per-stage replication for the job constants | Removes wiring that crosses the whole chip |
| K+W pre-addition, round retiming | Shorter worst path |
| Per-board PLL | Clock matched to the achieved frequency |

All of these help the ASIC as well. Measure on the FPGA first, then carry them over.
