#!/usr/bin/env bash
# The checker, LSP and reference expose different views of one layered
# builtin-type inventory; twenty-six compiling mutants prove each consumer,
# every Never context, and both sides of the reference's reverse
# function-membership check.
#
#   ./scripts/builtin-type-contract/run.sh                 # everything
#   ./scripts/builtin-type-contract/run.sh --dawnc <native dawnc>
#   ./scripts/builtin-type-contract/run.sh --shard 2/4     # probe + a quarter
#   ./scripts/builtin-type-contract/run.sh --only <mutant> # one mutant
#
#   ITEM_TIMES=<file> ./scripts/builtin-type-contract/run.sh
#                                # also append `<mutant> <seconds>` per mutant,
#                                # for balancing the shards (matrix.txt says how)
#
# Sharding exists because a mutant costs one whole compiler build plus a
# probe. Every shard first runs probe.py against the real compiler, so no
# shard is a partial verdict about what the inventory contract asserts; the
# mutants are divided round-robin, and each shard records what it ran for
# scripts/mutant-coverage/check.py to hold the union to matrix.txt.
set -euo pipefail

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
cc_bin="${CC:-cc}"

dawnc="${DAWNC_BIN:-}"
passthrough_args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "builtin-type-contract: --dawnc requires a path" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "builtin-type-contract: --dawnc requires a path" >&2; exit 2; }
      shift
      ;;
    *)
      passthrough_args+=("$1")
      shift
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
  dawn="$dawnc"
else
  dawn=${DAWN_BIN:-"$root/bin/dawn"}
fi
probe="$root/scripts/builtin-type-contract/probe.py"
matrix="$root/scripts/builtin-type-contract/matrix.txt"
work=$(mktemp -d "${TMPDIR:-/tmp}/builtin-type-contract.XXXXXX")
trap 'rm -rf "$work"' EXIT

# shellcheck source=scripts/mutant-coverage/shard.sh
source "$root/scripts/mutant-coverage/shard.sh"
shard_parse "${passthrough_args[@]}"
only=
if [ "${#shard_rest[@]}" -gt 0 ]; then
  case "${shard_rest[0]}" in
    --only)
      [ "${#shard_rest[@]}" -eq 2 ] || { echo "--only needs a mutant name" >&2; exit 2; }
      only=${shard_rest[1]}
      ;;
    *)
      echo "builtin-type-contract: unknown argument(s): ${shard_rest[*]}" >&2
      exit 2
      ;;
  esac
fi

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# The executable mutant list, in run order. matrix.txt is the persistent
# record the coverage checker reads; the two are held equal in both
# directions below.
mutants=(
  stale-checker-consumer
  stale-lsp-consumer
  omit-return-lsp
  omit-return-hover
  omit-doc-type
  flatten-return-doc
  omit-public-function-doc
  omit-prelude-function-doc
  reject-top-return
  reject-local-return
  reject-trait-return
  reject-impl-return
  reject-effect-return
  reject-function-type-return
  allow-storage-parameter
  allow-storage-field
  allow-storage-const
  allow-storage-let
  allow-storage-generic
  allow-storage-tuple
  allow-function-parameter
  allow-storage-assoc
  allow-direct-alias
  allow-reserved-name
  allow-never-fallthrough
  make-io-exit-bottom
)

printf '%s\n' "${mutants[@]}" > "$work/matrix.executable"
grep -v '^#' "$matrix" | grep -v '^$' > "$work/matrix.recorded" || true
cmp -s "$work/matrix.executable" "$work/matrix.recorded" || {
  diff -u "$work/matrix.recorded" "$work/matrix.executable" >&2 || true
  fail "matrix.txt and the runner's executable mutant list disagree"
}

new_mutant() { # name
  local mutant="$work/$1"
  mkdir -p "$mutant"
  cp -R "$root/selfhost" "$mutant/selfhost"
  cp -R "$root/compiler-plan" "$mutant/compiler-plan"
  ln -s "$root/packages" "$mutant/packages"
}

build_mutant() { # name cc_jobs
  local name="$1"
  local cc_jobs="${2:-1}"
  local mutant="$work/$name"
  if [ -n "$dawnc" ]; then
    local c_dir="$mutant/units"
    rm -rf "$c_dir"
    python3 - "$mutant/selfhost/dawn.toml" <<'PY'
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
    if ! "$dawnc" emitc "$mutant/selfhost/src/nmain.dawn" --split "$c_dir" --std "$root/std" \
        > "$mutant/build.out" 2>&1; then
      cat "$mutant/build.out" >&2
      fail "$name mutant did not emit C"
    fi
    if ! python3 - "$c_dir" "$root/runtime/c" "$work/dawn_rt_o0.o" "$mutant/dawnc" "$cc_jobs" \
        >> "$mutant/build.out" 2>&1 <<'PY'
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import sys
import tempfile

units_dir = Path(sys.argv[1])
rt_dir = Path(sys.argv[2])
rt_obj = sys.argv[3]
out_bin = sys.argv[4]
jobs = max(1, int(sys.argv[5]))
cc = os.environ.get("CC") or "cc"

srcs = sorted(units_dir.glob("tu*.c"))
if not srcs:
    srcs = [units_dir / "main.c"]

flags = [
    "-std=c11", "-Wno-parentheses-equality", "-O0", "-fwrapv", "-fexceptions",
    "-fno-strict-aliasing", "-ffp-contract=off", "-pthread",
    "-I", str(units_dir), "-I", str(rt_dir),
]

with tempfile.TemporaryDirectory(prefix="dawn-builtin-type-cc-") as objdir:
    items = [(p.stat().st_size, idx, str(p), os.path.join(objdir, f"{idx:03d}.o"))
             for idx, p in enumerate(srcs)]

    def compile_one(item):
        _, _, src, obj = item
        return subprocess.run([cc] + flags + ["-c", src, "-o", obj]).returncode

    with ThreadPoolExecutor(max_workers=min(jobs, len(items))) as pool:
        rcs = list(pool.map(compile_one, sorted(items, reverse=True)))
    for rc in rcs:
        if rc != 0:
            sys.exit(rc)

    objs = [obj for _, _, _, obj in sorted(items, key=lambda item: item[1])]
    objs.append(rt_obj)
    link = subprocess.run([cc] + flags + ["-o", out_bin] + objs + ["-lm"])
    sys.exit(link.returncode)
PY
    then
      cat "$mutant/build.out" >&2
      fail "$name mutant did not compile"
    fi
    rm -rf "$c_dir"
    if ! "$mutant/dawnc" --version > "$mutant/version.out" 2>&1; then
      cat "$mutant/version.out" >&2
      fail "$name mutant dawnc did not answer --version"
    fi
    return
  fi
  if ! "$BUILD_DAWN" build "$mutant/selfhost" -o "$mutant/compiler.jar" \
      > "$mutant/build.out" 2>&1; then
    cat "$mutant/build.out" >&2
    fail "$name mutant did not compile"
  fi
  if ! "$RUN_JAVA" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g -XX:+UseSerialGC \
      -jar "$mutant/compiler.jar" --version > "$mutant/version.out" 2>&1; then
    cat "$mutant/version.out" >&2
    fail "$name mutant jar did not answer --version"
  fi
}

expect_marker() { # name marker probe_jobs
  local name="$1"
  local marker="$2"
  local probe_jobs="$3"
  local mutant="$work/$name"
  if [ -n "$dawnc" ]; then
    if DAWN_PROBE_JOBS="$probe_jobs" \
        python3 "$probe" --native "$mutant/dawnc" > "$mutant/probe.out" 2>&1; then
      fail "$name mutant stayed green"
    fi
  elif DAWN_JAVA="$RUN_JAVA" DAWN_PROBE_JOBS="$probe_jobs" \
      python3 "$probe" "$mutant/compiler.jar" > "$mutant/probe.out" 2>&1; then
    fail "$name mutant stayed green"
  fi
  grep '^ASSERT: ' "$mutant/probe.out" > "$mutant/assertions.out" || true
  printf 'ASSERT: %s\n' "$marker" > "$mutant/assertions.expected"
  if ! cmp -s "$mutant/assertions.expected" "$mutant/assertions.out"; then
    cat "$mutant/probe.out" >&2
    fail "$name mutant missed its unique owning assertion"
  fi
  echo "PASS  $name compiles, then turns only $marker red"
}

# Which assertion each mutant must turn red, and nothing else. The edits
# themselves live in mutate.py, one registered mutation per mutant name, so
# mutation-anchor-preflight.py proves their anchors before any build, not
# only when the shard holding a mutant reaches it.
marker_of() {
  case "$1" in
    stale-checker-consumer) echo CHECKER_TYPE_INVENTORY ;;
    stale-lsp-consumer) echo LSP_TYPE_INVENTORY ;;
    omit-return-lsp) echo LSP_NEVER_RETURN_CONTEXT ;;
    omit-return-hover) echo LSP_NEVER_RETURN_HOVER ;;
    omit-doc-type) echo DOC_TYPE_INVENTORY ;;
    flatten-return-doc) echo DOC_TYPE_INVENTORY ;;
    omit-public-function-doc) echo DOC_FUNCTION_INVENTORY ;;
    omit-prelude-function-doc) echo DOC_FUNCTION_INVENTORY ;;
    reject-top-return) echo NEVER_TOP_RETURN ;;
    reject-local-return) echo NEVER_LOCAL_RETURN ;;
    reject-trait-return) echo NEVER_TRAIT_RETURN ;;
    reject-impl-return) echo NEVER_IMPL_RETURN ;;
    reject-effect-return) echo NEVER_EFFECT_RETURN ;;
    reject-function-type-return) echo NEVER_FUNCTION_TYPE_RETURN ;;
    allow-storage-parameter) echo NEVER_STORAGE_PARAMETER ;;
    allow-storage-field) echo NEVER_STORAGE_FIELD ;;
    allow-storage-const) echo NEVER_STORAGE_CONST ;;
    allow-storage-let) echo NEVER_STORAGE_LET ;;
    allow-storage-generic) echo NEVER_STORAGE_GENERIC ;;
    allow-storage-tuple) echo NEVER_STORAGE_TUPLE ;;
    allow-function-parameter) echo NEVER_FUNCTION_PARAMETER ;;
    allow-storage-assoc) echo NEVER_STORAGE_ASSOC ;;
    allow-direct-alias) echo NEVER_ALIAS_DIRECT ;;
    allow-reserved-name) echo NEVER_RESERVED_NAME ;;
    allow-never-fallthrough) echo NEVER_BODY_DIVERGES ;;
    make-io-exit-bottom) echo IO_EXIT_UNIT ;;
    *) return 1 ;;
  esac
}

detect_jobs() {
  local raw="${DAWN_BUILTIN_TYPE_JOBS:-}"
  if [ -n "$raw" ]; then
    case "$raw" in
      ''|*[!0-9]*) echo "error: DAWN_BUILTIN_TYPE_JOBS must be a positive integer: $raw" >&2; exit 2 ;;
    esac
    [ "$raw" -ge 1 ] || { echo "error: DAWN_BUILTIN_TYPE_JOBS must be >= 1: $raw" >&2; exit 2; }
    printf '%s\n' "$raw"
    return
  fi
  local n=4
  if command -v python3 >/dev/null 2>&1; then
    n="$(python3 -c 'import os; print(len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1))' 2>/dev/null || echo 4)"
  elif command -v nproc >/dev/null 2>&1; then
    n="$(nproc 2>/dev/null || echo 4)"
  fi
  [ "$n" -gt 4 ] && n=4
  [ "$n" -lt 1 ] && n=1
  printf '%s\n' "$n"
}

run_builtin_mutant() { # name probe_jobs
  local name="$1"
  local probe_jobs="$2"
  local mutant="$work/$name"
  local marker
  marker=$(marker_of "$name") || fail "no assertion for mutant $name"
  new_mutant "$name"
  python3 "$root/scripts/builtin-type-contract/mutate.py" "$name" "$mutant"
  build_mutant "$name" "$probe_jobs"
  expect_marker "$name" "$marker" "$probe_jobs"
  rm -rf "$mutant/selfhost" "$mutant/compiler-plan" "$mutant/compiler.jar" "$mutant/dawnc"
}

# Per-mutant wall clock, when ITEM_TIMES names a file. The round-robin deal in
# matrix.txt is only as good as the costs it was computed from, and a mutant
# here is one whole compiler build plus a probe, so the costs are neither equal
# nor guessable by eye. Off by default and free when off.
timed_mutant() { # name probe_jobs
  local name="$1"
  local probe_jobs="$2"
  if [ -z "${ITEM_TIMES:-}" ]; then
    run_builtin_mutant "$name" "$probe_jobs"
    return
  fi
  local start end
  start=${EPOCHREALTIME/,/.}
  run_builtin_mutant "$name" "$probe_jobs"
  end=${EPOCHREALTIME/,/.}
  awk -v n="$name" -v a="$start" -v b="$end" 'BEGIN{printf "%s %.2f\n", n, b-a}' >> "$ITEM_TIMES"
}

run_mutant_worker() { # name probe_jobs
  local name="$1"
  local probe_jobs="$2"
  local mutant="$work/$name"
  local start end rc=0
  mkdir -p "$mutant"
  start=${EPOCHREALTIME/,/.}
  if ( run_builtin_mutant "$name" "$probe_jobs" ) > "$mutant/worker.out" 2>"$mutant/worker.err"; then
    rc=0
  else
    rc=$?
  fi
  end=${EPOCHREALTIME/,/.}
  printf '%s\n' "$rc" > "$mutant/worker.status"
  awk -v a="$start" -v b="$end" 'BEGIN{printf "%.2f\n", b-a}' > "$mutant/worker.secs"
}

JOBS="$(detect_jobs)"

"$dawn" --version > /dev/null
BUILD_DAWN="$dawn"
RUN_JAVA="${DAWN_JAVA:-java}"
if [ -n "$dawnc" ]; then
  "$cc_bin" -std=c11 -Wno-parentheses-equality -O0 -fwrapv -fexceptions \
    -fno-strict-aliasing -ffp-contract=off -pthread -I "$root/runtime/c" \
    -c -o "$work/dawn_rt_o0.o" "$root/runtime/c/dawn_rt.c"
  DAWN_PROBE_JOBS="$JOBS" python3 "$probe" --native "$dawnc"
else
  if [ -z "${DAWN_BIN:-}" ]; then
    HEAD_JAVA="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn")"
    HEAD_JAR="$root/build/dawn-selfhost.jar"
    printf '#!/bin/sh\nDAWN_STD="${DAWN_STD:-%s}" exec "%s" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -jar "%s" "$@"\n' \
      "$root/std" "$HEAD_JAVA" "$HEAD_JAR" > "$work/head-cli"
    chmod +x "$work/head-cli"
    BUILD_DAWN="$work/head-cli"
    RUN_JAVA="$HEAD_JAVA"
  fi
  DAWN_JAVA="$RUN_JAVA" DAWN_PROBE_JOBS="$JOBS" python3 "$probe" "$root/build/dawn-selfhost.jar"
fi

if [ -n "$only" ]; then
  found=0
  for name in "${mutants[@]}"; do
    if [ "$name" = "$only" ]; then
      timed_mutant "$name" "$JOBS"
      found=1
    fi
  done
  [ "$found" -eq 1 ] || fail "no mutant named $only"
else
  shard_begin builtin-type-contract
  selected=()
  position=0
  for name in "${mutants[@]}"; do
    if ! shard_skips "$position"; then
      selected+=("$name")
    fi
    position=$((position + 1))
  done

  if [ "$JOBS" -le 1 ] || [ "${#selected[@]}" -le 1 ]; then
    for name in "${selected[@]}"; do
      shard_record "$name"
      timed_mutant "$name" "$JOBS"
    done
  else
    pool_pids=()
    pool_running=0
    for name in "${selected[@]}"; do
      while [ "$pool_running" -ge "$JOBS" ]; do
        wait -n || true
        pool_running=$((pool_running - 1))
      done
      run_mutant_worker "$name" 1 &
      pool_pids+=("$!")
      pool_running=$((pool_running + 1))
    done
    for pid in "${pool_pids[@]}"; do
      wait "$pid" || true
    done
    for name in "${selected[@]}"; do
      mutant="$work/$name"
      if [ ! -f "$mutant/worker.status" ] || [ "$(cat "$mutant/worker.status")" != 0 ]; then
        [ -f "$mutant/worker.out" ] && cat "$mutant/worker.out"
        [ -f "$mutant/worker.err" ] && cat "$mutant/worker.err" >&2
        exit 1
      fi
      shard_record "$name"
      cat "$mutant/worker.out"
      if [ -n "${ITEM_TIMES:-}" ] && [ -f "$mutant/worker.secs" ]; then
        printf '%s %s\n' "$name" "$(cat "$mutant/worker.secs")" >> "$ITEM_TIMES"
      fi
    done
  fi
  shard_report "${#mutants[@]}"
fi
