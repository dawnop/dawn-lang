# Split-KV GQA Decode Cold-L2 Benchmark

Hand-run latency and effective HBM bandwidth harness for GPU P0 N8
(`split_kv_part` + `split_kv_combine`), kept outside `TILE_PATHS` so manual
timing changes never invalidate the layer-2 device ledgers.

## Methodology

- Records and assembles Stage 1 (`split_kv_part`) and Stage 2
  (`split_kv_combine`) with the pinned `tileiras` and asserts
  `LOCAL_SIZE_BYTES = 0` via `cuFuncGetAttribute`.
- Verifies BF16 numerical agreement against an FP32 PyTorch
  `scaled_dot_product_attention(..., is_causal=False, enable_gqa=True)`
  reference before starting any timing loop.
- Flushes at least `2 * L2_cache_size` bytes on device before every sample,
  outside the CUDA event window.
- Brackets both Stage 1 and Stage 2 launches back-to-back on the same CUDA
  stream with a single pair of `torch.cuda.Event` timestamps.
- Computes effective HBM bandwidth strictly from the theoretical minimum
  problem traffic `2 * (|Q| + |K| + |V| + |O|)` bytes (excluding intermediate
  `O_part` and `LSE_part` buffers from the numerator).

## Usage

```bash
python3 -B scripts/splitkv-bench/bench.py \
  --shapes llama3_8b,llama3_70b,qwen25_7b \
  --kv-lens 2048,8192,32768,8197 \
  --splits 1,4,8,16,32 \
  --rounds 15
```
