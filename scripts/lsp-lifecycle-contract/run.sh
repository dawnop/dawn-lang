#!/usr/bin/env bash
# Compile and execute lifecycle regressions against private selfhost copies.
# Every mutant reaches a normal LSP session and must fail only its target case.
#
#   ./scripts/lsp-lifecycle-contract/run.sh
#   ./scripts/lsp-lifecycle-contract/run.sh --dawnc <native dawnc>
set -euo pipefail

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
harness="$root/scripts/lsp-lifecycle.py"
cc_bin="${CC:-cc}"

dawnc="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      shift
      ;;
    *)
      echo "usage: run.sh [--dawnc <native dawnc>]" >&2
      exit 2
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/lsp-lifecycle-contract.XXXXXX")"
head_java=java
jobs=1

cleanup() {
  local p
  if [ -d "$work/active-pids" ]; then
    for p in "$work/active-pids"/*; do
      [ -f "$p" ] || continue
      p=$(basename "$p")
      pkill -KILL -P "$p" 2>/dev/null || true
      kill -KILL "$p" 2>/dev/null || true
    done
  fi
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

detect_jobs() {
  if [ -n "${DAWN_LSP_CONTRACT_JOBS:-}" ]; then
    case "$DAWN_LSP_CONTRACT_JOBS" in
      ''|*[!0-9]*|0) fail "DAWN_LSP_CONTRACT_JOBS must be a positive integer: $DAWN_LSP_CONTRACT_JOBS" ;;
    esac
    jobs=$DAWN_LSP_CONTRACT_JOBS
    return 0
  fi
  jobs=$(python3 -c 'import os
c = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
print(max(1, min(c, 4)))')
}

# The anchors live in mutate.py, one registered mutation per mutant name, so
# mutation-anchor-preflight.py proves each one matches exactly once before any
# build, not only when this script reaches that mutant.
mutate() {
  python3 "$root/scripts/lsp-lifecycle-contract/mutate.py" "$1" "$2"
}

q_name=()
q_case=()
q_expected=()

build_native_mutant() { # source-dir output-bin build-log
  local source_dir=$1 output_bin=$2 build_log=$3
  local c_dir="$output_bin.units"
  rm -rf "$c_dir"
  python3 - "$source_dir/dawn.toml" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
out = []
skipping = False
for line in p.read_text(encoding="utf-8").splitlines(True):
    s = line.strip()
    if s.startswith("["):
        skipping = (s == "[java-deps]")
    if not skipping:
        out.append(line)
p.write_text("".join(out), encoding="utf-8")
PY
  if ! "$dawnc" emitc "$source_dir/src/nmain.dawn" --split "$c_dir" --std "$root/std" \
      > "$build_log" 2>&1; then
    return 1
  fi
  python3 - "$c_dir" "$root/runtime/c" "$work/dawn_rt_o0.o" "$output_bin" \
      >> "$build_log" 2>&1 <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile

units_dir = Path(sys.argv[1])
rt_dir = Path(sys.argv[2])
rt_obj = sys.argv[3]
out_bin = sys.argv[4]
cc = os.environ.get("CC") or "cc"

srcs = sorted(units_dir.glob("tu*.c"))
if not srcs:
    srcs = [units_dir / "main.c"]

flags = [
    "-std=c11", "-Wno-parentheses-equality", "-O0", "-fwrapv", "-fexceptions",
    "-fno-strict-aliasing", "-ffp-contract=off", "-pthread",
    "-I", str(units_dir), "-I", str(rt_dir),
]

with tempfile.TemporaryDirectory(prefix="dawn-lsp-life-cc-") as objdir:
    objs = []
    for idx, src in enumerate(srcs):
        obj = os.path.join(objdir, f"{idx:03d}.o")
        rc = subprocess.run([cc] + flags + ["-c", str(src), "-o", obj]).returncode
        if rc != 0:
            sys.exit(rc)
        objs.append(obj)
    objs.append(rt_obj)
    link = subprocess.run([cc] + flags + ["-o", out_bin] + objs + ["-lm"])
    sys.exit(link.returncode)
PY
}

run_one_mutant() {
  local name=$1 case_name=$2 expected=$3
  local mutant="$work/mutant-$name"
  mkdir -p "$mutant"
  cp -R "$root/selfhost" "$mutant/selfhost"
  rm -rf "$mutant/selfhost/build" "$mutant/selfhost/.dawn"
  cp -R "$root/compiler-plan" "$mutant/compiler-plan"
  rm -rf "$mutant/compiler-plan/build" "$mutant/compiler-plan/.dawn"
  ln -s "$root/packages" "$mutant/packages"
  mutate "$name" "$mutant"
  if [ -n "$dawnc" ]; then
    if ! build_native_mutant "$mutant/selfhost" "$mutant/dawnc" "$mutant/build.out"; then
      cat "$mutant/build.out" >&2
      fail "$name mutant did not compile"
    fi
    if "$harness" --case "$case_name" "$mutant/dawnc" lsp \
        > "$mutant/run.out" 2>&1; then
      fail "$name mutant stayed green"
    fi
  else
    # Use SerialGC + C1-only strictly for the short-lived mutant build step;
    # the tested LSP server below keeps its unmodified JVM flags.
    if ! JDK_JAVA_OPTIONS="${JDK_JAVA_OPTIONS:--XX:TieredStopAtLevel=1}" \
        "$head_java" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC \
        -XX:TieredStopAtLevel=1 -jar "$root/build/dawn-selfhost.jar" build \
        "$mutant/selfhost" -o "$mutant/compiler.jar" --std "$root/std" \
        --vendor org/objectweb/asm --vendor coursierapi \
        > "$mutant/build.out" 2>&1; then
      cat "$mutant/build.out" >&2
      fail "$name mutant did not compile"
    fi
    if "$harness" --case "$case_name" \
        java -XX:-UsePerfData -Xss512m -Xmx2g -jar "$mutant/compiler.jar" lsp \
        > "$mutant/run.out" 2>&1; then
      fail "$name mutant stayed green"
    fi
  fi
  if ! grep -Fq "$expected" "$mutant/run.out"; then
    cat "$mutant/run.out" >&2
    fail "$name mutant missed its intended lifecycle boundary"
  fi
  echo "PASS  $name mutant compiles, runs, and turns $case_name red"
  rm -rf "$mutant"
}

expect_mutant_red() {
  q_name+=("$1")
  q_case+=("$2")
  q_expected+=("$3")
}

run_queued_mutants() {
  local total=${#q_name[@]}
  local out_dir="$work/mutant-out"
  mkdir -p "$out_dir" "$work/active-pids"
  if [ "$jobs" -le 1 ] || [ "$total" -le 1 ]; then
    local idx
    for ((idx = 0; idx < total; idx++)); do
      run_one_mutant "${q_name[$idx]}" "${q_case[$idx]}" "${q_expected[$idx]}"
    done
    return 0
  fi
  local -a pids=()
  local -a pid_idx=()
  local next=0 running=0 idx rc done_pid finished_i k p
  while [ "$next" -lt "$total" ] || [ "$running" -gt 0 ]; do
    while [ "$running" -lt "$jobs" ] && [ "$next" -lt "$total" ]; do
      idx=$next
      next=$((next + 1))
      (
        run_one_mutant "${q_name[$idx]}" "${q_case[$idx]}" "${q_expected[$idx]}"
      ) >"$out_dir/$idx.out" 2>"$out_dir/$idx.err" &
      p=$!
      : > "$work/active-pids/$p"
      pids+=("$p")
      pid_idx+=("$idx")
      running=$((running + 1))
    done
    done_pid=""
    rc=0
    wait -n -p done_pid "${pids[@]}" || rc=$?
    rm -f "$work/active-pids/$done_pid"
    local -a new_pids=() new_idx=()
    finished_i=-1
    for ((k = 0; k < ${#pids[@]}; k++)); do
      if [ "${pids[$k]}" = "$done_pid" ]; then
        finished_i=${pid_idx[$k]}
      else
        new_pids+=("${pids[$k]}")
        new_idx+=("${pid_idx[$k]}")
      fi
    done
    if [ "${#new_pids[@]}" -gt 0 ]; then
      pids=("${new_pids[@]}")
      pid_idx=("${new_idx[@]}")
    else
      pids=()
      pid_idx=()
    fi
    running=${#pids[@]}
    if [ "$rc" -ne 0 ]; then
      if [ "${#pids[@]}" -gt 0 ]; then
        for p in "${pids[@]}"; do
          pkill -KILL -P "$p" 2>/dev/null || true
          kill -KILL "$p" 2>/dev/null || true
          rm -f "$work/active-pids/$p"
        done
        wait "${pids[@]}" 2>/dev/null || true
      fi
      if [ "$finished_i" -ge 0 ]; then
        if [ -s "$out_dir/$finished_i.out" ]; then cat "$out_dir/$finished_i.out" >&2; fi
        if [ -s "$out_dir/$finished_i.err" ]; then cat "$out_dir/$finished_i.err" >&2; fi
      fi
      exit "$rc"
    fi
  done
  for ((idx = 0; idx < total; idx++)); do
    if [ -s "$out_dir/$idx.out" ]; then cat "$out_dir/$idx.out"; fi
  done
}

detect_jobs
if [ -n "$dawnc" ]; then
  rt_dir="$root/runtime/c"
  "$cc_bin" -std=c11 -Wno-parentheses-equality -O0 -fwrapv -fexceptions \
    -fno-strict-aliasing -ffp-contract=off -pthread -I "$rt_dir" \
    -c -o "$work/dawn_rt_o0.o" "$rt_dir/dawn_rt.c"
  "$harness" --dawnc "$dawnc"
else
  "$root/bin/dawn" --version > /dev/null
  head_java=$(DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn" | tail -n 1)
  [ -n "$head_java" ] || fail "could not resolve launcher java"
  "$harness"
fi

expect_mutant_red gate-after-update preinit-notification \
  'FAIL preinit-notification: unexpected server notification'
expect_mutant_red early-exit-zero early-exit \
  'FAIL early-exit: pre-init exit status: expected 1, got 0'
expect_mutant_red shutdown-continues post-shutdown \
  'FAIL post-shutdown: request after shutdown: expected error -32600'
expect_mutant_red shutdown-flushes pending-discard \
  'FAIL pending-discard: unexpected server notification'
expect_mutant_red repeat-initialize repeat-initialize \
  'FAIL repeat-initialize: repeat initialize: expected error -32600'

run_queued_mutants
