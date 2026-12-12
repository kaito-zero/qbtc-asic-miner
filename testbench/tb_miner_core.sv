// System test of a miner core: load a job, let it scan a nonce window, and
// compare the set of nonces it reports with the brute-force result of the
// reference model. The list must match exactly - no missed hit, no false hit,
// same order.
//
// The same testbench drives either engine:
//   default            miner_core       (pipelined)
//   +define+ITER       miner_core_iter  (iterative)
// and either vector set:
//   default            jobs.hex         (windows of a few hundred nonces)
//   +define+LONG       jobs_long.hex    (>100k nonces, for fast simulators)
// and optionally
//   +define+PREEMPT    every job is loaded on top of a running decoy job,
//                      after a different number of clocks each time, so that
//                      the new job arrives in every state of the core
//                      (midstate, block 2, block 3, the compare cycle).
//
// Jobs in the file cover: the real mainnet genesis block (solo mode), pool
// mode (header target != compare target), a window that crosses the
// nonce_lo wrap, the exact <= boundary of the comparison, and the wrap of the
// full 64-bit nonce.
//
// Job line (1600 bits):
//   timestamp(64) prev(256) merkle(256) commit(256) hdr_target(64) cmp_target(64)
//   start_nonce(64) scan_count(32) n_hits(32) hit_nonce[0..7](8 x 64)

`timescale 1ns / 1ps

`ifndef VEC_DIR
`define VEC_DIR "simulation/vectors"
`endif

module tb_miner_core;

`include "vectors.svh"

`ifdef LONG
  localparam int NJ = N_JOBS_LONG;
`else
  localparam int NJ = N_JOBS;
`endif

`ifdef ITER
  localparam int CYCLES_PER_HASH = 136;
`else
  localparam int CYCLES_PER_HASH = 1;
`endif

  localparam int MAX_FOUND = 64;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic         rst_n;
  logic         job_load;
  logic         job_stop;
  logic [63:0]  job_timestamp;
  logic [255:0] job_prev_hash;
  logic [255:0] job_merkle_root;
  logic [255:0] job_commit_root;
  logic [63:0]  job_hdr_target;
  logic [63:0]  job_cmp_target;
  logic [63:0]  job_start_nonce;
  wire          found_valid;
  wire  [63:0]  found_nonce;
  wire          running;
  wire          hash_tick;
  wire  [47:0]  hash_count;

`ifdef ITER
  miner_core_iter dut (
`else
  miner_core dut (
`endif
    .clk(clk), .rst_n(rst_n),
    .job_load(job_load), .job_stop(job_stop),
    .job_timestamp(job_timestamp), .job_prev_hash(job_prev_hash),
    .job_merkle_root(job_merkle_root), .job_commit_root(job_commit_root),
    .job_hdr_target(job_hdr_target), .job_cmp_target(job_cmp_target),
    .job_start_nonce(job_start_nonce),
    .found_valid(found_valid), .found_nonce(found_nonce),
    .running(running), .hash_tick(hash_tick), .hash_count(hash_count));

  logic [1599:0] vec [0:NJ-1];

`ifdef DUMP_VCD
  // Waveform for GTKWave (make wave). Large for the pipelined engine.
  initial begin
    $dumpfile("simulation/build/tb_miner_core.vcd");
    $dumpvars(0, tb_miner_core);
  end
`endif

  // Every reported nonce is recorded here by an independent monitor.
  logic [63:0] found_list [0:MAX_FOUND-1];
  integer      n_found;
  always @(posedge clk) begin
    if (found_valid) begin
      if (n_found < MAX_FOUND) found_list[n_found] = found_nonce;
      n_found = n_found + 1;
    end
  end

  integer       i, k;
  integer       errors;
  integer       guard;
  integer       limit;
  integer       n_in_window;
  integer       total_hits;
  integer       t_first;
  integer       t_last;
  logic [63:0]  start;
  logic [31:0]  scan_count;
  logic [31:0]  n_hits;
  logic [63:0]  exp_nonce;
  logic [63:0]  in_window [0:MAX_FOUND-1];
  integer       j, d;

  // Clocks between the decoy job and the real one (PREEMPT). For the
  // iterative core: 0-1 = first midstate rounds, 65-67 = midstate done and
  // block-2 start, 133-134 = block-2 done / block-3 start, 200-202 = block-3
  // done, compare and next nonce.
  localparam int N_DELAYS = 10;
  integer preempt_delay [0:N_DELAYS-1];
  initial begin
    preempt_delay[0] = 0;   preempt_delay[1] = 1;   preempt_delay[2] = 65;
    preempt_delay[3] = 66;  preempt_delay[4] = 67;  preempt_delay[5] = 133;
    preempt_delay[6] = 134; preempt_delay[7] = 200; preempt_delay[8] = 201;
    preempt_delay[9] = 202;
  end

  initial begin
`ifdef LONG
    $readmemh({`VEC_DIR, "/jobs_long.hex"}, vec);
`else
    $readmemh({`VEC_DIR, "/jobs.hex"}, vec);
`endif
    errors     = 0;
    total_hits = 0;
    n_found    = 0;
    rst_n      = 1'b0;
    job_load   = 1'b0;
    job_stop   = 1'b0;
    job_timestamp = '0; job_prev_hash = '0; job_merkle_root = '0; job_commit_root = '0;
    job_hdr_target = '0; job_cmp_target = '0; job_start_nonce = '0;
    repeat (4) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    for (i = 0; i < NJ; i = i + 1) begin
`ifdef PREEMPT
      // Decoy: the next job of the file, interrupted without job_stop.
      j = (i + 1) % NJ;
      job_timestamp   = vec[j][1599:1536];
      job_prev_hash   = vec[j][1535:1280];
      job_merkle_root = vec[j][1279:1024];
      job_commit_root = vec[j][1023:768];
      job_hdr_target  = vec[j][767:704];
      job_cmp_target  = vec[j][703:640];
      job_start_nonce = vec[j][639:576];
      job_load = 1'b1;
      @(negedge clk);
      job_load = 1'b0;
      d = preempt_delay[i % N_DELAYS];
      repeat (d) @(negedge clk);
`endif
      job_timestamp   = vec[i][1599:1536];
      job_prev_hash   = vec[i][1535:1280];
      job_merkle_root = vec[i][1279:1024];
      job_commit_root = vec[i][1023:768];
      job_hdr_target  = vec[i][767:704];
      job_cmp_target  = vec[i][703:640];
      job_start_nonce = vec[i][639:576];
      start           = vec[i][639:576];
      scan_count      = vec[i][575:544];
      n_hits          = vec[i][543:512];

      n_found  = 0;
      job_load = 1'b1;
      @(negedge clk);
      job_load = 1'b0;
      // The core must have latched the job: scramble the inputs.
      job_timestamp = ~job_timestamp; job_prev_hash = ~job_prev_hash;
      job_merkle_root = ~job_merkle_root; job_commit_root = ~job_commit_root;
      job_hdr_target = ~job_hdr_target; job_cmp_target = ~job_cmp_target;
      job_start_nonce = ~job_start_nonce;

      // Run until the whole window has been hashed.
      limit   = scan_count * CYCLES_PER_HASH + 2000;
      guard   = 0;
      t_first = -1;
      t_last  = 0;
      while (hash_count < {16'd0, scan_count} && guard < limit) begin
        @(negedge clk);
        guard = guard + 1;
        if (hash_count != 48'd0 && t_first < 0) t_first = guard;
        t_last = guard;
      end
      if (hash_count < {16'd0, scan_count}) begin
        $display("FAIL job %0d: timeout, only %0d of %0d hashes done", i, hash_count, scan_count);
        errors = errors + 1;
      end
      repeat (4) @(negedge clk);      // let the last comparison come out
      job_stop = 1'b1;
      @(negedge clk);
      job_stop = 1'b0;
      repeat (4) @(negedge clk);
      if (running) begin
        $display("FAIL job %0d: core still running after stop", i);
        errors = errors + 1;
      end

      // Keep only the hits inside the window (the core runs on until stopped).
      n_in_window = 0;
      for (k = 0; k < n_found && k < MAX_FOUND; k = k + 1) begin
        if ((found_list[k] - start) < {32'd0, scan_count}) begin
          in_window[n_in_window] = found_list[k];
          n_in_window = n_in_window + 1;
        end
      end

      if (n_in_window != n_hits) begin
        $display("FAIL job %0d: %0d hits in window, expected %0d", i, n_in_window, n_hits);
        errors = errors + 1;
      end
      for (k = 0; k < n_hits && k < 8; k = k + 1) begin
        exp_nonce = vec[i][511 - 64*k -: 64];
        if (k < n_in_window && in_window[k] !== exp_nonce) begin
          $display("FAIL job %0d: hit %0d is %h, expected %h", i, k, in_window[k], exp_nonce);
          errors = errors + 1;
        end
      end
      total_hits = total_hits + n_hits;
      $display("info: job %0d  start=%h  window=%0d  hits=%0d/%0d  first=%h  (%0d clocks for the window)",
               i, start, scan_count, n_in_window, n_hits,
               (n_in_window > 0) ? in_window[0] : 64'd0, t_last - t_first + 1);
    end

`ifdef PREEMPT
    if (errors == 0) $display("TB_RESULT: PASS tb_miner_core [preempt] (%0d jobs loaded over a running job, %0d expected hits)", NJ, total_hits);
    else             $display("TB_RESULT: FAIL tb_miner_core [preempt] (%0d errors)", errors);
`elsif ITER
    if (errors == 0) $display("TB_RESULT: PASS tb_miner_core [iterative] (%0d jobs, %0d expected hits)", NJ, total_hits);
    else             $display("TB_RESULT: FAIL tb_miner_core [iterative] (%0d errors)", errors);
`else
    if (errors == 0) $display("TB_RESULT: PASS tb_miner_core [pipeline] (%0d jobs, %0d expected hits)", NJ, total_hits);
    else             $display("TB_RESULT: FAIL tb_miner_core [pipeline] (%0d errors)", errors);
`endif
    $finish;
  end

endmodule
