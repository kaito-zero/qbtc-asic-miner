#!/usr/bin/env bash
# FPGA resource estimate with Yosys only (no place and route, no timing).
#
#   scripts/fpga_resources.sh ecp5|xilinx <engine 0|1> [cores]
#
# Writes fpga/reports/<family>_engine<e>_cores<n>.rpt with the LUT / flip-flop /
# carry counts after technology mapping. Whether the design *fits and meets
# timing* is only known after place and route (fpga/ulx3s/build.sh, Vivado).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
FAMILY="${1:?ecp5|xilinx}"; ENGINE="${2:?engine}"; CORES="${3:-1}"
OUT=fpga/reports; mkdir -p "$OUT" simulation/build/synth
NAME="${FAMILY}_engine${ENGINE}_cores${CORES}"
FILES="$(tr '\n' ' ' < rtl/files.f)"
case "$FAMILY" in
  ecp5)   TOPFILE=fpga/ulx3s/ulx3s_top.sv;  CMD="synth_ecp5 -top ulx3s_top" ;;
  xilinx) TOPFILE=fpga/arty_a7/arty_top.sv; CMD="synth_xilinx -family xc7 -top arty_top -flatten" ;;
  *) echo "family must be ecp5 or xilinx" >&2; exit 2 ;;
esac
START=$(date +%s)
yosys -q -l "simulation/build/synth/fpga_$NAME.log" -p "
  read_verilog -sv -DQBTC_ENGINE=$ENGINE -DQBTC_CORES=$CORES $FILES $TOPFILE
  $CMD
  tee -o $OUT/$NAME.rpt stat" > /dev/null
echo "# yosys $(yosys -V | cut -d' ' -f2), $CMD, engine=$ENGINE cores=$CORES, $(( $(date +%s) - START )) s" >> "$OUT/$NAME.rpt"
echo "report: $OUT/$NAME.rpt"
