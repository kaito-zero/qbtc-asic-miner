#!/usr/bin/env bash
# Yosys synthesis of one module, with a cell/area report.
#
#   scripts/synth.sh <top> generic            technology-independent gate counts
#   scripts/synth.sh <top> <liberty file>     map to a standard-cell library
#
# Optional environment:
#   RECIPE=area|speed          ABC mapping recipe (liberty runs only, default: area)
#                                area  - Yosys' usual area-oriented script
#                                speed - delay-driven mapping + buffering/gate sizing
#   PERIOD=2000                delay target in ps handed to ABC for RECIPE=speed
#   CHPARAM="NAME=VALUE ..."   override top-level parameters
#   TAG=name                   report name suffix
#   NETLIST=path.v             also write the mapped netlist (for gate-level simulation)
#   EXTRA_SV="file.sv ..."     additional source files (e.g. bench/ modules)
#
# Reports go to asic/reports/<top>[_TAG]__<lib>[_speed].rpt. These are PRE-LAYOUT
# numbers: cell area only, no wires, no clock tree, no placement utilisation.
# The delay line comes from ABC's static timer (typical corner, no wire load):
# it shows how the recipes compare, it is not a sign-off frequency.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TOP="${1:?top module}"
LIB="${2:-generic}"
FILES="$(tr '\n' ' ' < rtl/files.f) ${EXTRA_SV:-}"
OUT="${REPORT_DIR:-asic/reports}"
mkdir -p "$OUT" simulation/build/synth

if [ "$LIB" = "generic" ]; then
  LIBNAME="generic"
else
  LIBNAME="$(basename "$LIB" | sed -E 's/\.lib(\.gz)?$//')"
  if [[ "$LIB" == *.gz ]]; then
    gunzip -kfc "$LIB" > "simulation/build/synth/$LIBNAME.lib"
    LIB="simulation/build/synth/$LIBNAME.lib"
  fi
fi

RECIPE="${RECIPE:-area}"
PERIOD="${PERIOD:-2000}"
case "$RECIPE" in
  area)  ABC_ARGS="-script +strash;ifraig;scorr;dc2;dretime;strash;&get,-n;&dch,-f;&nf;&put;stime,-p"; SUFFIX="" ;;
  speed) ABC_ARGS="-D $PERIOD -script +strash;balance;map,{D};buffer;upsize,{D};dnsize,{D};stime,-p"; SUFFIX="_speed" ;;
  *) echo "RECIPE must be area or speed" >&2; exit 2 ;;
esac
[ "$LIB" = "generic" ] && SUFFIX=""

NAME="${TOP}${TAG:+_$TAG}__${LIBNAME}${SUFFIX}"
YS="simulation/build/synth/$NAME.ys"
LOG="simulation/build/synth/$NAME.log"

{
  echo "read_verilog -sv $FILES"
  # Parameters have to be applied while the hierarchy is elaborated.
  HIER="hierarchy -check -top $TOP"
  for kv in ${CHPARAM:-}; do HIER="$HIER -chparam ${kv%%=*} ${kv#*=}"; done
  echo "$HIER"
  echo "synth -flatten"
  if [ "$LIB" != "generic" ]; then
    echo "dfflibmap -liberty $LIB"
    echo "abc -liberty $LIB $ABC_ARGS"
    echo "opt_clean -purge"
    echo "tee -o $OUT/$NAME.rpt stat -liberty $LIB"
  else
    echo "opt_clean -purge"
    echo "tee -o $OUT/$NAME.rpt stat"
  fi
  if [ -n "${NETLIST:-}" ]; then
    echo "write_verilog -noattr -noexpr $NETLIST"
  fi
} > "$YS"

START=$(date +%s)
yosys -q -l "$LOG" -s "$YS" > /dev/null
END=$(date +%s)

if grep -qiE "^ERROR|Warning: Identifier .* is implicitly declared" "$LOG"; then
  echo "synthesis log contains errors or implicit declarations: $LOG" >&2
  exit 1
fi
if [ "$LIB" != "generic" ]; then
  DELAY="$(grep -E 'Delay = *[0-9.]+ ps' "$LOG" | tail -n 1 | sed -E 's/.*Delay = *([0-9.]+) ps.*/\1/' || true)"
  echo "# longest register-to-register logic delay (ABC stime, pre-layout, no wire load): ${DELAY:-n/a} ps" >> "$OUT/$NAME.rpt"
  grep -E 'Start-point|End-point' "$LOG" | tail -n 2 | sed 's/^ABC: /# /' >> "$OUT/$NAME.rpt" || true
  echo "# recipe=$RECIPE${SUFFIX:+ (delay target $PERIOD ps)}" >> "$OUT/$NAME.rpt"
fi
echo "# yosys $(yosys -V | cut -d' ' -f2), top=$TOP lib=$LIBNAME params='${CHPARAM:-}', $((END - START)) s" >> "$OUT/$NAME.rpt"
echo "report: $OUT/$NAME.rpt ($((END - START)) s)"
