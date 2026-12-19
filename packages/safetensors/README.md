# packages/safetensors

Pure Dawn Safetensors v1 binary reader and writer with streaming range reads over `std/io` `!Fs` and strict HuggingFace header validation.

## Design

`safetensors` avoids whole-file buffering so multi-gigabyte model checkpoints can be inspected and streamed directly into GPU memory in fixed-size byte chunks. Header validation enforces the Safetensors v1 invariants in one pass: 100 MiB header ceiling, strict duplicate-key JSON rejection via `json/parser.Reject`, dense non-overlapping byte intervals covering `[0, payload_size)`, checked shape-element overflow, and exact dtype-width accounting including `BF16`, `F16`, `F32`, `F64`, `F8_E4M3`, `F8_E5M2`, and integer dtypes.

## Modules

| Module | Role |
|---|---|
| `safetensors/dtype` | `Dtype` enum covering all Safetensors v1 element formats, wire-name parsing/formatting, and exact element byte width |
| `safetensors/format` | Pure in-memory Safetensors v1 header parser, strict interval/shape validator, `SafeHeader` / `TensorMeta` / `SafeError` types, and deterministic binary writer |
| `safetensors/safetensors` | Streaming `!Fs` file handle (`SafeFile`), header-only `open_file`, range-checked `read_tensor_bytes` / `read_tensor_chunk`, and `write_file` |

Changes between versions: [CHANGELOG.md](CHANGELOG.md).
