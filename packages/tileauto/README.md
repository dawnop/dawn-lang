# packages/tileauto

Declarative GPU autotuner and dual-layer content-addressed disk cache for Tile IR kernels, written in pure Dawn with zero Java dependencies.

## Design

`tileauto` is intentionally decoupled from both `packages/tileref` (which serves as an independent numerical reference and must not depend on `tileir`) and `std/gpu` (which remains a minimal AOT cubin runtime). Hardware probing, assembly, and timed execution enter through the `TileAutoHost` effect so the full guardrail, cache, and three-stage tuning logic can run identically on JVM and native backends without requiring a GPU in unit tests, and plug into a thin CUDA driver handler in production.

## Modules

| Module | Role |
|---|---|
| `tileauto/config` | `TileConfig`, `DeviceCaps`, `OpKind`, `GuardrailPolicy`, Tile IR hint conversions, persistent grid alignment, preset candidate spaces, and the four empirical N20 hardware guardrails |
| `tileauto/cache` | Dual-layer content-addressed disk cache (`cubin_key` / `tune_key`), strict duplicate-key-rejecting JSON parsing, same-directory `temp_file` + `rename` atomic publication, and corruption recovery |
| `tileauto/engine` | `TileAutoHost` effect, `TunePolicy` / `TuneMode`, and the three-stage pipeline (Stage 1 resource hard-kill on `local_size_bytes > max_local_bytes` or `shared_size_bytes > max_smem_bytes`, Stage 2 single-launch safety breaker, Stage 3 cold-L2 multi-round median selection with resource tie-breaking) |

Changes between versions: [CHANGELOG.md](CHANGELOG.md).
