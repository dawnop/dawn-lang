# GPU P0 N10 Cold-L2 LayerNorm and Fused Residual+LayerNorm Benchmark

Standalone cold-L2 effective HBM bandwidth and latency benchmark comparing
Dawn `layernorm_record` and `residual_layernorm_record` against PyTorch
`torch.nn.functional.layer_norm` (pure) and eager `F.layer_norm(x + residual, ...)`
(fused) across modern Transformer, BERT, GPT-2, ViT, and DiT hidden dimensions.

This directory lives outside `TILE_PATHS` (`scripts/tile-gpu-diff/inputs.py`) so
benchmark changes never invalidate device ledger input digests.

## Usage

```bash
python3 -B scripts/layernorm-bench/bench.py \
  --rows 4096 \
  --dims 768,1024,3072,4096,5120,8192,12288 \
  --modes ln:bf16:bf16,ln:bf16:f32,res:bf16:bf16,res:bf16:f32 \
  --rounds 15 \
  --out /tmp/gpu-n10-bench.json
```

## Protocol

- Records real factory kernels through `scripts/tile-golden/kernels.dawn --layernorm-bench-record`
  and assembles them with the pinned `tileiras` at `-O3`, asserting `LOCAL_SIZE_BYTES == 0`.
- Checks every configuration against an independent FP64 host reference before timing.
- Flushes at least `2 * L2_cache_size` (minimum 64 MiB) before every timed sample and
  interleaves Dawn and PyTorch samples across `rounds` (default 15), reporting medians.
- Computes effective HBM bandwidth from theoretical minimum traffic (not counting
  multi-pass re-reads):
  `B_eff = rows * dim * (sizeof(D) * (2 if fused else 1) + sizeof(O)) + dim * 4 * (2 if has_beta else 1)`.
