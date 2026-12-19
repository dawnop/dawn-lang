# GPU P0 N12 Cold-L2 FP8 Block-Scaled & MXFP8 GEMM Benchmark

Standalone cold-L2 end-to-end effective TFLOPS benchmark comparing Dawn N12
dual-track FP8 (`E4M3`) GEMM kernels (`fp8_block_gemm_record` on `sm_90`/`sm_100`
and `fp8_mxfp8_gemm_record` on `sm_100`) against Dawn N2 BF16 GEMM (`gemm_record`),
PyTorch `torch._scaled_mm`, and PyTorch BF16 `torch.matmul`.

This directory lives outside `TILE_PATHS` (`scripts/tile-gpu-diff/inputs.py`) so
benchmark edits never invalidate device ledger input digests.

## Usage

```bash
python3 -B scripts/fp8-gemm-bench/bench.py \
  --rounds 15 \
  --out /tmp/gpu-n12-bench.json
```

## Protocol

- Records real factory kernels through `scripts/tile-golden/kernels.dawn --fp8-gemm-bench-record`
  and `--gemm-candidates`, assembling with pinned `tileiras -O3` and asserting `LOCAL_SIZE_BYTES == 0`.
- Verifies primary-track FP8 block-scaled output on the live GPU against an independent FP32 reference.
- Flushes at least `2 * L2_cache_size` (minimum 64 MiB) before every sample, interleaves all candidates
  across 15 rounds, and reports effective TFLOPS as `2 * M * N * K / (median_sec * 1e12)`.
