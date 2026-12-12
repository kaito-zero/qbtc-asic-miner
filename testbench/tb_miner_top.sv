// Top-level test through the UART pins only - exactly what a host PC sees.
//
// Sequence:
//   1. PING                      -> INFO (version, engine, core count)
//   2. STATUS                    -> idle
//   3. JOB with a corrupted CRC  -> NAK, device stays idle
//   4. JOB mainnet genesis       -> ACK, then FOUND with the real genesis nonce
//   5. STATUS                    -> running, hash counter moving
//   6. JOB pool mode (easy share target, header keeps the network target)
//                                -> ACK, FOUND frames in reference order
//   7. STOP                      -> ACK, STATUS shows idle
//   8. line noise, then PING     -> parser resynchronises
//
// Build-time configuration:
//   -DTB_ENGINE=0|1  (default 1 = pipelined)   -DTB_CORES=n (default 1)
//
// With more than one core the start nonce's top byte is set to 0xFF so that
// core 1 (top byte + 1 = 0x00) is the one that owns the reference window;
// this checks the per-core nonce offset as well.

`timescale 1ns / 1ps

`ifndef VEC_DIR
`define VEC_DIR "simulation/vectors"
`endif
`ifndef TB_ENGINE
`define TB_ENGINE 1
`endif
`ifndef TB_CORES
`define TB_CORES 1
`endif

module tb_miner_top;

`include "vectors.svh"

  localparam int CPB = 8;                 // clocks per UART bit (fast for simulation)

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic rst_n_in;
  logic uart_rxd;                         // host -> device
  wire  uart_txd;                         // device -> host
  wire  led_running;
  wire  led_found;

  miner_top #(
    .CLK_HZ     (CPB * 100),
    .BAUD       (100),
    .NUM_CORES  (`TB_CORES),
    .ENGINE     (`TB_ENGINE),
    .FIFO_DEPTH (32)
  ) dut (
    .clk(clk), .rst_n_in(rst_n_in), .uart_rxd(uart_rxd), .uart_txd(uart_txd),
    .led_running(led_running), .led_found(led_found));

  // -------------------------------------------------------------------------
  // CRC-8 (poly 0x07), same definition as the RTL and the host software
  // -------------------------------------------------------------------------
  function automatic logic [7:0] crc8(input logic [7:0] crc, input logic [7:0] d);
    logic [7:0] c;
    begin
      c = crc ^ d;
      for (int b = 0; b < 8; b++) c = c[7] ? ({c[6:0], 1'b0} ^ 8'h07) : {c[6:0], 1'b0};
      crc8 = c;
    end
  endfunction

  // -------------------------------------------------------------------------
  // Device -> host monitor: decodes every byte on uart_txd into a buffer
  // -------------------------------------------------------------------------
  logic [7:0] mon_buf [0:8191];
  integer     mon_wr;
  integer     mon_rd;
  integer     mb;
  logic [7:0] mon_byte;

  initial begin
    mon_wr = 0;
    forever begin
      @(negedge uart_txd);                          // start bit
      repeat (CPB / 2) @(negedge clk);
      for (mb = 0; mb < 8; mb = mb + 1) begin
        repeat (CPB) @(negedge clk);
        mon_byte[mb] = uart_txd;
      end
      repeat (CPB) @(negedge clk);                  // stop bit
      if (uart_txd !== 1'b1) $display("FAIL: framing error on uart_txd");
      mon_buf[mon_wr] = mon_byte;
      mon_wr = mon_wr + 1;
    end
  end

  // -------------------------------------------------------------------------
  // Host -> device driver
  // -------------------------------------------------------------------------
  integer sb;
  task automatic send_byte(input logic [7:0] b);
    begin
      uart_rxd = 1'b0;
      repeat (CPB) @(negedge clk);
      for (sb = 0; sb < 8; sb = sb + 1) begin
        uart_rxd = b[sb];
        repeat (CPB) @(negedge clk);
      end
      uart_rxd = 1'b1;
      repeat (CPB) @(negedge clk);
    end
  endtask

  task automatic send_simple(input logic [7:0] cmd);
    begin
      send_byte(8'h51);
      send_byte(cmd);
      send_byte(crc8(8'h00, cmd));
    end
  endtask

  integer jb;
  logic [7:0] jcrc;
  task automatic send_job(input logic [1031:0] payload, input logic corrupt);
    begin
      send_byte(8'h51);
      send_byte(8'h01);
      jcrc = crc8(8'h00, 8'h01);
      for (jb = 128; jb >= 0; jb = jb - 1) begin
        send_byte(payload[8*jb +: 8]);
        jcrc = crc8(jcrc, payload[8*jb +: 8]);
      end
      send_byte(corrupt ? ~jcrc : jcrc);
    end
  endtask

  // -------------------------------------------------------------------------
  // Frame reception
  // -------------------------------------------------------------------------
  integer      errors;
  logic [7:0]  f_type;
  logic [71:0] f_payload;
  logic        f_ok;
  integer      fg, fi;
  logic [7:0]  fcrc;

  task automatic get_frame(input integer timeout_clks);
    begin
      fg = 0;
      while ((mon_wr - mon_rd) < 12 && fg < timeout_clks) begin
        @(negedge clk);
        fg = fg + 1;
      end
      f_ok = 1'b0;
      if ((mon_wr - mon_rd) < 12) begin
        $display("FAIL: timeout waiting for a device frame");
        errors = errors + 1;
      end else begin
        fcrc = 8'h00;
        for (fi = 1; fi <= 10; fi = fi + 1) fcrc = crc8(fcrc, mon_buf[mon_rd + fi]);
        f_type = mon_buf[mon_rd + 1];
        for (fi = 0; fi < 9; fi = fi + 1) f_payload[71 - 8*fi -: 8] = mon_buf[mon_rd + 2 + fi];
        if (mon_buf[mon_rd] !== 8'h71) begin
          $display("FAIL: bad start-of-frame byte %h", mon_buf[mon_rd]);
          errors = errors + 1;
        end else if (mon_buf[mon_rd + 11] !== fcrc) begin
          $display("FAIL: bad frame CRC");
          errors = errors + 1;
        end else begin
          f_ok = 1'b1;
        end
        mon_rd = mon_rd + 12;
      end
    end
  endtask

  // Wait for a frame of the given type; FOUND frames that arrive first are
  // counted and skipped (the engines keep reporting shares until stopped).
  integer skipped_found;
  integer wg;
  task automatic wait_type(input logic [7:0] t, input integer timeout_clks);
    begin
      skipped_found = 0;
      wg = 0;
      get_frame(timeout_clks);
      while (f_ok && f_type == 8'h81 && t != 8'h81 && wg < 4000) begin
        skipped_found = skipped_found + 1;
        wg = wg + 1;
        get_frame(timeout_clks);
      end
      if (f_ok && f_type !== t) begin
        $display("FAIL: expected frame type %h, got %h", t, f_type);
        errors = errors + 1;
        f_ok = 1'b0;
      end
    end
  endtask

  // Next FOUND frame whose nonce lies in the reference window (top byte 0x00).
  integer ng;
  task automatic next_ref_found(input integer timeout_clks);
    begin
      ng = 0;
      wait_type(8'h81, timeout_clks);
      while (f_ok && f_payload[63:56] != 8'h00 && ng < 4000) begin
        ng = ng + 1;
        wait_type(8'h81, timeout_clks);
      end
    end
  endtask

  // -------------------------------------------------------------------------
  // Test sequence
  // -------------------------------------------------------------------------
  logic [1599:0] vec [0:N_JOBS-1];
  logic [1031:0] job;
  logic [63:0]   start;
  logic [55:0]   hc1;
  integer        k;
  integer        n_hits;

  function automatic logic [1031:0] make_job(input logic [7:0] id, input logic [1599:0] v,
                                             input logic [63:0] start_nonce);
    // job_id | timestamp | prev | merkle | commit | hdr_target | cmp_target | start_nonce
    make_job = {id, v[1599:1536], v[1535:1280], v[1279:1024], v[1023:768],
                v[767:704], v[703:640], start_nonce};
  endfunction

  initial begin
    $readmemh({`VEC_DIR, "/jobs.hex"}, vec);
    errors   = 0;
    mon_rd   = 0;
    uart_rxd = 1'b1;
    rst_n_in = 1'b0;
    repeat (8) @(negedge clk);
    rst_n_in = 1'b1;
    repeat (8) @(negedge clk);

    // 1. PING -> INFO
    send_simple(8'h04);
    wait_type(8'h84, 20000);
    if (f_ok && (f_payload[71:64] !== 8'h01 || f_payload[63:56] !== 8'(`TB_ENGINE)
                 || f_payload[55:48] !== 8'(`TB_CORES))) begin
      $display("FAIL: INFO payload %h", f_payload);
      errors = errors + 1;
    end

    // 2. STATUS -> idle
    send_simple(8'h03);
    wait_type(8'h82, 20000);
    if (f_ok && f_payload[56] !== 1'b0) begin
      $display("FAIL: device reports running before any job");
      errors = errors + 1;
    end

    // 3. JOB with bad CRC -> NAK, still idle
    start = vec[0][639:576];
    if (`TB_CORES > 1) start[63:56] = 8'hFF;
    job = make_job(8'h5A, vec[0], start);
    send_job(job, 1'b1);
    wait_type(8'h83, 20000);
    if (f_ok && (f_payload[71:64] !== 8'h01 || f_payload[63:56] !== 8'h01)) begin
      $display("FAIL: expected NAK for corrupted job, got %h", f_payload);
      errors = errors + 1;
    end
    if (led_running !== 1'b0) begin
      $display("FAIL: corrupted job started the miner");
      errors = errors + 1;
    end

    // 4. JOB genesis -> ACK + FOUND(genesis nonce)
    send_job(job, 1'b0);
    wait_type(8'h83, 20000);
    if (f_ok && (f_payload[71:64] !== 8'h01 || f_payload[63:56] !== 8'h00)) begin
      $display("FAIL: expected ACK for job, got %h", f_payload);
      errors = errors + 1;
    end
    next_ref_found(400000);
    if (f_ok) begin
      $display("info: FOUND job_id=%h nonce=%h (mainnet genesis nonce is 0000000000672629)",
               f_payload[71:64], f_payload[63:0]);
      if (f_payload[71:64] !== 8'h5A || f_payload[63:0] !== vec[0][511:448]
          || f_payload[63:0] !== 64'd6759977) begin
        $display("FAIL: wrong FOUND frame for the genesis job");
        errors = errors + 1;
      end
    end
    if (led_found !== 1'b1) begin
      $display("FAIL: led_found not set");
      errors = errors + 1;
    end

    // 5. STATUS -> running, hash counter advances
    send_simple(8'h03);
    wait_type(8'h82, 20000);
    hc1 = f_payload[55:0];
    if (f_ok && (f_payload[71:64] !== 8'h5A || f_payload[56] !== 1'b1 || hc1 == 56'd0)) begin
      $display("FAIL: STATUS while mining: %h", f_payload);
      errors = errors + 1;
    end
    send_simple(8'h03);
    wait_type(8'h82, 20000);
    if (f_ok && f_payload[55:0] <= hc1) begin
      $display("FAIL: hash counter did not advance (%0d -> %0d)", hc1, f_payload[55:0]);
      errors = errors + 1;
    end
    $display("info: hash counter %0d -> %0d between two STATUS requests", hc1, f_payload[55:0]);

    // 6. Pool-mode job: easy share target, several FOUND frames in order
    start = vec[1][639:576];
    if (`TB_CORES > 1) start[63:56] = 8'hFF;
    job    = make_job(8'h5B, vec[1], start);
    n_hits = vec[1][543:512];
    send_job(job, 1'b0);
    wait_type(8'h83, 20000);
    if (f_ok && (f_payload[71:64] !== 8'h01 || f_payload[63:56] !== 8'h00)) begin
      $display("FAIL: expected ACK for pool job, got %h", f_payload);
      errors = errors + 1;
    end
    for (k = 0; k < n_hits; k = k + 1) begin
      next_ref_found(400000);
      if (f_ok && (f_payload[71:64] !== 8'h5B || f_payload[63:0] !== vec[1][511 - 64*k -: 64])) begin
        $display("FAIL: share %0d: job %h nonce %h, expected nonce %h", k,
                 f_payload[71:64], f_payload[63:0], vec[1][511 - 64*k -: 64]);
        errors = errors + 1;
      end
    end
    $display("info: %0d pool shares received in reference order", n_hits);

    // 7. STOP -> ACK, then idle
    send_simple(8'h02);
    wait_type(8'h83, 400000);
    if (f_ok && (f_payload[71:64] !== 8'h02 || f_payload[63:56] !== 8'h00)) begin
      $display("FAIL: expected ACK for STOP, got %h", f_payload);
      errors = errors + 1;
    end
    repeat (200) @(negedge clk);
    if (led_running !== 1'b0) begin
      $display("FAIL: still running after STOP");
      errors = errors + 1;
    end
    send_simple(8'h03);
    wait_type(8'h82, 400000);
    if (f_ok && f_payload[56] !== 1'b0) begin
      $display("FAIL: STATUS still reports running after STOP");
      errors = errors + 1;
    end

    // 8. Line noise (including a start-of-frame byte with a bogus command),
    //    then a valid PING must still be answered.
    send_byte(8'hFF); send_byte(8'h00); send_byte(8'hA5);
    send_byte(8'h51); send_byte(8'h7E);          // unknown command -> NAK status 2
    wait_type(8'h83, 400000);
    if (f_ok && (f_payload[71:64] !== 8'h7E || f_payload[63:56] !== 8'h02)) begin
      $display("FAIL: expected unknown-command NAK, got %h", f_payload);
      errors = errors + 1;
    end
    send_simple(8'h04);
    wait_type(8'h84, 400000);

    if (errors == 0) $display("TB_RESULT: PASS tb_miner_top [engine=%0d cores=%0d]", `TB_ENGINE, `TB_CORES);
    else             $display("TB_RESULT: FAIL tb_miner_top [engine=%0d cores=%0d] (%0d errors)",
                              `TB_ENGINE, `TB_CORES, errors);
    $finish;
  end

  // Global watchdog.
  initial begin
    repeat (6_000_000) @(negedge clk);
    $display("TB_RESULT: FAIL tb_miner_top (watchdog)");
    $finish;
  end

endmodule
