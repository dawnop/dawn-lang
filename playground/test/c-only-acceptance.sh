#!/usr/bin/env bash
# The paired correctness matrix is a regression gate. Modes 0..4 and all are
# manual old-vs-new performance acceptance tools, not per-push gates or speed
# ratchets. The measured five-group data lives in agent-handoff's
# play-c-only-view-report-20261023.md. Keep their toolchain and limits identical.
set -euo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar
cd "$(dirname "$0")/../.."
ROOT="$PWD"
MODE=${1:-matrix}
case "$MODE" in matrix|all|0|1|2|3|4) ;; *) echo 'usage: c-only-acceptance.sh matrix|0|1|2|3|4|all' >&2; exit 2;; esac
DAWNC=${PLAY_TEST_DAWNC:-${DAWNC_BIN:-}}
if [ -n "$DAWNC" ]; then
  case "$DAWNC" in /*) ;; *) DAWNC="$ROOT/$DAWNC";; esac
  DAWNC=$(python3 -I -B "$ROOT/scripts/native_driver_contract.py" "$DAWNC") || exit 2
fi
W=$(mktemp -d)
trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/work" "$W/slots"
export PLAY_UNSAFE_LOCAL=1 PLAY_WORK_ROOT="$W/work" PLAY_SLOT_DIR="$W/slots"
export PLAY_PACKAGES="$ROOT/packages" PLAY_COMPILE_TIMEOUT=60 PLAY_TIMEOUT=10
export DAWN_BIN="$ROOT/bin/dawn"
: "${JAVA_HOME:?a JDK is required}"
export PLAY_JAVAP="$ROOT/playground/test/javap-no-perf.sh" PLAY_JAVA="$ROOT/playground/test/java-no-perf.sh"
PLAY_TOOLCHAIN_ID=$("$DAWN_BIN" --version | tail -n 1 | sed -e 's/^dawn //' -e 's/ (selfhost)//')
export PLAY_TOOLCHAIN_ID
# This tree's dawnc, built with the JVM toolchain (the C text, then the shared
# compile and link) unless one is named. The site's prepared native tool is the
# site's own product and needs site/prepare.sh, which this job does not run.
if [ -z "$DAWNC" ]; then
  mkdir -p "$W/dawnc-c"
  { "$DAWN_BIN" __emitc "$ROOT/selfhost/src/nmain.dawn" --split "$W/dawnc-c" &&
      "$ROOT/scripts/cc-units.sh" -o "$W/dawnc" "$W/dawnc-c"; } >"$W/dawnc-build.log" 2>&1 ||
    { echo "FAIL: cannot build dawnc" >&2; tail -n 20 "$W/dawnc-build.log" >&2; exit 1; }
  DAWNC=$W/dawnc
fi
export DAWNC_BIN="$DAWNC"
(
  unset DAWN_SEED_CHAIN DAWN_SEED
  JAVA_HOME=/nonexistent "$DAWNC" build playground -o "$W/dawn-play"
)
python3 -I -B playground/test/c-only-matrix.py "$W/dawn-play" "$DAWNC" "$MODE"
