// Host link: byte-framed command protocol over UART (docs/04_host_protocol.md).
//
// Host -> device:   0x51 | CMD  | payload            | CRC8(CMD..payload)
//   CMD 0x01 JOB    payload = 129 bytes:
//                     job_id(1) timestamp(8) prev_hash(32) merkle_root(32)
//                     commit_merkle_root(32) header_target(8) compare_target(8)
//                     start_nonce(8)
//                   Every field is in header wire order (big-endian), so the
//                   host can cut it straight out of the 120-byte header.
//   CMD 0x02 STOP   no payload
//   CMD 0x03 STATUS no payload
//   CMD 0x04 PING   no payload
//
// Device -> host:   0x71 | TYPE | 9 payload bytes    | CRC8(TYPE..payload)
//   TYPE 0x81 FOUND  job_id(1) nonce(8)
//   TYPE 0x82 STATUS job_id(1) flags(1) hash_count(7)   flags: b0 running, b1 fifo overflow
//   TYPE 0x83 ACK    cmd(1) status(1) 0(7)              status: 0 ok, 1 bad CRC, 2 unknown cmd
//   TYPE 0x84 INFO   version(1) engine(1) cores(1) 0(6)
//
// CRC8: polynomial 0x07, init 0x00, MSB first (CRC-8/SMBUS).
//
// The device never trusts itself more than the host does: a FOUND frame is a
// *candidate*. The host re-hashes the header before submitting anything, just
// like the node re-verifies every nonce its GPU reports.

module host_uart #(
  parameter int         CLKS_PER_BIT = 434,
  parameter logic [7:0] VERSION      = 8'h01,
  parameter logic [7:0] ENGINE_ID    = 8'h01,
  parameter logic [7:0] NUM_CORES    = 8'h01
) (
  input  logic         clk,
  input  logic         rst_n,

  input  logic         uart_rxd,
  output logic         uart_txd,

  // ---- decoded job ----
  output logic         job_load,          // pulse, fields below are stable
  output logic         job_stop,          // pulse
  output logic [7:0]   job_id,            // id of the job currently loaded
  output logic [63:0]  job_timestamp,
  output logic [255:0] job_prev_hash,
  output logic [255:0] job_merkle_root,
  output logic [255:0] job_commit_root,
  output logic [63:0]  job_hdr_target,
  output logic [63:0]  job_cmp_target,
  output logic [63:0]  job_start_nonce,

  // ---- found nonces ----
  input  logic         fifo_empty,
  input  logic [63:0]  fifo_dout,
  output logic         fifo_pop,

  // ---- status ----
  input  logic         running,
  input  logic         fifo_overflow,
  input  logic [55:0]  hash_total
);

  localparam logic [7:0] SOF_HOST = 8'h51, SOF_DEV = 8'h71;
  localparam logic [7:0] CMD_JOB = 8'h01, CMD_STOP = 8'h02, CMD_STATUS = 8'h03, CMD_PING = 8'h04;
  localparam logic [7:0] T_FOUND = 8'h81, T_STATUS = 8'h82, T_ACK = 8'h83, T_INFO = 8'h84;

  localparam int JOB_BYTES = 129;

  // A frame that stalls for ~100 byte times is abandoned so the parser can
  // resynchronise on the next start-of-frame byte.
  localparam int TIMEOUT   = CLKS_PER_BIT * 1000;
  localparam int TIMEOUT_W = $clog2(TIMEOUT + 1);

  function automatic logic [7:0] crc8(input logic [7:0] crc, input logic [7:0] d);
    logic [7:0] c;
    begin
      c = crc ^ d;
      for (int i = 0; i < 8; i++) c = c[7] ? ({c[6:0], 1'b0} ^ 8'h07) : {c[6:0], 1'b0};
      crc8 = c;
    end
  endfunction

  // -------------------------------------------------------------------------
  // UART
  // -------------------------------------------------------------------------
  logic [7:0] rx_data;
  logic       rx_valid;
  logic [7:0] tx_data;
  logic       tx_valid;
  logic       tx_ready;

  uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_rx (
    .clk(clk), .rst_n(rst_n), .rx(uart_rxd), .data(rx_data), .valid(rx_valid));

  uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_tx (
    .clk(clk), .rst_n(rst_n), .data(tx_data), .valid(tx_valid), .ready(tx_ready), .tx(uart_txd));

  // -------------------------------------------------------------------------
  // Receive: frame parser
  // -------------------------------------------------------------------------
  localparam logic [1:0] R_SOF = 2'd0, R_CMD = 2'd1, R_PAYLOAD = 2'd2, R_CRC = 2'd3;

  logic [1:0]               rx_fsm;
  logic [7:0]               rx_cmd;
  logic [7:0]               rx_crc;
  logic [7:0]               rx_left;
  logic [JOB_BYTES*8-1:0]   payload;
  logic [TIMEOUT_W-1:0]     rx_idle;

  // Requests towards the transmitter.
  logic       ack_req;
  logic [7:0] ack_cmd;
  logic [7:0] ack_status;
  logic       status_req;
  logic       info_req;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rx_fsm     <= R_SOF;
      rx_idle    <= '0;
      job_load   <= 1'b0;
      job_stop   <= 1'b0;
      job_id     <= 8'd0;
      ack_req    <= 1'b0;
      status_req <= 1'b0;
      info_req   <= 1'b0;
    end else begin
      job_load   <= 1'b0;
      job_stop   <= 1'b0;
      ack_req    <= 1'b0;
      status_req <= 1'b0;
      info_req   <= 1'b0;

      if (rx_valid) begin
        rx_idle <= '0;
        case (rx_fsm)
          R_SOF: begin
            if (rx_data == SOF_HOST) rx_fsm <= R_CMD;
          end

          R_CMD: begin
            rx_cmd <= rx_data;
            rx_crc <= crc8(8'h00, rx_data);
            if (rx_data == CMD_JOB) begin
              rx_left <= 8'(JOB_BYTES);
              rx_fsm  <= R_PAYLOAD;
            end else if (rx_data == CMD_STOP || rx_data == CMD_STATUS || rx_data == CMD_PING) begin
              rx_fsm <= R_CRC;
            end else begin
              ack_req    <= 1'b1;            // unknown command
              ack_cmd    <= rx_data;
              ack_status <= 8'h02;
              rx_fsm     <= R_SOF;
            end
          end

          R_PAYLOAD: begin
            payload <= {payload[JOB_BYTES*8-9:0], rx_data};
            rx_crc  <= crc8(rx_crc, rx_data);
            rx_left <= rx_left - 8'd1;
            if (rx_left == 8'd1) rx_fsm <= R_CRC;
          end

          default: begin                     // R_CRC
            rx_fsm <= R_SOF;
            if (rx_data == rx_crc) begin
              case (rx_cmd)
                CMD_JOB: begin
                  job_load   <= 1'b1;
                  job_id     <= payload[JOB_BYTES*8-1 -: 8];
                  ack_req    <= 1'b1;
                  ack_cmd    <= CMD_JOB;
                  ack_status <= 8'h00;
                end
                CMD_STOP: begin
                  job_stop   <= 1'b1;
                  ack_req    <= 1'b1;
                  ack_cmd    <= CMD_STOP;
                  ack_status <= 8'h00;
                end
                CMD_STATUS: status_req <= 1'b1;
                default:    info_req   <= 1'b1;   // CMD_PING
              endcase
            end else begin
              ack_req    <= 1'b1;
              ack_cmd    <= rx_cmd;
              ack_status <= 8'h01;           // CRC mismatch, nothing was applied
            end
          end
        endcase
      end else if (rx_fsm != R_SOF) begin
        if (rx_idle == TIMEOUT_W'(TIMEOUT)) begin
          rx_fsm  <= R_SOF;
          rx_idle <= '0;
        end else begin
          rx_idle <= rx_idle + 1'b1;
        end
      end
    end
  end

  // Job fields are slices of the payload register. They are only consumed in
  // the cycle job_load is high, long before another frame can overwrite them.
  assign job_timestamp   = payload[1023:960];
  assign job_prev_hash   = payload[959:704];
  assign job_merkle_root = payload[703:448];
  assign job_commit_root = payload[447:192];
  assign job_hdr_target  = payload[191:128];
  assign job_cmp_target  = payload[127:64];
  assign job_start_nonce = payload[63:0];

  // -------------------------------------------------------------------------
  // Transmit: 12-byte frames
  // -------------------------------------------------------------------------
  logic        ack_pend;
  logic [7:0]  ack_cmd_q;
  logic [7:0]  ack_status_q;
  logic        status_pend;
  logic        info_pend;

  logic        tx_active;
  logic [3:0]  tx_idx;          // 0 = SOF, 1 = TYPE, 2..10 = payload, 11 = CRC
  logic [79:0] tx_buf;          // {TYPE, payload[8:0]} - next byte to send at [79:72]
  logic [7:0]  tx_crc;

  assign tx_data = (tx_idx == 4'd0)  ? SOF_DEV :
                   (tx_idx == 4'd11) ? tx_crc  : tx_buf[79:72];

  assign tx_valid = tx_active && tx_ready;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ack_pend    <= 1'b0;
      status_pend <= 1'b0;
      info_pend   <= 1'b0;
      tx_active   <= 1'b0;
      tx_idx      <= 4'd0;
      fifo_pop    <= 1'b0;
    end else begin
      fifo_pop <= 1'b0;

      if (ack_req) begin
        ack_pend     <= 1'b1;
        ack_cmd_q    <= ack_cmd;
        ack_status_q <= ack_status;
      end
      if (status_req) status_pend <= 1'b1;
      if (info_req)   info_pend   <= 1'b1;

      if (!tx_active) begin
        tx_idx <= 4'd0;
        tx_crc <= 8'h00;
        if (ack_pend) begin
          tx_buf    <= {T_ACK, ack_cmd_q, ack_status_q, 56'd0};
          ack_pend  <= ack_req;              // keep a request that arrives right now
          tx_active <= 1'b1;
        end else if (status_pend) begin
          tx_buf      <= {T_STATUS, job_id, 6'd0, fifo_overflow, running, hash_total};
          status_pend <= status_req;
          tx_active   <= 1'b1;
        end else if (info_pend) begin
          tx_buf    <= {T_INFO, VERSION, ENGINE_ID, NUM_CORES, 48'd0};
          info_pend <= info_req;
          tx_active <= 1'b1;
        end else if (!fifo_empty && !fifo_pop) begin
          tx_buf    <= {T_FOUND, job_id, fifo_dout};
          fifo_pop  <= 1'b1;
          tx_active <= 1'b1;
        end
      end else if (tx_ready) begin
        // The byte selected by tx_idx is accepted by the UART in this cycle.
        if (tx_idx != 4'd0 && tx_idx != 4'd11) begin
          tx_crc <= crc8(tx_crc, tx_buf[79:72]);
          tx_buf <= {tx_buf[71:0], 8'h00};
        end
        if (tx_idx == 4'd11) tx_active <= 1'b0;
        else                 tx_idx    <= tx_idx + 4'd1;
      end
    end
  end

endmodule
