// Unit test: midstate_engine + sha256_pipeline against the reference model.
//
// For every vector the precompute runs once, then four consecutive nonce_lo
// values are pushed through the pipeline back to back and the four 64-bit
// hash prefixes are compared with hashlib's result. Comparing the prefix
// value (not just hit/miss) means a single wrong bit in any of the 117 round
// stages shows up.
//
// Also covered:
//   * restart_hi: when only the high nonce word changed between two vectors
//     the engine is asked to redo pass 2 only
//   * latency:    out_valid must appear exactly LATENCY clocks after in_valid
//   * flush:      nothing may come out after a flush
//
// Vector line: header(960) prefix[0..3](4 x 64)

`timescale 1ns / 1ps

`ifndef VEC_DIR
`define VEC_DIR "simulation/vectors"
`endif

module tb_sha256_pipeline;

`include "vectors.svh"

`ifdef NAIVE
  localparam int LATENCY = 130;    // bench/sha256_pipeline_naive.sv
`else
  localparam int LATENCY = 119;
`endif

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic         rst_n;
  logic [959:0] hdr;
  wire  [511:0] block1;
  wire  [511:0] block2;
  wire  [511:0] block3;

  qbtc_header u_hdr (
    .timestamp          (hdr[959:896]),
    .previous_hash      (hdr[895:640]),
    .merkle_root        (hdr[639:384]),
    .commit_merkle_root (hdr[383:128]),
    .nonce              ({hdr[127:96], 32'h0BAD_F00D}),   // nonce_lo must not matter here
    .target             (hdr[63:0]),
    .block1             (block1),
    .block2             (block2),
    .block3             (block3));

  logic         pre_start;
  logic         pre_restart;
  wire          pre_ready;
  wire  [255:0] midstate;
  wire  [255:0] state11;
  wire  [31:0]  w16, w17, w19, w21, w23;

  midstate_engine u_pre (
    .clk(clk), .rst_n(rst_n), .start(pre_start), .restart_hi(pre_restart),
    .block1(block1), .block2(block2), .ready(pre_ready),
    .midstate(midstate), .state11(state11),
    .w16(w16), .w17(w17), .w19(w19), .w21(w21), .w23(w23));

  logic        flush;
  logic        in_valid;
  logic [31:0] nonce_lo;
  wire         out_valid;
  wire  [63:0] hash_prefix;

`ifdef NAIVE
  // Area-comparison baseline: same function, no QBTC-specific structure.
  wire [255:0] naive_digest;
  sha256_pipeline_naive dut (
    .clk(clk), .rst_n(rst_n), .flush(flush),
    .midstate(midstate), .block2(block2), .block3(block3),
    .in_valid(in_valid), .nonce_lo(nonce_lo),
    .out_valid(out_valid), .digest(naive_digest));
  assign hash_prefix = naive_digest[255:192];
`else
  sha256_pipeline dut (
    .clk(clk), .rst_n(rst_n), .flush(flush),
    .midstate(midstate), .state11(state11), .block2(block2),
    .w16(w16), .w17(w17), .w19(w19), .w21(w21), .w23(w23),
    .in_valid(in_valid), .nonce_lo(nonce_lo),
    .out_valid(out_valid), .hash_prefix(hash_prefix));
`endif

  logic [1215:0] vec [0:N_PIPELINE-1];
  integer i, k;
  integer errors;
  integer guard;
  integer lat;
  integer n_restart;
  logic [959:0] prev_hdr;
  logic [63:0]  expect_prefix;

  task automatic wait_ready;
    begin
      guard = 0;
      @(negedge clk);
      @(negedge clk);
      while (!pre_ready && guard < 400) begin
        @(negedge clk);
        guard = guard + 1;
      end
      if (!pre_ready) begin
        $display("FAIL: precompute timeout");
        errors = errors + 1;
      end
    end
  endtask

  initial begin
    $readmemh({`VEC_DIR, "/pipeline.hex"}, vec);
    errors      = 0;
    n_restart   = 0;
    rst_n       = 1'b0;
    pre_start   = 1'b0;
    pre_restart = 1'b0;
    flush       = 1'b0;
    in_valid    = 1'b0;
    nonce_lo    = 32'd0;
    hdr         = '0;
    prev_hdr    = '1;
    repeat (4) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    for (i = 0; i < N_PIPELINE; i = i + 1) begin
      hdr = vec[i][1215:256];
      // Same header except for the nonce -> only pass 2 has to be redone.
      if (i > 0 && hdr[959:128] == prev_hdr[959:128] && hdr[63:0] == prev_hdr[63:0]) begin
        pre_restart = 1'b1;
        n_restart   = n_restart + 1;
      end else begin
        pre_start = 1'b1;
      end
      @(negedge clk);
      pre_start   = 1'b0;
      pre_restart = 1'b0;
      wait_ready;
      prev_hdr = hdr;

      // Four candidates on four consecutive clocks.
      for (k = 0; k < 4; k = k + 1) begin
        in_valid = 1'b1;
        nonce_lo = hdr[95:64] + k[31:0];
        @(negedge clk);
      end
      in_valid = 1'b0;
      nonce_lo = 32'hFFFF_FFFF;

      // First result is due exactly LATENCY clocks after the first candidate.
      lat = 4;
      while (!out_valid && lat < LATENCY + 20) begin
        @(negedge clk);
        lat = lat + 1;
      end
      if (lat != LATENCY) begin
        $display("FAIL vector %0d: latency %0d, expected %0d", i, lat, LATENCY);
        errors = errors + 1;
      end
      for (k = 0; k < 4; k = k + 1) begin
        expect_prefix = vec[i][255 - 64*k -: 64];
        if (i == 0 && k == 0)
          $display("info: genesis prefix from pipeline = %h (latency %0d clocks)", hash_prefix, lat);
        if (!out_valid) begin
          $display("FAIL vector %0d.%0d: out_valid missing", i, k);
          errors = errors + 1;
        end else if (hash_prefix !== expect_prefix) begin
          $display("FAIL vector %0d.%0d: prefix %h expected %h", i, k, hash_prefix, expect_prefix);
          errors = errors + 1;
        end
        @(negedge clk);
      end
      if (out_valid) begin
        $display("FAIL vector %0d: spurious out_valid after the burst", i);
        errors = errors + 1;
      end
    end

    // Flush: candidates already inside must never produce out_valid.
    for (k = 0; k < 8; k = k + 1) begin
      in_valid = 1'b1;
      nonce_lo = k[31:0];
      @(negedge clk);
    end
    in_valid = 1'b0;
    repeat (40) @(negedge clk);
    flush = 1'b1;
    @(negedge clk);
    flush = 1'b0;
    for (k = 0; k < LATENCY + 20; k = k + 1) begin
      if (out_valid) begin
        $display("FAIL: out_valid after flush");
        errors = errors + 1;
      end
      @(negedge clk);
    end

    if (n_restart == 0) begin
      $display("FAIL: restart_hi path was never exercised");
      errors = errors + 1;
    end

`ifdef NAIVE
    if (errors == 0) $display("TB_RESULT: PASS tb_sha256_pipeline [naive baseline] (%0d vectors x 4 nonces)", N_PIPELINE);
    else             $display("TB_RESULT: FAIL tb_sha256_pipeline [naive baseline] (%0d errors)", errors);
`else
    if (errors == 0) $display("TB_RESULT: PASS tb_sha256_pipeline (%0d vectors x 4 nonces, %0d via restart_hi)",
                              N_PIPELINE, n_restart);
    else             $display("TB_RESULT: FAIL tb_sha256_pipeline (%0d errors)", errors);
`endif
    $finish;
  end

endmodule
