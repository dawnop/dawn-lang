# safetensors changelog

## 0.1.0

- Add `safetensors/dtype` supporting all Safetensors v1 element formats (`BOOL`, `U8`, `I8`, `U16`, `I16`, `F16`, `BF16`, `U32`, `I32`, `F32`, `U64`, `I64`, `F64`, `F8_E4M3`, `F8_E5M2`) with wire-name parsing and byte widths.
- Add `safetensors/format` with strict Safetensors v1 header parsing, 100 MiB header ceiling, duplicate-key rejection, overflow-checked shape arithmetic, contiguous non-overlapping data-offset validation, and deterministic binary serialization.
- Add `safetensors/safetensors` with header-only `open_file`, streaming range reads (`read_tensor_chunk` and `read_tensor_bytes`), and `write_file` over `std/io` `!Fs`.
