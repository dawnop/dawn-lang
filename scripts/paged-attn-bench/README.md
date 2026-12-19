# GPU P0 N11 Cold-L2 PagedAttention Split-KV GQA Decode Benchmark

Standalone cold-L2 end-to-end effective HBM bandwidth and latency benchmark
comparing Dawn N11 PagedAttention (`paged_split_kv_part_record` + reused N8
`split_kv_combine_record`) against Dawn N8 contiguous Split-KV decode and
PyTorch `F.scaled_dot_product_attention(..., enable_gqa=True)`.

This directory lives outside `TILE_PATHS` (`scripts/tile-gpu-diff/inputs.py`) so
benchmark changes never invalidate device ledger input digests.

## Usage

```bash
python3 -B scripts/paged-attn-bench/bench.py \
  --rounds 15 \
  --out /tmp/gpu-n11-bench.json
```

## Protocol

- Records real factory kernels through `scripts/tile-golden/kernels.dawn --paged-attn-bench-record`
  and `--split-kv-bench-record`, assembling with pinned `tileiras -O3`, asserting `LOCAL_SIZE_BYTES == 0`
  on every `page_size >= 32` Stage 1 kernel and every Stage 2 combine kernel, and reporting compiler stack
  bytes directly for `page_size == 16`.
- Verifies every configuration against an independent FP32 reference over materialized KV buffers.
- Flushes at least `2 * L2_cache_size` (minimum 64 MiB) before every sample, wraps Stage 1 + Stage 2
  in one `cudaEvent` pair, and interleaves N11, N8, and PyTorch across 15 rounds.
- Computes effective HBM bandwidth from theoretical minimum traffic only:
  `bytes_min = elem_bytes(in_dt) * sum_b (H_q * D + 2 * H_kv * seq_lens[b] * D) + elem_bytes(out_dt) * B * H_q * D`.
