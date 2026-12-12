// ASIC hardening wrapper: pipelined engine, one core, UART host link.
module qbtc_asic_pipe (
  input  logic clk,
  input  logic rst_n,
  input  logic uart_rxd,
  output logic uart_txd,
  output logic led_running,
  output logic led_found
);
  miner_top #(
    .CLK_HZ     (100_000_000),
    .BAUD       (115_200),
    .NUM_CORES  (1),
    .ENGINE     (1),
    .FIFO_DEPTH (4)
  ) u_miner (
    .clk(clk), .rst_n_in(rst_n), .uart_rxd(uart_rxd), .uart_txd(uart_txd),
    .led_running(led_running), .led_found(led_found));
endmodule
