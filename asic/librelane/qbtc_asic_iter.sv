// ASIC hardening wrapper: iterative engine, one core, UART host link.
// Fixes the parameters so that the flow configuration stays trivial.
module qbtc_asic_iter (
  input  logic clk,
  input  logic rst_n,
  input  logic uart_rxd,
  output logic uart_txd,
  output logic led_running,
  output logic led_found
);
  miner_top #(
    .CLK_HZ     (50_000_000),
    .BAUD       (115_200),
    .NUM_CORES  (1),
    .ENGINE     (0),
    .FIFO_DEPTH (4)
  ) u_miner (
    .clk(clk), .rst_n_in(rst_n), .uart_rxd(uart_rxd), .uart_txd(uart_txd),
    .led_running(led_running), .led_found(led_found));
endmodule
