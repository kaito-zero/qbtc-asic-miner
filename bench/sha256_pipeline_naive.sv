// Baseline for the area comparison in docs/03 - NOT used by the miner.
//
// This is what you get by chaining two generic, fully pipelined SHA-256
// compression stages with no knowledge of the QBTC header layout:
//
//   * block 2 runs all 64 rounds, starting from the midstate
//   * every stage carries the full 16-word schedule window in registers
//   * block 3's message is treated as run-time data (a module input), so its
//     schedule is computed and registered as well
//   * all eight digest words are produced
//
// It is functionally identical to sha256_pipeline.sv (checked by
// tb_sha256_pipeline with +define+NAIVE) and exists only so that the saving
// from the QBTC-specific structure can be measured instead of estimated.

module sha256_pipeline_naive (
  input  logic         clk,
  input  logic         rst_n,
  input  logic         flush,

  input  logic [255:0] midstate,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [511:0] block2,       // W11 slot is replaced by nonce_lo
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [511:0] block3,

  input  logic         in_valid,
  input  logic [31:0]  nonce_lo,

  output logic         out_valid,
  output logic [255:0] digest
);

  localparam int LATENCY = 64 + 1 + 64 + 1;   // 130

  // ---- block 2 ----
  wire [255:0] st2  [0:64];
  wire [511:0] win2 [0:64];    // window at stage t: {W[t], ..., W[t+15]}
  assign st2[0]  = midstate;
  assign win2[0] = {block2[511:160], nonce_lo, block2[127:0]};

  for (genvar t = 0; t < 64; t++) begin : g_b2
    logic [255:0] q_st;
    logic [511:0] q_win;
    always_ff @(posedge clk) begin
      q_st  <= qbtc_pkg::sha256_round(st2[t], qbtc_pkg::sha256_k(6'(t)) + win2[t][511:480]);
      q_win <= {win2[t][479:0],
                qbtc_pkg::sched(win2[t][63:32], win2[t][223:192], win2[t][479:448], win2[t][511:480])};
    end
    assign st2[t + 1]  = q_st;
    assign win2[t + 1] = q_win;
  end

  logic [255:0] cv2_q;
  always_ff @(posedge clk) cv2_q <= qbtc_pkg::add_state(midstate, st2[64]);

  // ---- block 3 ----
  wire [255:0] st3  [0:64];
  wire [511:0] win3 [0:64];
  wire [255:0] ff3  [0:64];
  assign st3[0]  = cv2_q;
  assign ff3[0]  = cv2_q;
  assign win3[0] = block3;

  for (genvar t = 0; t < 64; t++) begin : g_b3
    logic [255:0] q_st;
    logic [511:0] q_win;
    logic [255:0] q_ff;
    always_ff @(posedge clk) begin
      q_st  <= qbtc_pkg::sha256_round(st3[t], qbtc_pkg::sha256_k(6'(t)) + win3[t][511:480]);
      q_win <= {win3[t][479:0],
                qbtc_pkg::sched(win3[t][63:32], win3[t][223:192], win3[t][479:448], win3[t][511:480])};
      q_ff  <= ff3[t];
    end
    assign st3[t + 1]  = q_st;
    assign win3[t + 1] = q_win;
    assign ff3[t + 1]  = q_ff;
  end

  always_ff @(posedge clk) digest <= qbtc_pkg::add_state(ff3[64], st3[64]);

  logic [LATENCY-1:0] vld;
  always_ff @(posedge clk) begin
    if (!rst_n || flush) vld <= '0;
    else                 vld <= {vld[LATENCY-2:0], in_valid};
  end
  assign out_valid = vld[LATENCY-1];

endmodule
