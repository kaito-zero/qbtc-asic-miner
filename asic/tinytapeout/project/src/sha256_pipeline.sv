// QBTC-specialised, fully unrolled SHA-256 pipeline: one header hash per clock.
//
// CUDA analogy: the GPU kernel gives every thread its own nonce and runs the
// ~117 rounds one after another inside that thread. Here the 117 rounds are
// 117 physical copies of the round logic laid out in a row with a register
// after each one. Every clock a new nonce enters on the left and a finished
// hash prefix leaves on the right, so at any moment 119 different nonces are
// "in flight" - the pipeline depth plays the role of the thread count, and the
// clock frequency is the hash rate.
//
// QBTC-specific savings compared with a generic "two compressions" pipeline
// (all of them come straight from the header layout, see docs/03):
//
//   1. Block 2 starts at round 11. Rounds 0..10 only read merkle/commit bytes
//      and the high nonce word, so their result (`state11`) is a job constant.
//   2. Block 2 schedule: only words that depend on nonce_lo are registered.
//      Every other word (W0..W10, W12..W17, W19, W21, W23) is a job constant
//      and is wired in without pipeline registers.
//   3. Block 3 has a constant message, so its schedule is folded into the
//      round constants (qbtc_pkg::blk3_kw). 64 stages without any schedule
//      logic or schedule registers.
//   4. Only digest words 0 and 1 are produced (the consensus rule compares
//      hash[0..8]). The synthesis tool removes the unused half of the last
//      rounds automatically.
//   5. The nonce is not carried through the pipeline; the caller recovers it
//      by counting valid outputs.
//
// Contract: the job-static inputs must not change while valid hashes are in
// flight. The caller either drains the pipeline first (nonce_hi change) or
// asserts `flush` and discards what is inside (new job).

module sha256_pipeline (
  input  logic         clk,
  input  logic         rst_n,
  input  logic         flush,        // synchronous: invalidate everything in flight

  // ---- job-static inputs (from midstate_engine / job registers) ----
  input  logic [255:0] midstate,     // chaining value after block 1
  input  logic [255:0] state11,      // block-2 working state after rounds 0..10
  // W0..W15 of block 2. The W11 slot (nonce_lo) is replaced per hash and the
  // W14/W15 slots are the fixed padding words, so those bits are not read.
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [511:0] block2,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [31:0]  w16,
  input  logic [31:0]  w17,
  input  logic [31:0]  w19,
  input  logic [31:0]  w21,
  input  logic [31:0]  w23,

  // ---- one candidate per clock ----
  input  logic         in_valid,
  input  logic [31:0]  nonce_lo,

  // ---- result, LATENCY clocks later ----
  output logic         out_valid,
  output logic [63:0]  hash_prefix   // digest[255:192] = u64::from_be_bytes(hash[0..8])
);

  localparam int FIRST   = 11;                          // first block-2 round in the pipeline
  localparam int LATENCY = (64 - FIRST) + 1 + 64 + 1;   // 119

  // Last pipeline stage whose logic still reads the (dynamic) word W[j]:
  // W[j] feeds W[j+2], W[j+7], W[j+15] and W[j+16]; W[k] is computed in stage k-1.
  function automatic int last_need(input int j);
    begin
      if (j + 16 <= 63)      last_need = j + 15;
      else if (j + 15 <= 63) last_need = j + 14;
      else if (j + 7 <= 63)  last_need = j + 6;
      else if (j + 2 <= 63)  last_need = j + 1;
      else                   last_need = j;
    end
  endfunction

  // -------------------------------------------------------------------------
  // Job-static schedule words of block 2
  // -------------------------------------------------------------------------
  wire [31:0] wstat [0:63];
  for (genvar j = 0; j < 64; j++) begin : g_wstat
    if (j < 14 && j != 11) begin : g_hdr
      assign wstat[j] = block2[511 - 32*j -: 32];
    end else if (j == 14) begin : g_pad
      assign wstat[j] = 32'h8000_0000;   // padding bit after header byte 119
    end else if (j == 16) begin : g_w16
      assign wstat[j] = w16;
    end else if (j == 17) begin : g_w17
      assign wstat[j] = w17;
    end else if (j == 19) begin : g_w19
      assign wstat[j] = w19;
    end else if (j == 21) begin : g_w21
      assign wstat[j] = w21;
    end else if (j == 23) begin : g_w23
      assign wstat[j] = w23;
    end else begin : g_zero
      assign wstat[j] = 32'd0;           // W15 = 0; dynamic slots are never read from here
    end
  end

  // -------------------------------------------------------------------------
  // Block 2, rounds FIRST..63
  // -------------------------------------------------------------------------
  // g_b2[s].g_w[j].v is the schedule word W[j] that belongs to the hash
  // currently sitting in stage s:
  //   job constant           -> plain wire from the job registers
  //   depends on nonce_lo    -> pipeline register, but only in the stages
  //                             j..last_need(j) where something still reads it
  //   anything else          -> tied to zero and never read
  //
  // Tool note: `v` is declared at the loop-block level on purpose. Yosys 0.33
  // does not resolve hierarchical references to nets declared inside a nested
  // generate-if block (it silently creates 1-bit wires instead), so do not
  // move the declaration into the branches.
  wire [255:0] st2 [FIRST:64];
  assign st2[FIRST] = state11;

  for (genvar s = FIRST; s <= 63; s++) begin : g_b2
    for (genvar j = 0; j < 64; j++) begin : g_w
      /* verilator lint_off UNUSEDSIGNAL */
      logic [31:0] v;
      /* verilator lint_on UNUSEDSIGNAL */
      if (!qbtc_pkg::BLK2_DYN_MASK[j]) begin : g_static
        assign v = wstat[j];
      end else if (j > s || s > last_need(j)) begin : g_dead
        assign v = 32'd0;
      end else if (j == s && s == FIRST) begin : g_nonce
        assign v = nonce_lo;
      end else if (j == s) begin : g_expand
        always_ff @(posedge clk)
          v <= qbtc_pkg::sched(g_b2[s-1].g_w[j-2].v,  g_b2[s-1].g_w[j-7].v,
                               g_b2[s-1].g_w[j-15].v, g_b2[s-1].g_w[j-16].v);
      end else begin : g_carry
        always_ff @(posedge clk) v <= g_b2[s-1].g_w[j].v;
      end
    end

    logic [255:0] q_st;
    always_ff @(posedge clk)
      q_st <= qbtc_pkg::sha256_round(st2[s], qbtc_pkg::sha256_k(6'(s)) + g_w[s].v);
    assign st2[s + 1] = q_st;
  end

  // Feed-forward of block 2: chaining value for block 3.
  logic [255:0] cv2_q;
  always_ff @(posedge clk) cv2_q <= qbtc_pkg::add_state(midstate, st2[64]);

  // -------------------------------------------------------------------------
  // Block 3, rounds 0..63 with constant K+W
  // -------------------------------------------------------------------------
  wire [255:0] st3 [0:64];
  wire [63:0]  ff3 [0:64];    // chaining words a,b delayed alongside, for the final add
  assign st3[0] = cv2_q;
  assign ff3[0] = cv2_q[255:192];

  for (genvar t = 0; t < 64; t++) begin : g_b3
    logic [255:0] q_st;
    logic [63:0]  q_ff;
    always_ff @(posedge clk) begin
      q_st <= qbtc_pkg::sha256_round(st3[t], qbtc_pkg::blk3_kw(6'(t)));
      q_ff <= ff3[t];
    end
    assign st3[t + 1] = q_st;
    assign ff3[t + 1] = q_ff;
  end

  // Final feed-forward, digest words 0 and 1 only.
  always_ff @(posedge clk) begin
    hash_prefix[63:32] <= ff3[64][63:32] + st3[64][255:224];
    hash_prefix[31:0]  <= ff3[64][31:0]  + st3[64][223:192];
  end

  // -------------------------------------------------------------------------
  // Valid chain
  // -------------------------------------------------------------------------
  logic [LATENCY-1:0] vld;
  always_ff @(posedge clk) begin
    if (!rst_n || flush) vld <= '0;
    else                 vld <= {vld[LATENCY-2:0], in_valid};
  end
  assign out_valid = vld[LATENCY-1];


endmodule
