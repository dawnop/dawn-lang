# packages/llm

A pure Dawn LLM model frontend, paged KV-cache block-table manager, chat template formatter, deterministic sampler, and end-to-end reference Transformer forward engine.

`packages/llm` depends only on `packages/json` and `packages/safetensors`, with zero Python, zero C FFI, zero Java, and zero `!Gpu` coupling. Its full test suite runs identically on JVM, native, and sanitizer builds without GPU hardware.

## Modules

- `llm/config`: Fail-closed HuggingFace `config.json` parser and validator for `Qwen2ForCausalLM` (`qwen2`) and `LlamaForCausalLM` (`llama`, including Llama-3 frequency-scaled RoPE).
- `llm/weights`: Safetensors weight contract validator and byte-budget planner (`WeightPlan`) supporting `BF16`, `F16`, and `F32` weights, QKV biases, and tied/untied LM heads.
- `llm/kvcache`: Pure functional fixed-page physical KV-cache pool (`KvPool`) with logical sequence block tables, cross-page token append, copy-on-write prefix sharing (`fork_prefix`), and flat slot mapping aligned with N11 PagedAttention and N17 Paged KV-Cache Append.
- `llm/chat`: Character-exact Qwen2.5 ChatML and Llama-3 Instruct chat template formatters.
- `llm/sample`: Deterministic `argmax`, repetition penalty, `temperature`, `top_k`, `top_p` nucleus sampling, and `xorshift64*` PRNG with strict rejection of empty or non-finite logits.
- `llm/forward`: Streaming `BF16`/`F16`/`F32` weight loader and reference Qwen2/Llama-3 causal Transformer forward engine with non-power-of-two GQA, Half-Split RoPE, SwiGLU MLP, incremental KV-cache, and per-layer hidden state snapshots.
- `llm/llm`: High-level autoregressive greedy and sampled generation helpers.

Changes between versions: [CHANGELOG.md](CHANGELOG.md).
