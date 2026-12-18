# Fused Online Cross-Entropy Cold-L2 Bandwidth and Peak-Memory Benchmark

Hand-run latency, effective HBM bandwidth, and peak workspace VRAM benchmark
for GPU P0 N9 (`cross_entropy_record` and `smooth_cross_entropy_record`), kept
outside `TILE_PATHS` so manual timing edits never invalidate the layer-2 device
ledgers.

## Methodology

- Records and assembles each `(rows, vocab)` kernel with the pinned `tileiras`
  and asserts `LOCAL_SIZE_BYTES = 0` via `cuFuncGetAttribute`.
- Verifies numerical agreement against an FP32 PyTorch
  `torch.nn.functional.cross_entropy(..., reduction="none")` reference before
  timing.
- Measures extra workspace VRAM via `torch.cuda.max_memory_allocated()` against
  PyTorch BF16 `F.cross_entropy`, comparing Dawn N9's `8 * N` bytes (`loss` +
  `lse`) against PyTorch's intermediate buffers.
- Flushes at least `2 * L2_cache_size` bytes on device before every sample,
  outside the CUDA event interval, and alternates Dawn N9 and PyTorch for 15
  rounds.
- Optionally validates 64-bit `PartitionView` addressing on `N = 16384,
  V = 152064` (`N * V = 2,491,416,576 > INT32_MAX`) via `--check-i64-nv`.

## Usage

```bash
python3 -B scripts/crossentropy-bench/bench.py \
  --vocabs 32000,50257,128256,152064 \
  --rows 1024,4096,8192 \
  --ignore-rates 0.0,0.25 \
  --smooth 0.0,0.1 \
  --check-i64-nv \
  --rounds 15
```
