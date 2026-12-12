// QBTC miner core, iterative engine: one SHA-256 round per clock.
//
// This is the smallest possible QBTC miner: a single copy of the round logic
// is reused for everything.
//
//   once per job : midstate = compress(IV, block1)
//   per nonce    : cv2      = compress(midstate, block2(nonce))
//                  digest   = compress(cv2, block3)
//                  hit      = digest[255:192] <= cmp_target
//
// CUDA analogy: this is the CPU miner's `CpuPowHasher` (src/miner.rs) - cache
// the first block, then two compressions per nonce - with the loop unrolled in
// time instead of in space. About 135 clocks per hash, so it is ~135x slower
// than the pipelined core at the same clock, but also far smaller. It is the
// engine for tiny demonstration ASICs and the reference the pipeline is
// cross-checked against in simulation.
//
// Same port list as miner_core.sv. Job inputs are only sampled while
// job_load is high.
//
// Storage is kept to what the hash really needs, because flip-flops are most
// of this core's area:
//   * block 1 (timestamp, previous hash, merkle root bits 255..64) is never
//     stored: the midstate compression is (re)started in the job_load cycle
//     itself, straight from the job inputs.
//   * the SHA-256 core is fed through a multiplexer chosen by the state
//     machine instead of through staging registers, and it keeps no copy of
//     its chaining value (HOLD_CV = 0): every value it reads is held stable
//     here for the whole compression (IV, midstate_q, or its own digest).

module miner_core_iter #(
  parameter int HASH_CNT_W = 48
) (
  input  logic         clk,
  input  logic         rst_n,

  input  logic         job_load,
  input  logic         job_stop,
  input  logic [63:0]  job_timestamp,
  input  logic [255:0] job_prev_hash,
  input  logic [255:0] job_merkle_root,
  input  logic [255:0] job_commit_root,
  input  logic [63:0]  job_hdr_target,
  input  logic [63:0]  job_cmp_target,
  input  logic [63:0]  job_start_nonce,

  output logic         found_valid,
  output logic [63:0]  found_nonce,

  output logic         running,
  output logic         hash_tick,
  output logic [HASH_CNT_W-1:0] hash_count
);

  localparam logic [2:0] S_IDLE = 3'd0, S_MID = 3'd2,
                         S_B2_GO = 3'd3, S_B2 = 3'd4, S_B3 = 3'd5;

  logic [2:0] fsm;

  // Only the block-2 fields are kept for the life of the job.
  logic [63:0]  merkle_tail_q;     // merkle_root[63:0] = block 2 words W0..W1
  logic [255:0] commit_root_q;
  logic [63:0]  hdr_target_q;
  logic [63:0]  cmp_target_q;

  always_ff @(posedge clk) begin
    if (job_load) begin
      merkle_tail_q <= job_merkle_root[63:0];
      commit_root_q <= job_commit_root;
      hdr_target_q  <= job_hdr_target;
      cmp_target_q  <= job_cmp_target;
    end
  end

  logic        nonce_step;
  logic [63:0] nonce_q;
  logic        nonce_last_unused;

  nonce_generator #(.WIDTH(64)) u_nonce (
    .clk        (clk),
    .load       (job_load),
    .load_value (job_start_nonce),
    .enable     (nonce_step),
    .nonce      (nonce_q),
    .last       (nonce_last_unused)
  );

  // block1 comes straight from the job inputs (only used while job_load is
  // high); block2 from the stored fields and the running nonce.
  logic [511:0] block1;
  logic [511:0] block2;
  logic [511:0] block3;

  qbtc_header u_header (
    .timestamp          (job_timestamp),
    .previous_hash      (job_prev_hash),
    .merkle_root        ({job_merkle_root[255:64], merkle_tail_q}),
    .commit_merkle_root (commit_root_q),
    .nonce              (nonce_q),
    .target             (hdr_target_q),
    .block1             (block1),
    .block2             (block2),
    .block3             (block3)
  );

  logic         core_start;
  logic [255:0] core_cv;
  logic [511:0] core_block;
  logic         core_busy_unused;
  logic         core_done;
  logic [255:0] core_digest;
  logic         tap_valid_unused;
  logic [5:0]   tap_round_unused;
  logic [255:0] tap_state_unused;
  logic [31:0]  tap_w_unused;

  logic [255:0] midstate_q;

  // Input multiplexer of the SHA-256 core. core_start is registered, so in
  // the cycle the core samples its inputs, fsm already names the compression
  // that is starting; the same selection then holds until that one is done.
  always_comb begin
    core_cv    = qbtc_pkg::SHA256_IV;     // midstate compression (S_MID)
    core_block = block2;
    if (job_load) begin
      core_block = block1;
    end else begin
      case (fsm)
        S_B2: core_cv = midstate_q;
        S_B3: begin
          core_cv    = core_digest;       // cv2, held in the core's digest register
          core_block = block3;
        end
        default: ;
      endcase
    end
  end

  sha256_core #(.HOLD_CV(1'b0)) u_core (
    .clk       (clk),
    .rst_n     (rst_n),
    .start     (core_start),
    .restart   (job_load),
    .cv_in     (core_cv),
    .block_in  (core_block),
    .busy      (core_busy_unused),
    .done      (core_done),
    .digest    (core_digest),
    .tap_valid (tap_valid_unused),
    .tap_round (tap_round_unused),
    .tap_state (tap_state_unused),
    .tap_w     (tap_w_unused)
  );

  logic digest_valid;
  assign digest_valid = (fsm == S_B3) && core_done && !job_load && !job_stop;

  target_comparator #(.TAG_W(64)) u_cmp (
    .clk         (clk),
    .rst_n       (rst_n),
    .in_valid    (digest_valid),
    .hash_prefix (core_digest[255:192]),
    .in_tag      (nonce_q),
    .target      (cmp_target_q),
    .hit         (found_valid),
    .hit_tag     (found_nonce)
  );

  assign nonce_step = digest_valid;
  assign hash_tick  = digest_valid;
  assign running    = (fsm != S_IDLE);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fsm        <= S_IDLE;
      core_start <= 1'b0;
    end else begin
      core_start <= 1'b0;

      if (job_load) begin
        fsm <= S_MID;                        // the core restarts on block1 now
      end else if (job_stop) begin
        fsm <= S_IDLE;
      end else begin
        case (fsm)
          S_MID: begin
            if (core_done) begin
              midstate_q <= core_digest;
              fsm        <= S_B2_GO;
            end
          end

          S_B2_GO: begin                     // the core is idle here
            core_start <= 1'b1;
            fsm        <= S_B2;
          end

          S_B2: begin
            if (core_done) begin
              core_start <= 1'b1;
              fsm        <= S_B3;
            end
          end

          S_B3: begin
            if (core_done) fsm <= S_B2_GO;   // compare + nonce step happen via digest_valid
          end

          default: ;                         // S_IDLE
        endcase
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n || job_load) hash_count <= '0;
    else if (digest_valid)  hash_count <= hash_count + 1'b1;
  end

endmodule
