# bpe

Pure-Dawn byte-level BPE tokenizer compatible with HuggingFace `tokenizer.json`
files (covering Qwen2.5, Llama-3, and GPT-2 vocabularies), with zero Python,
zero Java, and zero C FFI dependencies.

## Modules

- `bpe/byte_level`: GPT-2 / HuggingFace 256-byte to Unicode bijection.
- `bpe/pretok`: deterministic Unicode pre-tokenization scanners for Qwen2.5,
  Llama-3, GPT-2, and raw ByteLevel modes.
- `bpe/stream`: RFC 3629 streaming UTF-8 incremental decoder (`StreamDecoder`)
  that buffers split multi-byte characters across token boundaries.
- `bpe/bpe`: HuggingFace `tokenizer.json` loader (supporting both `"a b"` and
  `["a", "b"]` merge entries), special token splitting, BPE encoding, decoding,
  and token-level streaming decode.

## Design

See [docs/bpe-design.md](../../docs/bpe-design.md).
