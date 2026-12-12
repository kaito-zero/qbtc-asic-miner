// QBTC miner top level: UART host link + N hash cores + result FIFO.
//
// This is the unit that goes onto an FPGA board or, wrapped in the pad ring
// of the chosen shuttle, onto an ASIC. Everything board- or process-specific
// (PLL, pin constraints, Caravel/Tiny Tapeout wrapper) lives outside in
// fpga/ and asic/.
//
// ENGINE = 1 : pipelined cores (miner_core),      1 hash per clock per core
// ENGINE = 0 : iterative cores (miner_core_iter), ~135 clocks per hash per core
//
// Multi-core: every core gets the same job. Core i starts at
// start_nonce + (i << 56), so the cores search disjoint slices of the 64-bit
// nonce space (CUDA analogy: the per-device `slot` offset in gpu_miner.rs).

module miner_top #(
  parameter int CLK_HZ     = 50_000_000,
  parameter int BAUD       = 115_200,
  parameter int NUM_CORES  = 1,
  parameter int ENGINE     = 1,
  parameter int FIFO_DEPTH = 8
) (
  input  logic clk,
  input  logic rst_n_in,        // asynchronous, active low
  input  logic uart_rxd,
  output logic uart_txd,
  output logic led_running,
  output logic led_found        // set by the first hit of a job, cleared by the next job
);

  localparam int CLKS_PER_BIT = CLK_HZ / BAUD;

  // ---- reset synchroniser: asynchronous assert, synchronous release ----
  logic [1:0] rst_sync;
  logic       rst_n;
  always_ff @(posedge clk or negedge rst_n_in) begin
    if (!rst_n_in) rst_sync <= 2'b00;
    else           rst_sync <= {rst_sync[0], 1'b1};
  end
  assign rst_n = rst_sync[1];

  // ---- host link ----
  logic         job_load;
  logic         job_stop;
  logic [7:0]   job_id_unused;
  logic [63:0]  job_timestamp;
  logic [255:0] job_prev_hash;
  logic [255:0] job_merkle_root;
  logic [255:0] job_commit_root;
  logic [63:0]  job_hdr_target;
  logic [63:0]  job_cmp_target;
  logic [63:0]  job_start_nonce;

  logic         fifo_empty;
  logic         fifo_full_unused;
  logic         fifo_overflow;
  logic [63:0]  fifo_dout;
  logic         fifo_pop;

  logic         any_running;
  logic         lost_result;
  logic [55:0]  hash_total;

  host_uart #(
    .CLKS_PER_BIT (CLKS_PER_BIT),
    .VERSION      (8'h01),
    .ENGINE_ID    (8'(ENGINE)),
    .NUM_CORES    (8'(NUM_CORES))
  ) u_host (
    .clk             (clk),
    .rst_n           (rst_n),
    .uart_rxd        (uart_rxd),
    .uart_txd        (uart_txd),
    .job_load        (job_load),
    .job_stop        (job_stop),
    .job_id          (job_id_unused),
    .job_timestamp   (job_timestamp),
    .job_prev_hash   (job_prev_hash),
    .job_merkle_root (job_merkle_root),
    .job_commit_root (job_commit_root),
    .job_hdr_target  (job_hdr_target),
    .job_cmp_target  (job_cmp_target),
    .job_start_nonce (job_start_nonce),
    .fifo_empty      (fifo_empty),
    .fifo_dout       (fifo_dout),
    .fifo_pop        (fifo_pop),
    .running         (any_running),
    .fifo_overflow   (fifo_overflow || lost_result),
    .hash_total      (hash_total)
  );

  // ---- hash cores ----
  wire [NUM_CORES-1:0]    core_running;
  wire [NUM_CORES-1:0]    core_tick;
  wire [NUM_CORES-1:0]    pend;
  wire [NUM_CORES*64-1:0] pend_nonce;
  logic [NUM_CORES-1:0]   grant;
  wire  [NUM_CORES-1:0]   core_lost;

  wire flush = job_load || job_stop;

  for (genvar i = 0; i < NUM_CORES; i++) begin : g_core
    wire [63:0] start_i = {job_start_nonce[63:56] + 8'(i), job_start_nonce[55:0]};
    wire        found_valid;
    wire [63:0] found_nonce;

    if (ENGINE == 1) begin : g_pipe
      wire [47:0] cnt_unused;
      miner_core u_core (
        .clk(clk), .rst_n(rst_n),
        .job_load(job_load), .job_stop(job_stop),
        .job_timestamp(job_timestamp), .job_prev_hash(job_prev_hash),
        .job_merkle_root(job_merkle_root), .job_commit_root(job_commit_root),
        .job_hdr_target(job_hdr_target), .job_cmp_target(job_cmp_target),
        .job_start_nonce(start_i),
        .found_valid(found_valid), .found_nonce(found_nonce),
        .running(core_running[i]), .hash_tick(core_tick[i]), .hash_count(cnt_unused));
    end else begin : g_iter
      wire [47:0] cnt_unused;
      miner_core_iter u_core (
        .clk(clk), .rst_n(rst_n),
        .job_load(job_load), .job_stop(job_stop),
        .job_timestamp(job_timestamp), .job_prev_hash(job_prev_hash),
        .job_merkle_root(job_merkle_root), .job_commit_root(job_commit_root),
        .job_hdr_target(job_hdr_target), .job_cmp_target(job_cmp_target),
        .job_start_nonce(start_i),
        .found_valid(found_valid), .found_nonce(found_nonce),
        .running(core_running[i]), .hash_tick(core_tick[i]), .hash_count(cnt_unused));
    end

    // One-entry holding register per core in front of the shared FIFO.
    logic        pend_q;
    logic [63:0] pend_nonce_q;
    logic        lost_q;
    always_ff @(posedge clk) begin
      if (!rst_n || flush) begin
        pend_q <= 1'b0;
        lost_q <= 1'b0;
      end else if (found_valid) begin
        pend_q <= 1'b1;
        if (pend_q && !grant[i]) lost_q <= 1'b1;   // previous hit not yet collected
      end else if (grant[i]) begin
        pend_q <= 1'b0;
      end
    end
    always_ff @(posedge clk) begin
      if (found_valid) pend_nonce_q <= found_nonce;
    end
    assign pend[i]                 = pend_q;
    assign pend_nonce[64*i +: 64]  = pend_nonce_q;
    assign core_lost[i]            = lost_q;
  end

  // Fixed-priority arbiter: lowest core index first, one result per clock.
  logic        push;
  logic [63:0] push_data;
  always_comb begin
    grant     = '0;
    push      = 1'b0;
    push_data = 64'd0;
    for (int k = NUM_CORES - 1; k >= 0; k--) begin
      if (pend[k]) begin
        grant     = '0;
        grant[k]  = 1'b1;
        push      = 1'b1;
        push_data = pend_nonce[64*k +: 64];
      end
    end
  end

  result_fifo #(.WIDTH(64), .DEPTH(FIFO_DEPTH)) u_fifo (
    .clk      (clk),
    .rst_n    (rst_n),
    .flush    (flush),
    .push     (push),
    .din      (push_data),
    .pop      (fifo_pop),
    .dout     (fifo_dout),
    .empty    (fifo_empty),
    .full     (fifo_full_unused),
    .overflow (fifo_overflow)
  );

  assign any_running = |core_running;
  assign lost_result = |core_lost;

  // ---- hash counter for the status frame ----
  logic [7:0] tick_sum;
  always_comb begin
    tick_sum = 8'd0;
    for (int k = 0; k < NUM_CORES; k++) tick_sum = tick_sum + {7'd0, core_tick[k]};
  end

  logic [7:0] tick_sum_q;
  always_ff @(posedge clk) begin
    if (!rst_n || job_load) begin
      tick_sum_q <= 8'd0;
      hash_total <= 56'd0;
    end else begin
      tick_sum_q <= tick_sum;
      hash_total <= hash_total + {48'd0, tick_sum_q};
    end
  end

  // ---- indicators ----
  assign led_running = any_running;

  always_ff @(posedge clk) begin
    if (!rst_n || job_load) led_found <= 1'b0;
    else if (push)          led_found <= 1'b1;
  end

endmodule
