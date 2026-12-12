// Board wrapper: Digilent Arty A7-100T (Xilinx Artix-7, 100 MHz oscillator).
//
// Flow: Vivado (free edition supports the XC7A100T), see build.tcl.
//
// CLK_DIV2 = 1 (default) runs the miner at 50 MHz from a divide-by-two
// flip-flop through a global buffer: safe for the first bring-up. Set it to
// 0 for 100 MHz once Vivado reports positive slack at that frequency, or
// replace the divider with an MMCM for anything in between.
//
// Build-time options:  QBTC_ENGINE=0|1  QBTC_CORES=n  (Verilog defines)

`ifndef QBTC_ENGINE
`define QBTC_ENGINE 1
`endif
`ifndef QBTC_CORES
`define QBTC_CORES 1
`endif

module arty_top #(
  parameter int CLK_DIV2 = 1
) (
  input  logic       clk100,
  input  logic       ck_rst_n,      // red RESET button, active low
  input  logic       uart_txd_in,   // PC -> FPGA
  output logic       uart_rxd_out,  // FPGA -> PC
  output logic [3:0] led
);

  logic clk;

  if (CLK_DIV2 != 0) begin : g_div2
    logic div = 1'b0;
    always_ff @(posedge clk100) div <= ~div;
    BUFG u_bufg (.I(div), .O(clk));
  end else begin : g_direct
    assign clk = clk100;
  end

  logic led_running;
  logic led_found;

  miner_top #(
    .CLK_HZ     (CLK_DIV2 != 0 ? 50_000_000 : 100_000_000),
    .BAUD       (115_200),
    .NUM_CORES  (`QBTC_CORES),
    .ENGINE     (`QBTC_ENGINE),
    .FIFO_DEPTH (8)
  ) u_miner (
    .clk         (clk),
    .rst_n_in    (ck_rst_n),
    .uart_rxd    (uart_txd_in),
    .uart_txd    (uart_rxd_out),
    .led_running (led_running),
    .led_found   (led_found)
  );

  assign led = {2'b00, led_found, led_running};

endmodule
