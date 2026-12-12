// Unit test: iterative SHA-256 compression core against FIPS 180-4 examples,
// the three chained blocks of the mainnet genesis header and random blocks.
//
// Vector line: cv(256) block(512) expected(256)

`timescale 1ns / 1ps

`ifndef VEC_DIR
`define VEC_DIR "simulation/vectors"
`endif

module tb_sha256_core;

`include "vectors.svh"

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic         rst_n;
  logic         start;
  logic [255:0] cv_in;
  logic [511:0] block_in;
  wire          busy;
  wire          done;
  wire  [255:0] digest;
  wire          tap_valid;
  wire  [5:0]   tap_round;
  wire  [255:0] tap_state;
  wire  [31:0]  tap_w;

  sha256_core dut (
    .clk(clk), .rst_n(rst_n), .start(start), .restart(1'b0), .cv_in(cv_in), .block_in(block_in),
    .busy(busy), .done(done), .digest(digest),
    .tap_valid(tap_valid), .tap_round(tap_round), .tap_state(tap_state), .tap_w(tap_w));

  logic [1023:0] vec [0:N_SHA256_COMPRESS-1];
  integer i;
  integer errors;
  integer cycles;

  initial begin
    $readmemh({`VEC_DIR, "/sha256_compress.hex"}, vec);
    errors = 0;
    rst_n  = 1'b0;
    start  = 1'b0;
    cv_in  = '0;
    block_in = '0;
    repeat (4) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    for (i = 0; i < N_SHA256_COMPRESS; i = i + 1) begin
      cv_in    = vec[i][1023:768];
      block_in = vec[i][767:256];
      start    = 1'b1;
      @(negedge clk);
      start    = 1'b0;
      // Inputs may change right after start: the core must have latched them.
      cv_in    = ~cv_in;
      block_in = ~block_in;
      cycles   = 1;
      while (!done && cycles < 200) begin
        @(negedge clk);
        cycles = cycles + 1;
      end
      if (!done) begin
        $display("FAIL vector %0d: timeout", i);
        errors = errors + 1;
      end else if (digest !== vec[i][255:0]) begin
        $display("FAIL vector %0d: got %h expected %h", i, digest, vec[i][255:0]);
        errors = errors + 1;
      end
      if (i == 0) $display("info: start-to-done latency = %0d clocks", cycles);
      @(negedge clk);
    end

    if (errors == 0) $display("TB_RESULT: PASS tb_sha256_core (%0d vectors)", N_SHA256_COMPRESS);
    else             $display("TB_RESULT: FAIL tb_sha256_core (%0d errors)", errors);
    $finish;
  end

endmodule
