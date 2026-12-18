#!/bin/sh
# Runs the runner's test blocks with the native compiler (`dawnc test`): the
# other half of `dawn test playground`, the same tests on the toolchain with
# no JVM, which is the one that builds the binary
# (docs/playground-native-runner-design.md, K3).
#
# Accepts `--dawnc <path>` or `DAWNC` / `PLAY_TEST_DAWNC` / `DAWNC_BIN` (all
# verified as real native ELF `dawnc` binaries via native_driver_contract.py),
# or falls back to the repository's native chain launcher (`bin/dawn`) with no
# JVM fallback. Needs `timeout`, `flock`, `head` and `sh`.
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
dawnc=""
if [ "${1:-}" = "--dawnc" ]; then
  [ "$#" -eq 2 ] || { echo "usage: native-tests.sh [--dawnc <path>]" >&2; exit 2; }
  dawnc=$2
elif [ "$#" -ne 0 ]; then
  echo "usage: native-tests.sh [--dawnc <path>]" >&2
  exit 2
else
  dawnc=${DAWNC:-${PLAY_TEST_DAWNC:-${DAWNC_BIN:-}}}
fi
unset DAWN_SEED_CHAIN DAWN_SEED
cd "$ROOT/playground"
if [ -n "$dawnc" ]; then
  case "$dawnc" in /*) ;; *) dawnc="$ROOT/$dawnc" ;; esac
  dawnc=$(python3 -I -B "$ROOT/scripts/native_driver_contract.py" "$dawnc") || exit 2
  exec "$dawnc" test .
fi
exec env DAWN_SEED_CHAIN=native "$ROOT/bin/dawn" test .
