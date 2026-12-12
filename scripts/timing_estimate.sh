#!/usr/bin/env bash
# Pre-layout delay estimate of one pipeline stage with ABC's static timer,
# for both mapping recipes of scripts/synth.sh.
#
#   scripts/timing_estimate.sh <liberty file> [target period in ps, default 2000]
#
# What the number is: the longest register-to-register logic path of a single
# round stage after technology mapping, typical corner, liberty delay tables.
# What it is NOT: a sign-off number. There is no placement, no wire delay, no
# clock tree and no slow corner in it. Expect the real, routed design to be
# clearly slower; only OpenROAD/OpenSTA after place and route gives a figure
# you can base a clock frequency on.
#
# The two recipes show how much the synthesis script alone changes the
# result: the area-oriented one keeps ripple-style adders, the delay-driven
# one restructures and sizes them.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

LIB="${1:?liberty file}"
PERIOD="${2:-2000}"
OUT="asic/reports"
mkdir -p "$OUT" simulation/build/synth
LIBNAME="$(basename "$LIB" | sed -E 's/\.lib(\.gz)?$//')"
if [[ "$LIB" == *.gz ]]; then
  gunzip -kfc "$LIB" > "simulation/build/synth/$LIBNAME.lib"
  LIB="simulation/build/synth/$LIBNAME.lib"
fi
RPT="$OUT/timing_estimate__$LIBNAME.rpt"
: > "$RPT"

for recipe in area speed; do
  case "$recipe" in
    area)  ABC="-script +strash;ifraig;scorr;dc2;dretime;strash;&get,-n;&dch,-f;&nf;&put;stime,-p" ;;
    speed) ABC="-D $PERIOD -script +strash;balance;map,{D};buffer;upsize,{D};dnsize,{D};stime,-p" ;;
  esac
  for top in round_stage_const round_stage_sched; do
    log="simulation/build/synth/${top}__${LIBNAME}_${recipe}_timing.log"
    yosys -q -l "$log" -p "
      read_verilog -sv rtl/qbtc_pkg.sv bench/round_stage.sv
      hierarchy -check -top $top
      synth -flatten
      dfflibmap -liberty $LIB
      abc -liberty $LIB $ABC
      opt_clean -purge
      stat -liberty $LIB" > /dev/null
    delay="$(grep -E 'Delay = *[0-9.]+ ps' "$log" | tail -n 1 | sed -E 's/.*Delay = *([0-9.]+) ps.*/\1/' || true)"
    area="$(grep -E 'Chip area' "$log" | tail -n 1 | awk '{printf "%.0f", $NF}' || true)"
    printf '%-18s recipe=%-5s logic delay %8s ps   area incl. registers %7s um^2\n' \
      "$top" "$recipe" "${delay:-n/a}" "${area:-n/a}" | tee -a "$RPT"
  done
done
echo "# library $LIBNAME; ABC stime, pre-layout, no wire load; delay target for 'speed': $PERIOD ps; yosys $(yosys -V | cut -d' ' -f2)" >> "$RPT"
