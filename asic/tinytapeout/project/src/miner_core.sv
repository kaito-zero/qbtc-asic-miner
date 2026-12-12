// QBTC miner core, pipelined engine: one hash per clock.
//
// header fields in  ->  [job regs] -> qbtc_header -> midstate_engine (once per job)
//                                                  -> sha256_pipeline (every clock)
//                                                  -> target_comparator -> found nonce out
//
// CUDA analogy: this module is `qbtc_cuda_mine_on()` plus the kernel. The
// "launch" (precompute for a fixed nonce_hi, then sweep nonce_lo) is the same
// split the GPU code uses; the difference is that the sweep never stops for a
// host round trip - when nonce_lo wraps, the core drains, bumps nonce_hi,
// re-runs the 66-cycle precompute and continues by itself.
//
// The interface is identical to miner_core_iter.sv so that miner_top can pick
// either engine.

module miner_core #(
  parameter int HASH_CNT_W = 48
) (
  input  logic         clk,
  input  logic         rst_n,

  // ---- job control ----
  input  logic         job_load,          // pulse: sample all job_* inputs and start
  input  logic         job_stop,          // pulse: stop and discard work in flight
  input  logic [63:0]  job_timestamp,
  input  logic [255:0] job_prev_hash,
  input  logic [255:0] job_merkle_root,
  input  logic [255:0] job_commit_root,
  input  logic [63:0]  job_hdr_target,    // header field, part of the hashed data
  input  logic [63:0]  job_cmp_target,    // threshold the hash prefix is compared with
  input  logic [63:0]  job_start_nonce,

  // ---- results ----
  output logic         found_valid,       // pulse
  output logic [63:0]  found_nonce,

  // ---- status ----
  output logic         running,
  output logic         hash_tick,         // pulse per completed hash
  output logic [HASH_CNT_W-1:0] hash_count
);

  // Pipeline depth (must match sha256_pipeline) plus the comparator stage and
  // one cycle of margin: how long to wait before nonce_hi may change.
  localparam int PIPE_LATENCY = 119;
  localparam int DRAIN_CYCLES = PIPE_LATENCY + 2;

  localparam logic [2:0] S_IDLE = 3'd0, S_PRE = 3'd1, S_RUN = 3'd2,
                         S_DRAIN = 3'd3, S_HI = 3'd4;

  logic [2:0] fsm;

  // ---- job registers ----
  logic [63:0]  timestamp_q;
  logic [255:0] prev_hash_q;
  logic [255:0] merkle_root_q;
  logic [255:0] commit_root_q;
  logic [63:0]  hdr_target_q;
  logic [63:0]  cmp_target_q;
  logic [31:0]  nonce_hi_q;

  always_ff @(posedge clk) begin
    if (job_load) begin
      timestamp_q   <= job_timestamp;
      prev_hash_q   <= job_prev_hash;
      merkle_root_q <= job_merkle_root;
      commit_root_q <= job_commit_root;
      hdr_target_q  <= job_hdr_target;
      cmp_target_q  <= job_cmp_target;
    end
  end

  // ---- header -> message blocks ----
  logic [511:0] block1;
  logic [511:0] block2;
  logic [511:0] block3_unused;

  qbtc_header u_header (
    .timestamp          (timestamp_q),
    .previous_hash      (prev_hash_q),
    .merkle_root        (merkle_root_q),
    .commit_merkle_root (commit_root_q),
    .nonce              ({nonce_hi_q, 32'd0}),
    .target             (hdr_target_q),
    .block1             (block1),
    .block2             (block2),
    .block3             (block3_unused)
  );

  // ---- per-job precompute ----
  logic         pre_start;
  logic         pre_restart;
  logic         pre_ready;
  logic [255:0] midstate;
  logic [255:0] state11;
  logic [31:0]  w16, w17, w19, w21, w23;

  midstate_engine u_pre (
    .clk        (clk),
    .rst_n      (rst_n),
    .start      (pre_start),
    .restart_hi (pre_restart),
    .block1     (block1),
    .block2     (block2),
    .ready      (pre_ready),
    .midstate   (midstate),
    .state11    (state11),
    .w16        (w16),
    .w17        (w17),
    .w19        (w19),
    .w21        (w21),
    .w23        (w23)
  );

  // ---- nonce sweep ----
  logic        in_valid;
  logic [31:0] nonce_lo;
  logic        nonce_last;

  assign in_valid = (fsm == S_RUN);

  nonce_generator #(.WIDTH(32)) u_nonce (
    .clk        (clk),
    .load       (job_load),
    .load_value (job_start_nonce[31:0]),
    .enable     (in_valid),
    .nonce      (nonce_lo),
    .last       (nonce_last)
  );

  // ---- hash pipeline ----
  logic        pipe_flush;
  logic        pipe_valid;
  logic [63:0] pipe_prefix;

  sha256_pipeline u_pipe (
    .clk         (clk),
    .rst_n       (rst_n),
    .flush       (pipe_flush),
    .midstate    (midstate),
    .state11     (state11),
    .block2      (block2),
    .w16         (w16),
    .w17         (w17),
    .w19         (w19),
    .w21         (w21),
    .w23         (w23),
    .in_valid    (in_valid),
    .nonce_lo    (nonce_lo),
    .out_valid   (pipe_valid),
    .hash_prefix (pipe_prefix)
  );

  // The nonce is not piped through 119 stages. Results leave in the order the
  // candidates went in, so a second counter that advances on every valid
  // output always equals the nonce of the hash at the pipeline exit.
  logic        res_valid;
  logic [31:0] tail_lo;
  logic        tail_last_unused;

  assign res_valid = pipe_valid && !pipe_flush;

  nonce_generator #(.WIDTH(32)) u_tail (
    .clk        (clk),
    .load       (job_load),
    .load_value (job_start_nonce[31:0]),
    .enable     (res_valid),
    .nonce      (tail_lo),
    .last       (tail_last_unused)
  );

  // ---- proof-of-work check ----
  logic        hit;
  logic [63:0] hit_nonce;

  target_comparator #(.TAG_W(64)) u_cmp (
    .clk         (clk),
    .rst_n       (rst_n),
    .in_valid    (res_valid),
    .hash_prefix (pipe_prefix),
    .in_tag      ({nonce_hi_q, tail_lo}),
    .target      (cmp_target_q),
    .hit         (hit),
    .hit_tag     (hit_nonce)
  );

  // A hit that was registered in the very cycle a new job arrived belongs to
  // the old job and is dropped.
  assign found_valid = hit && !pipe_flush;
  assign found_nonce = hit_nonce;

  // ---- control ----
  logic [7:0] drain_cnt;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fsm         <= S_IDLE;
      pre_start   <= 1'b0;
      pre_restart <= 1'b0;
      pipe_flush  <= 1'b0;
      drain_cnt   <= 8'd0;
      nonce_hi_q  <= 32'd0;
    end else begin
      pre_start   <= 1'b0;
      pre_restart <= 1'b0;
      pipe_flush  <= 1'b0;

      if (job_load) begin
        nonce_hi_q <= job_start_nonce[63:32];
        pre_start  <= 1'b1;
        pipe_flush <= 1'b1;
        fsm        <= S_PRE;
      end else if (job_stop) begin
        pipe_flush <= 1'b1;
        fsm        <= S_IDLE;
      end else begin
        case (fsm)
          S_PRE: begin
            if (pre_ready && !pre_start) fsm <= S_RUN;
          end

          S_RUN: begin
            if (nonce_last) begin           // 0xFFFF_FFFF is being issued right now
              drain_cnt <= 8'd0;
              fsm       <= S_DRAIN;
            end
          end

          S_DRAIN: begin
            drain_cnt <= drain_cnt + 8'd1;
            if (drain_cnt == 8'(DRAIN_CYCLES - 1)) begin
              nonce_hi_q  <= nonce_hi_q + 32'd1;
              pre_restart <= 1'b1;
              fsm         <= S_HI;
            end
          end

          S_HI: begin
            if (pre_ready && !pre_restart) fsm <= S_RUN;
          end

          default: ;                        // S_IDLE: wait for job_load
        endcase
      end
    end
  end

  assign running   = (fsm != S_IDLE);
  assign hash_tick = res_valid;

  always_ff @(posedge clk) begin
    if (!rst_n || job_load) hash_count <= '0;
    else if (res_valid)     hash_count <= hash_count + 1'b1;
  end

endmodule
