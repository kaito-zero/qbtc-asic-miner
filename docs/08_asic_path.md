# 08. Routes to a real ASIC

Prices and schedules were checked on 2026-12-10 on each provider's public pages and in news articles. They change from shuttle to shuttle, so check again before applying. Areas and delays are this project's synthesis results (before place and route, `asic/reports/SUMMARY.md`).

## 1. Fabrication routes open to individuals

| Route | Process | Price | Quantity | User area | Deadline → delivery | Access |
|---|---|---|---|---|---|---|
| **Tiny Tapeout** | SKY130 (also runs GF180 and IHP shuttles) | €70 per tile, demo board extra | One shared chip (mounted on a board) | Tile about 160×100 µm, up to 8×2 = 16 tiles | about 5–6 months (TTSKY26d: closed 11/30, chips expected May 2027) | Anyone, no NDA |
| **ChipFoundry chipIgnite** | SKY130 | $14,950 per project ($500 deposit, 50% due 60 days before the deadline) | 100 QFN-packaged chips + evaluation board | Caravel user area about 10 mm² | about 5–6 months (CI2612: tape-out 12/7, delivery 2027-05-25) | Anyone |
| **wafer.space** | GF180MCU 180 nm | Full slot $7,000 (early bird) / $8,000, half $4,000 / $5,000, quarter $2,000 / $3,000 | 1,000 dies (bare die or COB) | Full-slot die 3.93×5.12 mm, 12.92 mm² core with the default pad ring | varies by run | Anyone |
| **IHP free MPW** | SG13G2 130 nm BiCMOS | Free | small quantity | small area (about 2 mm² or less recommended) | several runs a year | Open-source, non-profit designs; must pass review |
| Europractice and other commercial MPWs | various | per-mm² pricing with a minimum area | tens of chips | per contract | months | Usually need an institutional or company account; hard for individuals |

Efabless shut down in early 2025. ChipFoundry took over chipIgnite and the price went from $9,750 to $14,950. Efabless prices in older material are no longer valid.

## 2. Where this design fits

| Block | SKY130 | GF180MCU | IHP SG13G2 |
|---|---|---|---|
| Iterative mining core | 0.108 mm² / 3.69 ns | 0.303 mm² (area recipe)¹ | 0.219 mm² / 3.25 ns |
| Iterative top level (with UART) | 0.174 mm² | — | — |
| Pipelined mining core | 2.435 mm² / 3.90 ns | 8.447 mm² / 13.15 ns | 5.068 mm² / 3.30 ns |
| Pipelined top level (1 core + UART) | 2.536 mm² | — | — |

Cell area / register-to-register logic delay. The real placed area is the cell area divided by the placement density (typically 40–60%). Iterative numbers are after the 2026-12-12 storage reduction.

¹ For GF180 only the area recipe has a result: with the reduced netlist, ABC's `buffer` command crashes (segmentation fault, both Yosys 0.33 and 0.62) in the speed recipe.

| Route | What fits | Assessment |
|---|---|---|
| Tiny Tapeout 8×2 | die 1378×226 µm = 0.311 mm² | **Placed and routed [measured]**: one iterative core + UART, 70% utilization, 0 DRC violations, LVS clean, hold met in all corners, setup met at tt (about 86 MHz max), Tiny Tapeout precheck passed, chip test passed on the post-layout netlist. It fitted after the duplicated storage was removed: `asic/tinytapeout/README.md` |
| chipIgnite | One pipelined core fits with room to spare (about 5 mm² at 50% density); two is tight | Power may become the problem first (`docs/02`, section 3) |
| wafer.space full slot | One pipelined core takes 65% of the core area | Too dense to route with the default pad ring. Needs a smaller design or a custom pad ring |
| IHP free MPW | Iterative core only | The pipelined core exceeds the area |

**Hashrate intuition:** the Tiny Tapeout chip does about 0.37 MH/s at 50 MHz (134.6 clocks per hash, measured in simulation). Even at the pad limit (about 66 MHz) it is around 0.5 MH/s. A chipIgnite pipelined core, assuming 100–150 MHz after routing, gives 0.1–0.3 GH/s per chip. On wafer.space the delay is 3.4× longer, so a die does tens of MH/s, but there are 1,000 dies.

## 3. Steps from RTL to chip

In software terms this is "compile → link → package", except that every step is constrained by physics.

| Step | What it does | Software analogy | Tool (inside LibreLane) | Status |
|---|---|---|---|---|
| RTL synthesis | RTL → standard-cell netlist | Compile | Yosys + ABC | **Done** (standalone Yosys, three processes) |
| Floorplan | Die size, power grid, pin positions | Memory layout design | OpenROAD | Done for the Tiny Tapeout chip |
| Placement | Put cells into rows | Linker placing sections | OpenROAD (RePlAce) | Done for the Tiny Tapeout chip |
| CTS | Buffer tree that delivers the clock to every FF at the same moment | No direct equivalent; getting one beat to 50k FFs at once | OpenROAD (TritonCTS) | Done for the Tiny Tapeout chip |
| Routing | Real connections on metal layers | Linking | OpenROAD (FastRoute, TritonRoute) | Done for the Tiny Tapeout chip |
| STA | Every path finishes within the clock period, at slow and fast corners | Worst-case execution time over every path | OpenSTA | Done for the Tiny Tapeout chip (9 corners) |
| Power analysis | Switching-activity-based power, IR drop | Profiling | OpenSTA/OpenROAD | Tool estimate only (Tiny Tapeout chip) |
| DRC / LVS | Process design rules; layout matches schematic | Linter / checking a binary against its source | Magic, KLayout, Netgen | Done for the Tiny Tapeout chip (0 violations, match) |
| GDSII | The manufacturing drawing | Final binary | Magic/KLayout | Done for the Tiny Tapeout chip |
| Tape-out | Submit to the provider's repository, pass its checks | Release | Provider template | Not yet (Tiny Tapeout precheck passes locally) |
| Packaging | Put the die in a package and bond it | — | Included with chipIgnite and TT; your own job with wafer.space | — |
| PCB | Power, decoupling, clock, UART | — | KiCad | — |
| Power and cooling | Several amps on a 1.8 V core, heat removal | — | Depends on the power analysis | — |

Status as of 2026-12-12: every step up to GDSII has been done for the small iterative chip. For the pipelined core only synthesis has been done; its real timing, power and area will come from the remaining steps.

### Problems to expect on a first run

On the first real Tiny Tapeout run (2026-12-12), **hold violations** turned out to be the biggest of the expected problems below. There are many paths where a value moves from one flip-flop to the next through a single multiplexer (shift registers, job-register loads). To meet the default 0.1 ns hold margin, more than 4,000 delay buffers were inserted and placement failed. The fix was to repair hold right after routing, with realistic wire information (`asic/tinytapeout/README.md`, section 4).

- **Density and routing congestion.** SHA-256 rounds rotate and cross 32-bit words, which needs a lot of wiring. Start at 40% density and work up.
- **Clock tree.** 55k flip-flops. Skew eats into the margin of the 3.9 ns stage delay.
- **Hold violations.** The pipeline has many direct FF→FF paths (shift-register style), so many hold buffers go in and the area grows.
- **Job-constant wiring.** `midstate`, `block2` and `w16..w23` never change once set, but STA does not know that. If the long wires fanning out to every stage become the worst paths, add multicycle-path constraints or replicate the registers per stage.
- **Power grid.** If the core current is in the amp range, the default Caravel power grid may not be enough.

## 4. What is ready

| File | Contents | Status |
|---|---|---|
| `asic/librelane/config_iter.json` | LibreLane config to harden the iterative mining top level in SKY130 | **Draft, never run** |
| `asic/librelane/config_pipe.json` | One pipelined core | **Draft, never run** |
| `asic/tinytapeout/project/` | The complete Tiny Tapeout project (pin-standard wrapper, config, chip test) | **Placed and routed, checks pass.** Not submitted |
| `asic/reports/` | Raw synthesis reports and summary | Measured |

## 5. Recommended order

1. ~~Take the iterative top level all the way through LibreLane.~~ **Done 2026-12-12.** Placed and routed for Tiny Tapeout 8×2 tiles, with DRC/LVS and timing checks (`asic/tinytapeout/README.md`). One run took about 30 minutes on a 2-core machine.
2. Harden one `sha256_pipeline` with the same flow to get real density, clock period and power. Replace the estimates in `docs/02` with those numbers.
3. Submit the Tiny Tapeout chip to the next SKY130 shuttle (TTSKY27a, deadline expected May 2027). The layout is ready; what is left is a public repository that passes the Tiny Tapeout CI, and buying the tiles (about €1,100 + board). Once the chip arrives, the host software used for the FPGA works with it unchanged.
4. Decide on chipIgnite or wafer.space based on the results of step 2, FPGA mining results and the PoW-change risk.

## 6. Differences from commercial chips

See `docs/02`, section 5. In short: the same RTL on a leading-edge process would be thousands of times more efficient, but the cost is far beyond an individual, while a 130–180 nm shuttle is the cheapest way to get "my own working chip".
