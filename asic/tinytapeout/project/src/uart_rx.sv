// UART receiver, 8N1, LSB first. One `valid` pulse per received byte.
// Bytes with a bad stop bit are dropped.

module uart_rx #(
  parameter int CLKS_PER_BIT = 434          // clock frequency / baud rate, >= 4
) (
  input  logic       clk,
  input  logic       rst_n,
  input  logic       rx,                    // asynchronous serial input
  output logic [7:0] data,
  output logic       valid
);

  localparam int CNT_W = $clog2(CLKS_PER_BIT + 1);

  localparam logic [1:0] S_IDLE = 2'd0, S_START = 2'd1, S_DATA = 2'd2, S_STOP = 2'd3;

  // Two-flop synchroniser for the asynchronous input.
  logic rx_meta, rx_sync;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rx_meta <= 1'b1;
      rx_sync <= 1'b1;
    end else begin
      rx_meta <= rx;
      rx_sync <= rx_meta;
    end
  end

  logic [1:0]       fsm;
  logic [CNT_W-1:0] cnt;
  logic [2:0]       bit_idx;
  logic [7:0]       shreg;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fsm     <= S_IDLE;
      cnt     <= '0;
      bit_idx <= 3'd0;
      valid   <= 1'b0;
    end else begin
      valid <= 1'b0;
      case (fsm)
        S_IDLE: begin
          cnt <= '0;
          if (!rx_sync) fsm <= S_START;
        end

        // Wait half a bit and confirm the start bit is still low.
        S_START: begin
          if (cnt == CNT_W'(CLKS_PER_BIT / 2 - 1)) begin
            cnt     <= '0;
            bit_idx <= 3'd0;
            fsm     <= rx_sync ? S_IDLE : S_DATA;
          end else begin
            cnt <= cnt + 1'b1;
          end
        end

        // Sample each data bit in its middle.
        S_DATA: begin
          if (cnt == CNT_W'(CLKS_PER_BIT - 1)) begin
            cnt     <= '0;
            shreg   <= {rx_sync, shreg[7:1]};
            bit_idx <= bit_idx + 3'd1;
            if (bit_idx == 3'd7) fsm <= S_STOP;
          end else begin
            cnt <= cnt + 1'b1;
          end
        end

        S_STOP: begin
          if (cnt == CNT_W'(CLKS_PER_BIT - 1)) begin
            cnt   <= '0;
            data  <= shreg;
            valid <= rx_sync;               // stop bit must be high
            fsm   <= S_IDLE;
          end else begin
            cnt <= cnt + 1'b1;
          end
        end

        default: fsm <= S_IDLE;
      endcase
    end
  end

endmodule
