// Small synchronous FIFO for found nonces.
//
// The hash engines can produce a hit on any clock, while the host link needs
// about a millisecond to send one. The FIFO decouples the two. If it ever
// fills up (share target far too easy for the link speed) new results are
// dropped and `overflow` goes high until the next flush, so the host can tell.

module result_fifo #(
  parameter int WIDTH  = 64,
  parameter int DEPTH  = 8,                       // power of two
  parameter int ADDR_W = $clog2(DEPTH)
) (
  input  logic             clk,
  input  logic             rst_n,
  input  logic             flush,

  input  logic             push,
  input  logic [WIDTH-1:0] din,

  input  logic             pop,
  output logic [WIDTH-1:0] dout,
  output logic             empty,
  output logic             full,
  output logic             overflow
);

  logic [WIDTH-1:0] mem [0:DEPTH-1];
  logic [ADDR_W:0]  wptr;
  logic [ADDR_W:0]  rptr;

  assign empty = (wptr == rptr);
  assign full  = (wptr[ADDR_W] != rptr[ADDR_W]) && (wptr[ADDR_W-1:0] == rptr[ADDR_W-1:0]);
  assign dout  = mem[rptr[ADDR_W-1:0]];

  always_ff @(posedge clk) begin
    if (!rst_n || flush) begin
      wptr     <= '0;
      rptr     <= '0;
      overflow <= 1'b0;
    end else begin
      if (push) begin
        if (!full) wptr <= wptr + 1'b1;
        else       overflow <= 1'b1;
      end
      if (pop && !empty) rptr <= rptr + 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (push && !full) mem[wptr[ADDR_W-1:0]] <= din;
  end

endmodule
