// QBTC block header -> SHA-256 message blocks.
//
// Source of truth: Block::calculate_hash() in src/block.rs of the node.
//
//   byte   0..7    timestamp          u64 big-endian
//   byte   8..39   previous_hash      32 raw bytes
//   byte  40..71   merkle_root        32 raw bytes
//   byte  72..103  commit_merkle_root 32 raw bytes
//   byte 104..111  nonce              u64 big-endian
//   byte 112..119  target             u64 big-endian
//
// 120 bytes need three 64-byte SHA-256 blocks (120 + 1 + 8 > 128):
//
//   block 1 = bytes 0..63                       constant for a job
//   block 2 = bytes 64..119 | 0x80 | 7 x 0x00   W10/W11 = nonce, W12/W13 = target
//   block 3 = 56 x 0x00 | bit length (960)      constant for every header
//
// All 32-byte fields are passed as 256-bit vectors whose most significant
// byte is byte 0 of the field, i.e. the host shifts bytes in wire order,
// MSB first. Getting this mapping wrong is the classic endianness bug, so this
// module is pure wiring and has its own test against the mainnet genesis block.

module qbtc_header (
  input  logic [63:0]  timestamp,
  input  logic [255:0] previous_hash,
  input  logic [255:0] merkle_root,
  input  logic [255:0] commit_merkle_root,
  input  logic [63:0]  nonce,
  input  logic [63:0]  target,       // header field (hashed), NOT the share threshold

  output logic [511:0] block1,
  output logic [511:0] block2,
  output logic [511:0] block3
);

  assign block1 = {timestamp, previous_hash, merkle_root[255:64]};

  assign block2 = {merkle_root[63:0],    // W0..W1
                   commit_merkle_root,   // W2..W9
                   nonce,                // W10 (high), W11 (low)
                   target,               // W12 (high), W13 (low)
                   32'h8000_0000,        // W14: padding bit right after byte 119
                   32'h0000_0000};       // W15

  assign block3 = {448'd0, qbtc_pkg::QBTC_HEADER_BITS};

endmodule
