#!/usr/bin/env bash
# Hold the two Display layering rules with a mutant apiece, and prove each one
# reddens the rule it is about and nothing else.
#
#   ./scripts/display-layering-contract/run.sh
#   ./scripts/display-layering-contract/run.sh --dawnc <native dawnc>
#
# Two tracked files and no `--record` for either. `probe.expect` is the labelled
# answer the rules require; `matrix.txt` is the declaration of which mutant
# reddens which label, which run.sh then checks against what actually happened.
# Both are edited by hand: a recording of either would be the harness agreeing
# with itself.
#
# The rules, both in `to_str` (selfhost/src/ir/lower.dawn):
#   - a `Display` impl decides the top-level rendering, in place of the `Show`
#     the value would otherwise render through;
#   - the `Display` is the type's own: an opaque type without one renders
#     through its own `Show`, never through a `Display` from a layer below
#     (an opaque type inherits no rendering from its target since 2026-09-24).
#
# Why a mutant harness and not just an expectation: `probe.expect` being green
# says the compiler agrees with it today, not that anything would notice if the
# rules were dropped. Both mutants below compile, run, and print an answer -- a
# plausible wrong one -- which is the shape of defect an expectation alone
# cannot distinguish from an absent check.
#
# JVM only, deliberately. Both rules live in shared Core, so the two backends
# would agree on a broken answer and comparing them proves nothing here; the
# two-backend claim is scripts/spike-native/display_layers.dawn, which says the
# same things without labels. What this harness buys instead is the assertion
# partition: a labelled probe so two mutants can be told apart by which rule
# they broke.
set -euo pipefail

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/display-layering-contract"
probe="$here/probe.dawn"
expect="$here/probe.expect"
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

custom_dawn=0
if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
  custom_dawn=1
  dawn="$dawnc"
else
  if [ -n "${DAWN_BIN:-}" ]; then
    custom_dawn=1
  fi
  dawn=${DAWN_BIN:-"$root/bin/dawn"}
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/display-layering-contract.XXXXXX")
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

detect_jobs() {
  if [ "${DAWN_DISPLAY_LAYERING_JOBS+x}" = x ]; then
    case "$DAWN_DISPLAY_LAYERING_JOBS" in
      ''|*[!0-9]*|0)
        fail "DAWN_DISPLAY_LAYERING_JOBS must be a positive integer, got: $DAWN_DISPLAY_LAYERING_JOBS"
        ;;
    esac
    printf '%s\n' "$DAWN_DISPLAY_LAYERING_JOBS"
    return
  fi
  python3 -c '
import os
try:
    n = len(os.sched_getaffinity(0))
except AttributeError:
    n = os.cpu_count() or 1
print(max(1, min(4, n)))
'
}

jobs=$(detect_jobs)

control=show_stays_the_nested_rendering

python3 "$here/matrix_check.py" --self-test
python3 "$here/matrix_check.py" "$here/matrix.txt"
python3 "$here/probe_check.py" --self-test

mapfile -t assertions < <(python3 "$here/probe_check.py" --labels)
[ "${#assertions[@]}" -eq 3 ] || fail "expected three assertions, got ${#assertions[@]}"

mapfile -t mutations < <(awk -F '\t' '$1 == "role" { print $2 }' "$here/matrix.txt")
[ "${#mutations[@]}" -eq 2 ] || fail "expected two mutations, got ${#mutations[@]}"

version_answers() { # output-file
  local output=$1 lines
  lines=$(wc -l < "$output" | tr -d ' ')
  if [ -n "$dawnc" ]; then
    [ "$lines" -eq 1 ] && grep -Eq '^dawnc [^[:space:]].*$' "$output"
  else
    [ "$lines" -eq 1 ] && grep -Eq '^dawn [^[:space:]].*$' "$output"
  fi
}
if [ -n "$dawnc" ]; then
  printf 'dawnc self-test\n' > "$work/version-good"
else
  printf 'dawn self-test\n' > "$work/version-good"
fi
: > "$work/version-empty"
printf 'compiler self-test\n' > "$work/version-wrong"
version_answers "$work/version-good" || fail "version output shape rejects dawn output"
if version_answers "$work/version-empty"; then
  fail "version output shape accepts empty output"
fi
if version_answers "$work/version-wrong"; then
  fail "version output shape accepts an unrelated line"
fi

# Run the probe with one compiler and print `<assertion> PASS|FAIL` per line.
# A compiler that cannot run the probe at all fails every assertion, which is
# what makes "the mutant broke the build" impossible to read as evidence: the
# caller checks the red set against the matrix, and all-red matches neither row.
assess() { # compiler tag
  local compiler=$1 tag=$2 dir rc a
  dir="$work/assess-$tag"
  mkdir -p "$dir"
  rc=0
  if [ -n "$dawnc" ]; then
    "$compiler" run -O0 --std "$root/std" "$probe" > "$dir/out" 2> "$dir/err" || rc=$?
  else
    "$compiler" run --std "$root/std" "$probe" > "$dir/out" 2> "$dir/err" || rc=$?
  fi
  for a in "${assertions[@]}"; do
    if [ "$rc" -ne 0 ]; then
      echo "$a FAIL"
    elif python3 "$here/probe_check.py" "$a" "$expect" "$dir/out" \
        > "$dir/$a.out" 2> "$dir/$a.err"; then
      echo "$a PASS"
    else
      echo "$a FAIL"
    fi
  done
}

"$dawn" --version > /dev/null

# Reuse the warmed compiler jar and resolved JVM with fast short-lived compiler
# flags (C1 + SerialGC) when driving the default launcher; keep explicit
# DAWN_BIN overrides intact.
compiler_java="java"
build_dawn="$dawn"
if [ "$custom_dawn" -eq 0 ] && [ -f "$root/build/dawn-selfhost.jar" ]; then
  resolved_java=$(DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn" --version 2>/dev/null | head -n 1 || true)
  if [ -n "$resolved_java" ] && [ -x "$resolved_java" ]; then
    compiler_java="$resolved_java"
  fi
  cat > "$work/compiler-dawn" <<EOF
#!/bin/sh
exec "$compiler_java" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$root/build/dawn-selfhost.jar" "\$@"
EOF
  chmod +x "$work/compiler-dawn"
  build_dawn="$work/compiler-dawn"
fi

if [ -n "$dawnc" ]; then
  "$cc_bin" -std=c11 -Wno-parentheses-equality -O0 -fwrapv -fexceptions \
    -fno-strict-aliasing -ffp-contract=off -pthread -I "$root/runtime/c" \
    -c -o "$work/dawn_rt_o0.o" "$root/runtime/c/dawn_rt.c"
fi

build_native_compiler() { # source-dir output-bin build-log
  local source_dir=$1 output_bin=$2 build_log=$3
  local c_dir="$output_bin.units"
  local cc_jobs=$(( jobs / 2 ))
  if [ "$cc_jobs" -lt 1 ]; then cc_jobs=1; fi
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
  python3 - "$c_dir" "$root/runtime/c" "$work/dawn_rt_o0.o" "$output_bin" "$cc_jobs" \
      >> "$build_log" 2>&1 <<'PY'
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

with tempfile.TemporaryDirectory(prefix="dawn-display-cc-") as objdir:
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
}

run_baseline_job() {
  local baseline
  baseline=$(assess "$build_dawn" baseline)
  printf '%s\n' "$baseline" | while read -r name state; do
    [ "$state" = PASS ] || fail "$name: the real compiler does not satisfy the contract"
  done
  printf '%s\n' "$baseline" | sed 's/ PASS$//;s/^/OK   /'
}

run_mutation_job() {
  local mutation=$1
  local mutant="$work/$mutation"
  local mobserved="$mutant/observed.txt"
  local owner needle
  mkdir -p "$mutant"
  : > "$mobserved"
  cp -R "$root/selfhost" "$mutant/selfhost"
  ln -s "$root/packages" "$mutant/packages"
  ln -s "$root/compiler-plan" "$mutant/compiler-plan"
  python3 "$here/mutate.py" "$mutation" "$mutant"

  if [ -n "$dawnc" ]; then
    if ! build_native_compiler "$mutant/selfhost" "$mutant/dawn" "$mutant/build.out"; then
      cat "$mutant/build.out" >&2
      fail "$mutation mutant did not compile"
    fi
    if ! "$mutant/dawn" --version > "$mutant/version.out" 2>&1; then
      cat "$mutant/version.out" >&2
      fail "$mutation mutant compiled but --version exited nonzero"
    fi
    if ! version_answers "$mutant/version.out"; then
      cat "$mutant/version.out" >&2
      fail "$mutation mutant --version did not print one dawn version line"
    fi
  else
    if ! "$build_dawn" build "$mutant/selfhost" -o "$mutant/compiler.jar" \
        > "$mutant/build.out" 2>&1; then
      cat "$mutant/build.out" >&2
      fail "$mutation mutant did not compile"
    fi
    if ! "$compiler_java" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 \
        -jar "$mutant/compiler.jar" --version > "$mutant/version.out" 2>&1; then
      cat "$mutant/version.out" >&2
      fail "$mutation mutant compiled but --version exited nonzero"
    fi
    if ! version_answers "$mutant/version.out"; then
      cat "$mutant/version.out" >&2
      fail "$mutation mutant --version did not print one dawn version line"
    fi
    cat > "$mutant/dawn" <<EOF
#!/bin/sh
exec "$compiler_java" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$mutant/compiler.jar" "\$@"
EOF
    chmod +x "$mutant/dawn"
  fi

  assess "$mutant/dawn" "$mutation" | while read -r name state; do
    if [ "$state" = FAIL ]; then printf 'red\t%s\t%s\n' "$mutation" "$name"; fi
  done >> "$mobserved"

  owner=$(awk -F '\t' -v m="$mutation" '$1 == "owner" && $2 == m { print $3 }' \
    "$here/matrix.txt")
  [ -n "$owner" ] || fail "$mutation has no owner row in matrix.txt"
  needle=$'red\t'"$mutation"$'\t'"$owner"
  [ "$(grep -Fxc "$needle" "$mobserved")" -eq 1 ] ||
    fail "$mutation did not redden the assertion it owns ($owner)"
  if grep -Fq $'red\t'"$mutation"$'\t'"$control" "$mobserved"; then
    fail "$mutation reddened the static control ($control)"
  fi
  echo "PASS  $mutation builds, answers --version, and turns $owner red"
}

wait_slot() {
  while [ "$(jobs -rp | wc -l)" -ge "$jobs" ]; do
    wait -n 2>/dev/null || true
  done
}

task_pids=()
base_dir="$work/task-baseline"
mkdir -p "$base_dir"
wait_slot
(
  set +e
  ( set -euo pipefail; run_baseline_job ) > "$base_dir/out" 2> "$base_dir/err"
  rc=$?
  printf '%s\n' "$rc" > "$base_dir/rc"
  exit "$rc"
) &
task_pids+=("$!")

mut_task_dirs=()
for mutation in "${mutations[@]}"; do
  wait_slot
  tdir="$work/task-$mutation"
  mkdir -p "$tdir"
  mut_task_dirs+=("$tdir")
  (
    set +e
    ( set -euo pipefail; run_mutation_job "$mutation" ) > "$tdir/out" 2> "$tdir/err"
    rc=$?
    printf '%s\n' "$rc" > "$tdir/rc"
    exit "$rc"
  ) &
  task_pids+=("$!")
done

for pid in "${task_pids[@]}"; do
  wait "$pid" || true
done

if [ ! -s "$base_dir/rc" ]; then
  [ -s "$base_dir/err" ] && cat "$base_dir/err" >&2
  fail "baseline worker did not record an exit status"
fi
base_rc=$(cat "$base_dir/rc")
if [ "$base_rc" -ne 0 ]; then
  [ -s "$base_dir/err" ] && cat "$base_dir/err" >&2
  exit "$base_rc"
fi
cat "$base_dir/out"

observed="$work/observed.txt"
: > "$observed"
for i in "${!mutations[@]}"; do
  mutation="${mutations[$i]}"
  tdir="${mut_task_dirs[$i]}"
  if [ ! -s "$tdir/rc" ]; then
    [ -s "$tdir/err" ] && cat "$tdir/err" >&2
    fail "$mutation worker did not record an exit status"
  fi
  mrc=$(cat "$tdir/rc")
  if [ "$mrc" -ne 0 ]; then
    [ -s "$tdir/err" ] && cat "$tdir/err" >&2
    exit "$mrc"
  fi
  cat "$work/$mutation/observed.txt" >> "$observed"
  cat "$tdir/out"
done

expected="$work/expected.txt"
awk -F '\t' '$1 == "red" { print }' "$here/matrix.txt" | LC_ALL=C sort > "$expected"
LC_ALL=C sort "$observed" > "$work/observed-sorted.txt"
if ! diff -u "$expected" "$work/observed-sorted.txt"; then
  fail "the observed red set differs from matrix.txt"
fi

echo "display layering contract ok"
