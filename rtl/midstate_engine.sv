// Per-job precompute for the pipelined hasher.
//
// CUDA analogy: this is `build_params()` from qbtc_sha256_miner.cu. The GPU
// version runs on the host CPU once per kernel launch; here a small state
// machine does the same work on-chip once per job (and once more every time
// the low nonce word wraps), so the host only has to send the header.
//
// What is produced (all constant while the low 32 nonce bits are swept):
//   midstate  chaining value after block 1 (bytes 0..63 of the header)
//   state11   working state of the block-2 compression after rounds 0..10.
//             Rounds 0..9 only read merkle/commit bytes, round 10 reads the
//             high nonce word, so none of them depends on nonce_lo.
//   w16,w17,w19,w21,w23
//             the expanded schedule words of block 2 that do not depend on
//             W11 (nonce_lo). See BLK2_DYN_MASK in qbtc_pkg.
//
// Implementation: two passes of the iterative core. Pass 1 hashes block 1.
// Pass 2 runs block 2 and simply captures the taps; its own digest is
// discarded, and the value of W11 during that pass is irrelevant because none
// of the captured values depends on it.
//
// Cost: 2 x 66 cycles per job, 66 cycles per nonce_lo wrap. Compared to the
// 2^32 hashes between wraps this is noise.

module midstate_engine (
  input  logic         clk,
  input  logic         rst_n,

  input  logic         start,        // pulse: new job, run both passes
  input  logic         restart_hi,   // pulse: nonce_hi changed, redo pass 2 only
  input  logic [511:0] block1,
  input  logic [511:0] block2,       // nonce_hi must be valid, nonce_lo is ignored

  output logic         ready,        // outputs valid (level); cleared by start/restart_hi
  output logic [255:0] midstate,
  output logic [255:0] state11,
  output logic [31:0]  w16,
  output logic [31:0]  w17,
  output logic [31:0]  w19,
  output logic [31:0]  w21,
  output logic [31:0]  w23
);

  localparam logic [1:0] S_IDLE = 2'd0, S_PASS1 = 2'd1, S_PASS2 = 2'd2;

  logic [1:0]   fsm;
  logic         core_start;
  logic [255:0] core_cv;
  logic [511:0] core_block;
  logic         core_busy;
  logic         core_done;
  logic [255:0] core_digest;
  logic         tap_valid;
  logic [5:0]   tap_round;
  logic [255:0] tap_state;
  logic [31:0]  tap_w;

  sha256_core u_core (
    .clk       (clk),
    .rst_n     (rst_n),
    .start     (core_start),
    .restart   (1'b0),
    .cv_in     (core_cv),
    .block_in  (core_block),
    .busy      (core_busy),
    .done      (core_done),
    .digest    (core_digest),
    .tap_valid (tap_valid),
    .tap_round (tap_round),
    .tap_state (tap_state),
    .tap_w     (tap_w)
  );

  // A request that arrives while the core is still busy with an older one is
  // remembered and served as soon as the core is idle again.
  logic pend_full;
  logic pend_hi;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fsm        <= S_IDLE;
      ready      <= 1'b0;
      core_start <= 1'b0;
      pend_full  <= 1'b0;
      pend_hi    <= 1'b0;
    end else begin
      core_start <= 1'b0;

      if (start) begin
        pend_full <= 1'b1;
        pend_hi   <= 1'b0;
        ready     <= 1'b0;
      end else if (restart_hi) begin
        if (!pend_full) pend_hi <= 1'b1;
        ready <= 1'b0;
      end

      case (fsm)
        S_IDLE: begin
          if (!core_busy && !core_start) begin
            if (pend_full && !start) begin
              pend_full  <= 1'b0;
              core_cv    <= qbtc_pkg::SHA256_IV;
              core_block <= block1;
              core_start <= 1'b1;
              fsm        <= S_PASS1;
            end else if (pend_hi && !start && !restart_hi) begin
              pend_hi    <= 1'b0;
              core_cv    <= midstate;
              core_block <= block2;
              core_start <= 1'b1;
              fsm        <= S_PASS2;
            end
          end
        end

        S_PASS1: begin
          if (core_done) begin
            midstate   <= core_digest;
            core_cv    <= core_digest;
            core_block <= block2;
            core_start <= 1'b1;
            fsm        <= S_PASS2;
          end
        end

        S_PASS2: begin
          if (tap_valid) begin
            if (tap_round == 6'd11) state11 <= tap_state;
            if (tap_round == 6'd16) w16 <= tap_w;
            if (tap_round == 6'd17) w17 <= tap_w;
            if (tap_round == 6'd19) w19 <= tap_w;
            if (tap_round == 6'd21) w21 <= tap_w;
            if (tap_round == 6'd23) w23 <= tap_w;
          end
          if (core_done) begin
            // Results are only published if no newer request superseded them.
            if (!pend_full && !pend_hi && !start && !restart_hi) ready <= 1'b1;
            fsm <= S_IDLE;
          end
        end

        default: fsm <= S_IDLE;
      endcase
    end
  end

endmodule
