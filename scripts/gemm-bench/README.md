# gemm-bench

Offline timing harness for the GEMM plan tables. It is deliberately outside
`TILE_PATHS` in `scripts/tile-gpu-diff/inputs.py`: a change here does not
change what a device ran, so it must not invalidate the three device ledgers.
It never runs in CI. CI only checks that the committed plan tables and the
committed evidence agree (`scripts/flash-config/check.py`), as text.

`prereg-n2.json` is the preregistration: shapes, candidate grids, rounds,
thresholds and stop rules, committed before the first timing sample.
