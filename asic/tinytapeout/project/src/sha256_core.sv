// Iterative SHA-256 compression function: one round per clock.
//
// CUDA/CPU analogy: this is `host_transform()` from the node's CUDA file (or
// sha2::compress256 in Rust) turned into a state machine. Where software runs
// a 64-iteration loop, hardware keeps one copy of the round logic and lets the
// clock be the loop counter.
//
// Timing: `start` is sampled when idle. 64 round cycles follow, then one cycle
// for the feed-forward addition; `done` pulses for one cycle together with a
// valid `digest` (66 clock edges from start to done).
//
// Taps: during round t the module exposes the working state *before* round t
// and the schedule word W[t]. The per-job precompute (midstate_engine.sv) uses
// these to capture partial results without any extra datapath.
//
// restart: like start, but also accepted while busy - the running compression
// is abandoned (no done pulse) and the new one begins. The iterative miner
// uses it to begin the midstate of a new job in the job_load cycle itself.
//
// HOLD_CV = 1: cv_in is copied at start and only needs to be valid then.
// HOLD_CV = 0: no copy (256 flip-flops less); cv_in is read again for the
// feed-forward, so the caller must hold it stable until done.

module sha256_core #(
  parameter bit HOLD_CV = 1'b1
) (
  input  logic         clk,
  input  logic         rst_n,

  input  logic         start,      // pulse, ignored while busy
  input  logic         restart,    // pulse, accepted even while busy (aborts)
  input  logic [255:0] cv_in,      // chaining value {a..h}
  input  logic [511:0] block_in,   // message block {W0..W15}

  output logic         busy,
  output logic         done,       // 1-cycle pulse, digest valid
  output logic [255:0] digest,     // cv_in + 64 rounds (feed-forward applied)

  output logic         tap_valid,  // a round is being evaluated this cycle
  output logic [5:0]   tap_round,  // its index t
  output logic [255:0] tap_state,  // working state before round t
  output logic [31:0]  tap_w       // W[t]
);

  localparam logic [1:0] S_IDLE = 2'd0, S_ROUND = 2'd1, S_FINAL = 2'd2;

  logic [1:0]   fsm;
  logic [5:0]   t;
  logic [255:0] st;     // working variables a..h
  logic [255:0] cv;     // chaining value kept for the feed-forward
  logic [511:0] win;    // schedule window: win[511:480] = W[t], win[31:0] = W[t+15]

  // Next schedule word W[t+16] from the sliding window.
  //   W[t+16] = ssig1(W[t+14]) + W[t+9] + ssig0(W[t+1]) + W[t]
  logic [31:0] w_next;
  assign w_next = qbtc_pkg::sched(win[63:32],     // W[t+14]
                                  win[223:192],   // W[t+9]
                                  win[479:448],   // W[t+1]
                                  win[511:480]);  // W[t]

  logic [31:0]  w_t;
  logic [255:0] st_next;
  assign w_t     = win[511:480];
  assign st_next = qbtc_pkg::sha256_round(st, qbtc_pkg::sha256_k(t) + w_t);

  assign busy      = (fsm != S_IDLE);
  assign tap_valid = (fsm == S_ROUND);
  assign tap_round = t;
  assign tap_state = st;
  assign tap_w     = w_t;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fsm  <= S_IDLE;
      done <= 1'b0;
      t    <= 6'd0;
    end else begin
      done <= 1'b0;
      if (restart || (fsm == S_IDLE && start)) begin
        st  <= cv_in;
        cv  <= cv_in;
        win <= block_in;
        t   <= 6'd0;
        fsm <= S_ROUND;
      end else case (fsm)
        S_IDLE: ;
        S_ROUND: begin
          st  <= st_next;
          win <= {win[479:0], w_next};
          t   <= t + 6'd1;
          if (t == 6'd63) fsm <= S_FINAL;
        end
        S_FINAL: begin
          digest <= qbtc_pkg::add_state(HOLD_CV ? cv : cv_in, st);
          done   <= 1'b1;
          fsm    <= S_IDLE;
        end
        default: fsm <= S_IDLE;
      endcase
    end
  end

endmodule
