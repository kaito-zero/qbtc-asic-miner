// Tiny Tapeout top level of the QBTC miner (SKY130, 8x2 tiles).
//
// One iterative hash core (miner_core_iter, ~135 clocks per hash) behind the
// UART host link of rtl/host_uart.sv. Pins follow the Tiny Tapeout UART
// convention, option 1 (tinytapeout.com/specs/pinouts): ui_in[3] = RX into the
// chip, uo_out[4] = TX out of the chip, as used by the demo board's RP2040.
//
// The UART divider is CLK_HZ / BAUD = 434 clocks per bit. At the 50 MHz of
// info.yaml that is 115200 baud; at any other clock the baud rate scales with
// the clock (baud = f_clk / 434).
//
// The RTL files in this directory are copies of ../../../rtl (the single
// source of truth); test/test.py exercises the whole chip through the UART.

`default_nettype none

module tt_um_kaito_qbtc_miner (
  input  wire [7:0] ui_in,     // dedicated inputs
  output wire [7:0] uo_out,    // dedicated outputs
  input  wire [7:0] uio_in,    // bidirectional: input path
  output wire [7:0] uio_out,   // bidirectional: output path
  output wire [7:0] uio_oe,    // bidirectional: output enable (1 = output)
  input  wire       ena,       // high while the design is selected
  input  wire       clk,
  input  wire       rst_n
);

  wire uart_txd;
  wire led_running;
  wire led_found;

  miner_top #(
    .CLK_HZ     (50_000_000),  // nominal project clock (info.yaml clock_hz)
    .BAUD       (115_200),
    .NUM_CORES  (1),
    .ENGINE     (0),           // iterative engine
    .FIFO_DEPTH (2)
  ) u_miner (
    .clk         (clk),
    .rst_n_in    (rst_n),
    .uart_rxd    (ui_in[3]),
    .uart_txd    (uart_txd),
    .led_running (led_running),
    .led_found   (led_found)
  );

  // uo_out[4] = UART TX, uo_out[1] = found, uo_out[0] = running
  assign uo_out  = {3'b000, uart_txd, 2'b00, led_found, led_running};
  assign uio_out = 8'h00;
  assign uio_oe  = 8'h00;

  // Unused inputs.
  wire _unused = &{ena, uio_in, ui_in[7:4], ui_in[2:0], 1'b0};

endmodule

`default_nettype wire
