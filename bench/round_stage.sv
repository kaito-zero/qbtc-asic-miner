// Timing probes for scripts/timing_estimate.sh - NOT used by the miner.
//
// Each module is one pipeline stage cut out of sha256_pipeline.sv with
// registers on both sides, so that a synthesis tool reports the delay of
// exactly one register-to-register path of the real design.

// Block-3 stage: one round with a constant K+W (the most common stage: 64 of 117).
module round_stage_const #(
  parameter int T = 21
) (
  input  logic         clk,
  input  logic [255:0] d,
  output logic [255:0] q
);
  logic [255:0] r_in;
  always_ff @(posedge clk) begin
    r_in <= d;
    q    <= qbtc_pkg::sha256_round(r_in, qbtc_pkg::blk3_kw(6'(T)));
  end
endmodule

// Block-2 stage: one round with a registered schedule word, plus the
// expansion of the next schedule word (the worst stage of the pipeline).
module round_stage_sched #(
  parameter int T = 40
) (
  input  logic         clk,
  input  logic [255:0] d,
  input  logic [31:0]  w_t,
  input  logic [31:0]  w_m2,
  input  logic [31:0]  w_m7,
  input  logic [31:0]  w_m15,
  input  logic [31:0]  w_m16,
  output logic [255:0] q,
  output logic [31:0]  w_next
);
  logic [255:0] r_in;
  logic [31:0]  r_w, r_m2, r_m7, r_m15, r_m16;
  always_ff @(posedge clk) begin
    r_in   <= d;
    r_w    <= w_t;
    r_m2   <= w_m2;
    r_m7   <= w_m7;
    r_m15  <= w_m15;
    r_m16  <= w_m16;
    q      <= qbtc_pkg::sha256_round(r_in, qbtc_pkg::sha256_k(6'(T)) + r_w);
    w_next <= qbtc_pkg::sched(r_m2, r_m7, r_m15, r_m16);
  end
endmodule
