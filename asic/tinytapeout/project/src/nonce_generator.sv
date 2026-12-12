// Nonce counter.
//
// CUDA analogy: the GPU kernel derives each thread's nonce from
// `start + threadIdx`. In the pipelined core there is exactly one new
// candidate per clock, so the "thread index" is simply a counter that
// advances whenever a candidate is accepted.
//
// WIDTH = 32 for the pipelined engine (it sweeps the low nonce word; the high
// word is a job constant that miner_core bumps when `last` was consumed).
// WIDTH = 64 for the iterative engine.

module nonce_generator #(
  parameter int WIDTH = 32
) (
  input  logic             clk,
  input  logic             load,        // synchronous load, has priority
  input  logic [WIDTH-1:0] load_value,
  input  logic             enable,      // advance by one
  output logic [WIDTH-1:0] nonce,
  output logic             last         // nonce is all ones: the next step wraps to zero
);

  always_ff @(posedge clk) begin
    if (load)        nonce <= load_value;
    else if (enable) nonce <= nonce + 1'b1;
  end

  assign last = &nonce;

endmodule
