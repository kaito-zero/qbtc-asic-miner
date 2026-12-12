// Proof-of-work check.
//
// Consensus rule (ConsensusEngine::verify_proof_of_work in the node):
//     u64::from_be_bytes(hash[0..8]) <= target
//
// `target` here is the *comparison threshold*. For solo mining it equals the
// header's target field. For pool mining it is the (easier) share target while
// the header keeps the network target, which is why the two are separate
// signals everywhere in this design.
//
// The candidate's nonce travels alongside as an opaque tag. One register
// stage; `hit` is a single-cycle pulse.

module target_comparator #(
  parameter int TAG_W = 64
) (
  input  logic             clk,
  input  logic             rst_n,

  input  logic             in_valid,
  input  logic [63:0]      hash_prefix,
  input  logic [TAG_W-1:0] in_tag,
  input  logic [63:0]      target,

  output logic             hit,
  output logic [TAG_W-1:0] hit_tag
);

  always_ff @(posedge clk) begin
    if (!rst_n) hit <= 1'b0;
    else        hit <= in_valid && (hash_prefix <= target);
  end

  always_ff @(posedge clk) begin
    if (in_valid) hit_tag <= in_tag;
  end

endmodule
