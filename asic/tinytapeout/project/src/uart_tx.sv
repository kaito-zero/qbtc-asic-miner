// UART transmitter, 8N1, LSB first. A byte is accepted when valid && ready.

module uart_tx #(
  parameter int CLKS_PER_BIT = 434          // clock frequency / baud rate
) (
  input  logic       clk,
  input  logic       rst_n,
  input  logic [7:0] data,
  input  logic       valid,
  output logic       ready,
  output logic       tx
);

  localparam int CNT_W = $clog2(CLKS_PER_BIT + 1);

  logic [CNT_W-1:0] cnt;
  logic [3:0]       bits_left;              // 0 = idle
  logic [9:0]       shreg;                  // {stop, data[7:0], start}

  assign ready = (bits_left == 4'd0);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cnt       <= '0;
      bits_left <= 4'd0;
      shreg     <= 10'h3FF;
      tx        <= 1'b1;
    end else if (ready) begin
      tx <= 1'b1;
      if (valid) begin
        shreg     <= {1'b1, data, 1'b0};
        bits_left <= 4'd10;
        cnt       <= '0;
      end
    end else begin
      tx <= shreg[0];
      if (cnt == CNT_W'(CLKS_PER_BIT - 1)) begin
        cnt       <= '0;
        shreg     <= {1'b1, shreg[9:1]};
        bits_left <= bits_left - 4'd1;
      end else begin
        cnt <= cnt + 1'b1;
      end
    end
  end

endmodule
