// Integration test: header fields -> qbtc_header -> three chained compressions
// -> full 256-bit digest. Vector 0 is the mainnet genesis block, whose expected
// hash is the checkpoint hard-coded in the node (src/consensus/mod.rs).
//
// This is the test that catches endianness and padding mistakes: any swapped
// byte, a wrong padding position or a wrong length word changes the digest.
//
// Vector line: header(960) digest(256)

`timescale 1ns / 1ps

`ifndef VEC_DIR
`define VEC_DIR "simulation/vectors"
`endif

module tb_header_hash;

`include "vectors.svh"

  localparam logic [255:0] GENESIS_HASH =
    256'h00000039ed259365a978de048e4c3d22a75e07573035e00ef4d0f1ea1b934402;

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

  sha256_core u_core (
    .clk(clk), .rst_n(rst_n), .start(start), .restart(1'b0), .cv_in(cv_in), .block_in(block_in),
    .busy(busy), .done(done), .digest(digest),
    .tap_valid(tap_valid), .tap_round(tap_round), .tap_state(tap_state), .tap_w(tap_w));

  logic [959:0] hdr;
  wire  [511:0] block1;
  wire  [511:0] block2;
  wire  [511:0] block3;

  // Header bytes in wire order: byte 0 is hdr[959:952].
  qbtc_header u_hdr (
    .timestamp          (hdr[959:896]),
    .previous_hash      (hdr[895:640]),
    .merkle_root        (hdr[639:384]),
    .commit_merkle_root (hdr[383:128]),
    .nonce              (hdr[127:64]),
    .target             (hdr[63:0]),
    .block1             (block1),
    .block2             (block2),
    .block3             (block3));

  logic [1215:0] vec [0:N_HEADERS-1];
  integer i;
  integer errors;
  logic [255:0] cv;

  task automatic run_block(input logic [255:0] cv_i, input logic [511:0] blk);
    integer guard;
    begin
      cv_in    = cv_i;
      block_in = blk;
      start    = 1'b1;
      @(negedge clk);
      start    = 1'b0;
      guard    = 0;
      while (!done && guard < 200) begin
        @(negedge clk);
        guard = guard + 1;
      end
      if (!done) begin
        $display("FAIL: compression timeout");
        errors = errors + 1;
      end
      cv = digest;
      @(negedge clk);
    end
  endtask

  initial begin
    $readmemh({`VEC_DIR, "/headers.hex"}, vec);
    errors = 0;
    rst_n  = 1'b0;
    start  = 1'b0;
    cv_in  = '0;
    block_in = '0;
    hdr    = '0;
    repeat (4) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // The padding block is a constant; check it once.
    if (block3 !== {448'd0, 64'd960}) begin
      $display("FAIL: block3 constant is wrong: %h", block3);
      errors = errors + 1;
    end

    for (i = 0; i < N_HEADERS; i = i + 1) begin
      hdr = vec[i][1215:256];
      @(negedge clk);
      run_block(qbtc_pkg::SHA256_IV, block1);
      run_block(cv, block2);
      run_block(cv, block3);
      if (cv !== vec[i][255:0]) begin
        $display("FAIL header %0d: got %h expected %h", i, cv, vec[i][255:0]);
        errors = errors + 1;
      end
      if (i == 0) begin
        $display("info: genesis digest from RTL = %h", cv);
        if (cv !== GENESIS_HASH) begin
          $display("FAIL: genesis digest does not match the mainnet checkpoint");
          errors = errors + 1;
        end
      end
    end

    if (errors == 0) $display("TB_RESULT: PASS tb_header_hash (%0d headers, genesis checkpoint ok)", N_HEADERS);
    else             $display("TB_RESULT: FAIL tb_header_hash (%0d errors)", errors);
    $finish;
  end

endmodule
