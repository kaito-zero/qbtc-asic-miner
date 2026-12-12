// Board wrapper: Radiona ULX3S (Lattice ECP5, 25 MHz oscillator, FT231X USB-UART).
//
// Open-source flow: Yosys (synth_ecp5) + nextpnr-ecp5 + ecppack, see build.sh.
//
// The miner runs directly from the 25 MHz board clock in this first version:
// no PLL, nothing vendor specific, timing is easy to meet. 25 MHz means
// 25 MH/s per pipelined core. Once nextpnr reports the achievable frequency,
// add a PLL (generate it with `ecppll -i 25 -o <MHz> -f pll.v`) and change
// CLK_HZ accordingly.
//
// Build-time options:  -DQBTC_ENGINE=0|1  -DQBTC_CORES=n

`ifndef QBTC_ENGINE
`define QBTC_ENGINE 1
`endif
`ifndef QBTC_CORES
`define QBTC_CORES 1
`endif

module ulx3s_top (
  input  logic       clk_25mhz,
  input  logic       ftdi_txd,     // PC -> FPGA
  output logic       ftdi_rxd,     // FPGA -> PC
  input  logic [0:0] btn,          // btn[0] = PWR button, active low: used as reset
  output logic [7:0] led,
  output logic       wifi_gpio0    // must stay high or the ESP32 takes over the board
);

  logic led_running;
  logic led_found;

  miner_top #(
    .CLK_HZ     (25_000_000),
    .BAUD       (115_200),
    .NUM_CORES  (`QBTC_CORES),
    .ENGINE     (`QBTC_ENGINE),
    .FIFO_DEPTH (8)
  ) u_miner (
    .clk         (clk_25mhz),
    .rst_n_in    (btn[0]),
    .uart_rxd    (ftdi_txd),
    .uart_txd    (ftdi_rxd),
    .led_running (led_running),
    .led_found   (led_found)
  );

  assign led        = {6'b000000, led_found, led_running};
  assign wifi_gpio0 = 1'b1;

endmodule
