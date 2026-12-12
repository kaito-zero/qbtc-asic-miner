// QBTC ASIC Miner - shared SHA-256 definitions
//
// Conventions used by every module in this project:
//   * A SHA-256 state / chaining value / digest is a 256-bit vector
//       {a, b, c, d, e, f, g, h}  with `a` in bits [255:224].
//     Read as a big-endian number this is exactly the 32-byte digest, so the
//     consensus PoW prefix  u64::from_be_bytes(hash[0..8])  is digest[255:192].
//   * A 64-byte message block is a 512-bit vector {W0, W1, ..., W15} with W0
//     in bits [511:480]; byte 0 of the block is bits [511:504].
//
// Coding style note: only constructs accepted by all three tools in use
// (Icarus Verilog 12, Yosys 0.33 and Verilator 5) appear in the RTL: flat
// vectors, package functions that assign to the function name, and no packed
// multi-dimensional arrays.

package qbtc_pkg;

  // FIPS 180-4 initial hash value H(0).
  localparam logic [255:0] SHA256_IV = {
    32'h6a09e667, 32'hbb67ae85, 32'h3c6ef372, 32'ha54ff53a,
    32'h510e527f, 32'h9b05688c, 32'h1f83d9ab, 32'h5be0cd19
  };

  // Length of the QBTC block header in bits (120 bytes).
  localparam logic [63:0] QBTC_HEADER_BITS = 64'd960;

  // Bit t set <=> block-2 schedule word W[t] depends on the low nonce word
  // (W11). Identical to WVAR_MASK in the node's CUDA kernel.
  localparam logic [63:0] BLK2_DYN_MASK = 64'hFFFF_FFFF_FF54_0800;

  // -------------------------------------------------------------------------
  // Round functions
  // -------------------------------------------------------------------------
  function automatic logic [31:0] ch(input logic [31:0] e, input logic [31:0] f,
                                     input logic [31:0] g);
    ch = (e & f) ^ (~e & g);
  endfunction

  function automatic logic [31:0] maj(input logic [31:0] a, input logic [31:0] b,
                                      input logic [31:0] c);
    maj = (a & b) ^ (a & c) ^ (b & c);
  endfunction

  // Sigma0(a) = ROTR2 ^ ROTR13 ^ ROTR22
  function automatic logic [31:0] bsig0(input logic [31:0] x);
    bsig0 = {x[1:0], x[31:2]} ^ {x[12:0], x[31:13]} ^ {x[21:0], x[31:22]};
  endfunction

  // Sigma1(e) = ROTR6 ^ ROTR11 ^ ROTR25
  function automatic logic [31:0] bsig1(input logic [31:0] x);
    bsig1 = {x[5:0], x[31:6]} ^ {x[10:0], x[31:11]} ^ {x[24:0], x[31:25]};
  endfunction

  // sigma0(x) = ROTR7 ^ ROTR18 ^ SHR3
  function automatic logic [31:0] ssig0(input logic [31:0] x);
    ssig0 = {x[6:0], x[31:7]} ^ {x[17:0], x[31:18]} ^ {3'b000, x[31:3]};
  endfunction

  // sigma1(x) = ROTR17 ^ ROTR19 ^ SHR10
  function automatic logic [31:0] ssig1(input logic [31:0] x);
    ssig1 = {x[16:0], x[31:17]} ^ {x[18:0], x[31:19]} ^ {10'b0000000000, x[31:10]};
  endfunction

  // One SHA-256 round. kw = K[t] + W[t] (mod 2^32).
  function automatic logic [255:0] sha256_round(input logic [255:0] s,
                                                input logic [31:0]  kw);
    logic [31:0] a, b, c, d, e, f, g, h, t1, t2;
    begin
      {a, b, c, d, e, f, g, h} = s;
      t1 = h + bsig1(e) + ch(e, f, g) + kw;
      t2 = bsig0(a) + maj(a, b, c);
      sha256_round = {t1 + t2, a, b, c, d + t1, e, f, g};
    end
  endfunction

  // Word-wise addition of two states (the feed-forward at the end of a block).
  function automatic logic [255:0] add_state(input logic [255:0] x,
                                             input logic [255:0] y);
    begin
      add_state[255:224] = x[255:224] + y[255:224];
      add_state[223:192] = x[223:192] + y[223:192];
      add_state[191:160] = x[191:160] + y[191:160];
      add_state[159:128] = x[159:128] + y[159:128];
      add_state[127:96]  = x[127:96]  + y[127:96];
      add_state[95:64]   = x[95:64]   + y[95:64];
      add_state[63:32]   = x[63:32]   + y[63:32];
      add_state[31:0]    = x[31:0]    + y[31:0];
    end
  endfunction

  // Message schedule expansion: W[t] from W[t-2], W[t-7], W[t-15], W[t-16].
  function automatic logic [31:0] sched(input logic [31:0] w_m2, input logic [31:0] w_m7,
                                        input logic [31:0] w_m15, input logic [31:0] w_m16);
    sched = ssig1(w_m2) + w_m7 + ssig0(w_m15) + w_m16;
  endfunction

  // -------------------------------------------------------------------------
  // Round constants K[t]
  // -------------------------------------------------------------------------
  function automatic logic [31:0] sha256_k(input logic [5:0] t);
    case (t)
      6'd0 : sha256_k = 32'h428a2f98;
      6'd1 : sha256_k = 32'h71374491;
      6'd2 : sha256_k = 32'hb5c0fbcf;
      6'd3 : sha256_k = 32'he9b5dba5;
      6'd4 : sha256_k = 32'h3956c25b;
      6'd5 : sha256_k = 32'h59f111f1;
      6'd6 : sha256_k = 32'h923f82a4;
      6'd7 : sha256_k = 32'hab1c5ed5;
      6'd8 : sha256_k = 32'hd807aa98;
      6'd9 : sha256_k = 32'h12835b01;
      6'd10: sha256_k = 32'h243185be;
      6'd11: sha256_k = 32'h550c7dc3;
      6'd12: sha256_k = 32'h72be5d74;
      6'd13: sha256_k = 32'h80deb1fe;
      6'd14: sha256_k = 32'h9bdc06a7;
      6'd15: sha256_k = 32'hc19bf174;
      6'd16: sha256_k = 32'he49b69c1;
      6'd17: sha256_k = 32'hefbe4786;
      6'd18: sha256_k = 32'h0fc19dc6;
      6'd19: sha256_k = 32'h240ca1cc;
      6'd20: sha256_k = 32'h2de92c6f;
      6'd21: sha256_k = 32'h4a7484aa;
      6'd22: sha256_k = 32'h5cb0a9dc;
      6'd23: sha256_k = 32'h76f988da;
      6'd24: sha256_k = 32'h983e5152;
      6'd25: sha256_k = 32'ha831c66d;
      6'd26: sha256_k = 32'hb00327c8;
      6'd27: sha256_k = 32'hbf597fc7;
      6'd28: sha256_k = 32'hc6e00bf3;
      6'd29: sha256_k = 32'hd5a79147;
      6'd30: sha256_k = 32'h06ca6351;
      6'd31: sha256_k = 32'h14292967;
      6'd32: sha256_k = 32'h27b70a85;
      6'd33: sha256_k = 32'h2e1b2138;
      6'd34: sha256_k = 32'h4d2c6dfc;
      6'd35: sha256_k = 32'h53380d13;
      6'd36: sha256_k = 32'h650a7354;
      6'd37: sha256_k = 32'h766a0abb;
      6'd38: sha256_k = 32'h81c2c92e;
      6'd39: sha256_k = 32'h92722c85;
      6'd40: sha256_k = 32'ha2bfe8a1;
      6'd41: sha256_k = 32'ha81a664b;
      6'd42: sha256_k = 32'hc24b8b70;
      6'd43: sha256_k = 32'hc76c51a3;
      6'd44: sha256_k = 32'hd192e819;
      6'd45: sha256_k = 32'hd6990624;
      6'd46: sha256_k = 32'hf40e3585;
      6'd47: sha256_k = 32'h106aa070;
      6'd48: sha256_k = 32'h19a4c116;
      6'd49: sha256_k = 32'h1e376c08;
      6'd50: sha256_k = 32'h2748774c;
      6'd51: sha256_k = 32'h34b0bcb5;
      6'd52: sha256_k = 32'h391c0cb3;
      6'd53: sha256_k = 32'h4ed8aa4a;
      6'd54: sha256_k = 32'h5b9cca4f;
      6'd55: sha256_k = 32'h682e6ff3;
      6'd56: sha256_k = 32'h748f82ee;
      6'd57: sha256_k = 32'h78a5636f;
      6'd58: sha256_k = 32'h84c87814;
      6'd59: sha256_k = 32'h8cc70208;
      6'd60: sha256_k = 32'h90befffa;
      6'd61: sha256_k = 32'ha4506ceb;
      6'd62: sha256_k = 32'hbef9a3f7;
      default: sha256_k = 32'hc67178f2;   // t = 63
    endcase
  endfunction

  // -------------------------------------------------------------------------
  // Block 3 of a QBTC header hash is constant: 56 zero bytes followed by the
  // 64-bit bit length (960). Its whole message schedule is therefore constant
  // and is folded into the round constant here: blk3_kw(t) = K[t] + W3[t].
  // The table is checked against the software model by scripts/check_consts.py.
  // -------------------------------------------------------------------------
  function automatic logic [31:0] blk3_kw(input logic [5:0] t);
    case (t)
      6'd0 : blk3_kw = 32'h428a2f98;
      6'd1 : blk3_kw = 32'h71374491;
      6'd2 : blk3_kw = 32'hb5c0fbcf;
      6'd3 : blk3_kw = 32'he9b5dba5;
      6'd4 : blk3_kw = 32'h3956c25b;
      6'd5 : blk3_kw = 32'h59f111f1;
      6'd6 : blk3_kw = 32'h923f82a4;
      6'd7 : blk3_kw = 32'hab1c5ed5;
      6'd8 : blk3_kw = 32'hd807aa98;
      6'd9 : blk3_kw = 32'h12835b01;
      6'd10: blk3_kw = 32'h243185be;
      6'd11: blk3_kw = 32'h550c7dc3;
      6'd12: blk3_kw = 32'h72be5d74;
      6'd13: blk3_kw = 32'h80deb1fe;
      6'd14: blk3_kw = 32'h9bdc06a7;
      6'd15: blk3_kw = 32'hc19bf534;
      6'd16: blk3_kw = 32'he49b69c1;
      6'd17: blk3_kw = 32'hf1564786;
      6'd18: blk3_kw = 32'h0fc19dc6;
      6'd19: blk3_kw = 32'h240d08cb;
      6'd20: blk3_kw = 32'h2de92c6f;
      6'd21: blk3_kw = 32'h8a14e4c3;
      6'd22: blk3_kw = 32'h5cb0ad9c;
      6'd23: blk3_kw = 32'hb2f9d916;
      6'd24: blk3_kw = 32'h9b6e5152;
      6'd25: blk3_kw = 32'hca486001;
      6'd26: blk3_kw = 32'hb0045cc5;
      6'd27: blk3_kw = 32'h5f4990b6;
      6'd28: blk3_kw = 32'hc3618c59;
      6'd29: blk3_kw = 32'hdff55509;
      6'd30: blk3_kw = 32'hb3bb35bc;
      6'd31: blk3_kw = 32'h70f50446;
      6'd32: blk3_kw = 32'hbd517451;
      6'd33: blk3_kw = 32'hc5d7cd3f;
      6'd34: blk3_kw = 32'h4ed709e1;
      6'd35: blk3_kw = 32'h1360ca7a;
      6'd36: blk3_kw = 32'hbb738487;
      6'd37: blk3_kw = 32'h2d1a4ffc;
      6'd38: blk3_kw = 32'hf5300931;
      6'd39: blk3_kw = 32'h8e9288f8;
      6'd40: blk3_kw = 32'hd02d97b7;
      6'd41: blk3_kw = 32'ha8a38a3d;
      6'd42: blk3_kw = 32'hadd20c04;
      6'd43: blk3_kw = 32'h25bd620e;
      6'd44: blk3_kw = 32'h0ad4583f;
      6'd45: blk3_kw = 32'hf4e06b64;
      6'd46: blk3_kw = 32'h76d02c13;
      6'd47: blk3_kw = 32'h0a9f2423;
      6'd48: blk3_kw = 32'hac577950;
      6'd49: blk3_kw = 32'hdfdaee40;
      6'd50: blk3_kw = 32'h8b5f9219;
      6'd51: blk3_kw = 32'h07b31fe5;
      6'd52: blk3_kw = 32'ha0dda403;
      6'd53: blk3_kw = 32'h5ea147ed;
      6'd54: blk3_kw = 32'hb1fb11c0;
      6'd55: blk3_kw = 32'h969a7ec1;
      6'd56: blk3_kw = 32'hfbd080cc;
      6'd57: blk3_kw = 32'hf87dd418;
      6'd58: blk3_kw = 32'h3e32f708;
      6'd59: blk3_kw = 32'ha08b3282;
      6'd60: blk3_kw = 32'ha4f804bd;
      6'd61: blk3_kw = 32'h282af1be;
      6'd62: blk3_kw = 32'h6b829829;
      default: blk3_kw = 32'h2437d895;   // t = 63
    endcase
  endfunction

endpackage
