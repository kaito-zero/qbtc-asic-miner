# Vivado batch build for the Arty A7-100T.
#
#   vivado -mode batch -source fpga/arty_a7/build.tcl -tclargs <engine> <cores>
#
# Run from the repository root. Output: fpga/arty_a7/build/arty_top.bit plus
# utilisation and timing reports.
#
# STATUS: this script has NOT been run - no Vivado in the development
# environment. Treat it as a starting point and read the timing report
# (WNS must be >= 0) before trusting any hash rate.
set engine [expr {[llength $argv] > 0 ? [lindex $argv 0] : 1}]
set cores  [expr {[llength $argv] > 1 ? [lindex $argv 1] : 1}]
set out fpga/arty_a7/build
file mkdir $out

set fh [open rtl/files.f r]
set files [split [string trim [read $fh]] "\n"]
close $fh
read_verilog -sv {*}$files fpga/arty_a7/arty_top.sv
read_xdc fpga/arty_a7/arty_a7.xdc

synth_design -top arty_top -part xc7a100tcsg324-1 \
    -verilog_define QBTC_ENGINE=$engine -verilog_define QBTC_CORES=$cores
report_utilization -file $out/utilization_synth.rpt
opt_design
place_design
phys_opt_design
route_design
report_utilization    -file $out/utilization.rpt
report_timing_summary -file $out/timing.rpt
write_bitstream -force $out/arty_top.bit
