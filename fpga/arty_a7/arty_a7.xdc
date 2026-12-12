## Arty A7-100T constraints (pin names follow Digilent's Arty-A7-100-Master.xdc).
## VERIFY against Digilent's master file for your board revision.

set_property -dict {PACKAGE_PIN E3  IOSTANDARD LVCMOS33} [get_ports clk100]
create_clock -name sys_clk -period 10.000 [get_ports clk100]

## Divide-by-two clock used when CLK_DIV2 = 1 (remove if CLK_DIV2 = 0).
create_generated_clock -name clk_div2 -source [get_ports clk100] -divide_by 2 \
    [get_pins -hier -filter {NAME =~ *g_div2.div_reg/Q}]

set_property -dict {PACKAGE_PIN C2  IOSTANDARD LVCMOS33} [get_ports ck_rst_n]

## USB-UART bridge. Digilent names the nets from the bridge's point of view.
set_property -dict {PACKAGE_PIN A9  IOSTANDARD LVCMOS33} [get_ports uart_txd_in]
set_property -dict {PACKAGE_PIN D10 IOSTANDARD LVCMOS33} [get_ports uart_rxd_out]

set_property -dict {PACKAGE_PIN H5  IOSTANDARD LVCMOS33} [get_ports {led[0]}]
set_property -dict {PACKAGE_PIN J5  IOSTANDARD LVCMOS33} [get_ports {led[1]}]
set_property -dict {PACKAGE_PIN T9  IOSTANDARD LVCMOS33} [get_ports {led[2]}]
set_property -dict {PACKAGE_PIN T10 IOSTANDARD LVCMOS33} [get_ports {led[3]}]

set_false_path -from [get_ports ck_rst_n]
set_false_path -from [get_ports uart_txd_in]
set_false_path -to   [get_ports {uart_rxd_out led[*]}]

set_property CFGBVS VCCO [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]
