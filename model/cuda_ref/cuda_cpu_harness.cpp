// CPU harness for the upstream CUDA kernel math.
//
// Purpose: use the node's own GPU implementation (cuda/qbtc_sha256_miner.cu,
// functions build_params() and pow_hash<>()) as a second, independent
// reference model next to hashlib, without needing a GPU or the CUDA toolkit.
//
// The upstream file is NOT copied into this project. scripts/run_tests.sh cuts
// the device-independent part of it (everything above "// Per-device state.")
// into build/qbtc_kernel_part.inc at build time and this file includes it
// after stubbing the handful of CUDA keywords the kernel uses.
//
// stdin : one job per line:  <240 hex chars header> <compare target, decimal>
// stdout: one line per job:  <16 hex chars hash prefix> <hit 0|1>
//         prefix comes from pow_hash<false> (full evaluation),
//         hit from pow_hash<true> + the kernel's comparison (early reject path).

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <iostream>

// ---- minimal CUDA keyword stubs -------------------------------------------
#define __device__
#define __host__
#define __global__
#define __constant__
#define __forceinline__ inline
#define __launch_bounds__(x)
struct Dim3Stub { unsigned x = 0, y = 0, z = 0; };
static Dim3Stub blockIdx, blockDim, threadIdx;
static inline unsigned long long atomicCAS(unsigned long long* p, unsigned long long cmp,
                                           unsigned long long val) {
  unsigned long long old = *p;
  if (old == cmp) *p = val;
  return old;
}

#include "qbtc_kernel_part.inc"   // generated from the upstream .cu file

static int hexval(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

int main() {
  // Same initialisation qbtc_cuda_init_device() performs for the constant bank.
  uint32_t w[64], kw3[64];
  for (int i = 0; i < 15; i++) w[i] = 0u;
  w[15] = 0x000003c0u;
  for (int i = 16; i < 64; i++) w[i] = SIG1(w[i - 2]) + w[i - 7] + SIG0(w[i - 15]) + w[i - 16];
  for (int i = 0; i < 64; i++) kw3[i] = HK[i] + w[i];
  memcpy(K, HK, sizeof(HK));
  memcpy(KW3, kw3, sizeof(kw3));

  std::string hex;
  unsigned long long target;
  while (std::cin >> hex >> target) {
    if (hex.size() != 240) { fprintf(stderr, "bad header length %zu\n", hex.size()); return 2; }
    uint8_t h120[120];
    for (int i = 0; i < 120; i++) {
      int hi = hexval(hex[2 * i]), lo = hexval(hex[2 * i + 1]);
      if (hi < 0 || lo < 0) { fprintf(stderr, "bad hex\n"); return 2; }
      h120[i] = (uint8_t)((hi << 4) | lo);
    }
    // Same header-to-word conversion as qbtc_cuda_mine_on().
    uint32_t hw[30];
    for (int i = 0; i < 30; i++) {
      const uint8_t* p = h120 + i * 4;
      hw[i] = ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
    }
    uint32_t nhi = hw[26], nlo = hw[27];
    QParams P;
    build_params(P, hw, nhi, (uint64_t)target);

    uint32_t f0, f1, e0, e1;
    pow_hash<false>(P, nlo, f0, f1);
    pow_hash<true>(P, nlo, e0, e1);
    int hit = (e0 < P.cmp_hi || (e0 == P.cmp_hi && e1 <= P.cmp_lo)) ? 1 : 0;
    printf("%08x%08x %d\n", f0, f1, hit);
  }
  return 0;
}
