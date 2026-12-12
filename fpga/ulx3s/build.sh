#!/usr/bin/env bash
# ULX3S bitstream with the open-source ECP5 flow.
#
#   fpga/ulx3s/build.sh [engine] [cores] [device]
#     engine  1 = pipelined (default), 0 = iterative
#     cores   number of hash cores (default 1)
#     device  85k (default) | 45k | 25k | 12k    (the LFE5U size on your board)
#
# Needs yosys, nextpnr-ecp5, ecppack (OSS CAD Suite contains all three).
# Program with:  openFPGALoader -b ulx3s build/ulx3s.bit     (or fujprog)
#
# STATUS: synthesis (the first step) was run during development and its
# resource numbers are in docs/07_fpga_plan.md. Place and route and the
# bitstream have NOT been run or tested on hardware yet.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
ENGINE="${1:-1}"; CORES="${2:-1}"; DEVICE="${3:-85k}"
OUT="$HERE/build"; mkdir -p "$OUT"
cd "$ROOT"

yosys -q -l "$OUT/synth.log" -p "
  read_verilog -sv -DQBTC_ENGINE=$ENGINE -DQBTC_CORES=$CORES $(tr '\n' ' ' < rtl/files.f) fpga/ulx3s/ulx3s_top.sv
  synth_ecp5 -top ulx3s_top -json $OUT/ulx3s.json
  tee -o $OUT/resources.rpt stat"
echo "synthesis done: $OUT/resources.rpt"

nextpnr-ecp5 --"$DEVICE" --package CABGA381 --speed 6 --json "$OUT/ulx3s.json" \
  --lpf fpga/ulx3s/ulx3s.lpf --textcfg "$OUT/ulx3s.config" --log "$OUT/pnr.log" --timing-allow-fail
grep -E "Max frequency for clock" "$OUT/pnr.log" | tail -n 1

ecppack --compress "$OUT/ulx3s.config" "$OUT/ulx3s.bit"
echo "bitstream: $OUT/ulx3s.bit"
