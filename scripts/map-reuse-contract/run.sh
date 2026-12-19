#!/usr/bin/env bash
# Contract tests for reuse on the hash-trie write path and through a record
# update that owns it (perceus-design.md 6.4 and 6.6).
#
#   ./scripts/map-reuse-contract/run.sh
#   ./scripts/map-reuse-contract/run.sh --dawnc <native dawnc>
#
# `scripts/array-contract` already budgets an `array_with` in-place rate, and
# it cannot see this one. Its workload accumulates with `++`, so every
# `array_with` call it counts comes from `std/pvec.push_tail`; `map.insert`
# and `set.insert` reach the same primitive through `std/hamt.node_put`, and
# the two rates move independently. They did: the borrowed-parameter
# inference took the hamt rate from 43% to 14% across a self-compile and
# array-contract measured the identical 11241/11241 on both sides of it. A
# gate that has never seen a red is not evidence, and that one had never been
# pointed at this axis at all.
#
# What the rate is about. Perceus reuse on a persistent structure works by
# letting the container die early so the child it was holding becomes unique,
# which is what lets the trie descent write into a node instead of copying it.
# A borrowed parameter is never released in the callee, so borrowing the map
# in `std/hamt.assoc` keeps the whole spine at rc >= 2 and every level of the
# descent copies. Nothing about the program's answer changes -- which is why
# the `finished` control below has to stay green under the mutant, and why
# this needs a counter for an oracle rather than an output.
#
# The direct leg's original budget sat between the rebuild-shape rule's
# 249,936 in-place / 432,416 copied (36.6%) and a borrowed `std/hamt.assoc`'s
# 0/682,352 (0.0%). After node_put began stealing its descent child (#31), the
# clean workload is 682,352/682,352 (100%) and the borrowed mutant remains 0%;
# 95% holds that independently measured gain with room for small workload
# drift.
#
# A second workload puts the same accumulator in `State { ..st, values:
# map.insert(st.values, ...) }`. After the #30 scheduling fix it measures
# 199,968/566,176 (35.3%) before #31 and 566,176/566,176 (100%) after it; a
# private compiler with the scheduling call removed measures 0/566,176 while
# still printing the same answer. Its 95% budget and source mutant make the
# record lifetime independently observable. The direct leg stays green under
# that mutant, proving the failure is not manufactured by breaking hamt itself.
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/map-reuse-contract"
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

# Each rate keeps its own measured band. child_steal_taken's direct-leg
# baselines are clean 682,352/682,352 stolen, get-hamt-child-again 0/0, and
# borrow-hamt-assoc-again 0/682,352; 95% preserves the clean 100% result while
# both mutants stay red, including the zero-call case that has no rate.
hamt_rate_budget=95
steal_rate_budget=95
record_rate_budget=95

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

default_jobs() {
  python3 - <<'PY'
import os
try:
    n = len(os.sched_getaffinity(0))
except AttributeError:
    n = os.cpu_count() or 1
print(max(1, min(4, n)))
PY
}

jobs="${DAWN_MAP_REUSE_JOBS:-$(default_jobs)}"
case "$jobs" in
  ''|*[!0-9]*|0) fail "invalid DAWN_MAP_REUSE_JOBS: $jobs (must be a positive integer)" ;;
esac

if [ -n "$dawnc" ]; then
  emitc_subcmd="emitc"
  compiler_cli="$dawnc"
  mkdir -p "$work/mutant-o0-cache"
  CC="$cc_bin" python3 -B "$root/scripts/cc-mutant-units.py" \
    --opt O0 --runtime "$root/runtime/c" \
    --compile-rt-obj "$work/dawn_rt_o0.o"
else
  emitc_subcmd="__emitc"
  # Warm the selfhost JAR once and reuse the exact JDK resolved by the launcher
  # with C1/SerialGC for short-lived compiler driver invocations (build / __emitc);
  # emitted C and native -O2 probe compilation flags are unchanged.
  "$root/bin/dawn" --version > /dev/null
  java_bin="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn" --version 2>/dev/null || true)"
  compiler_cli="$root/bin/dawn"
  if [ -n "$java_bin" ] && [ -x "$java_bin" ] && [ -f "$root/build/dawn-selfhost.jar" ]; then
    compiler_cli="$work/compiler-cli"
    cat > "$compiler_cli" <<EOF
#!/bin/sh
exec "$java_bin" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$root/build/dawn-selfhost.jar" "\$@"
EOF
    chmod +x "$compiler_cli"
  else
    java_bin="java"
  fi
fi

# Precompile untouched runtime/c/dawn_rt.c once with exact -O2 probe flags;
# all direct and record legs link the unmutated runtime.
cc_o2_flags=(-std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread
  -Wall -Wextra -Werror
  -Wno-unused-variable -Wno-unused-but-set-variable
  -Wno-unused-parameter -Wno-unused-label -Wno-parentheses-equality)
"$cc_bin" "${cc_o2_flags[@]}" -I "$root/runtime/c" \
  -c -o "$work/dawn_rt_o2.o" "$root/runtime/c/dawn_rt.c"

# Emit, compile and run the direct-hamt workload, appending one
# `red <mutation> <assert>` line per failed assertion to <obs-file>. $1 is the
# label ("" for the clean run), $2 the DAWN_RC_MODE_FLIPS spec ("" for none),
# $3 the compiler CLI, $4 the obs file, and $5 optional std dir.
observed="$work/observed.txt"
: > "$observed"
run_leg() { # label flips compiler obs-file [std-dir]
  local label="$1" flips="$2" compiler="$3" obs="$4" std_dir="${5:-}"
  local std_args=()
  [ -z "$std_dir" ] || std_args=(--std "$std_dir")
  local dir="$work/${label:-clean}/direct"
  mkdir -p "$dir"
  DAWN_RC_MODE_FLIPS="$flips" "$compiler" "$emitc_subcmd" "${std_args[@]}" "$here/insert_native.dawn" \
    -o "$dir/insert.c"
  "$cc_bin" "${cc_o2_flags[@]}" \
    -I "$root/runtime/c" \
    -o "$dir/insert" "$dir/insert.c" "$work/dawn_rt_o2.o" -lm

  # a native binary has no -Xmx to fall back on, so cap it before trusting it
  ( ulimit -v 4000000 && DAWN_RC_STATS=1 timeout 300 "$dir/insert" \
      > "$dir/out.txt" 2> "$dir/err.txt" ) || true

  # `finished`: the workload computed its answer. A mode decision may not
  # touch this, mutated or not.
  if grep -q '^done 200000 50000$' "$dir/out.txt"; then
    echo "     finished       ok"
  else
    echo "     finished       FAIL"
    [ -z "$label" ] || printf 'red\t%s\t%s\n' "$label" finished >> "$obs"
  fi

  local stats in_place copied stolen steal_dup total pct steal_total steal_pct
  stats="$(grep '^rc-stats:' "$dir/err.txt" || true)"
  read -r in_place copied stolen steal_dup <<EOF
$(printf '%s\n' "$stats" | sed -n \
  's/^rc-stats: array_with in-place \([0-9]*\), copied \([0-9]*\), array_steal taken \([0-9]*\), dup \([0-9]*\),.*$/\1 \2 \3 \4/p')
EOF
  [ -n "${copied:-}" ] || fail "no rc-stats line in ${label:-the clean run}'s stderr"
  total=$((in_place + copied))
  [ "$total" -gt 0 ] || fail "${label:-the clean run} made no array_with calls at all"
  pct=$((in_place * 100 / total))

  # `hamt_in_place`: the descent writes into the node it owns.
  if [ "$((in_place * 100))" -ge "$((total * hamt_rate_budget))" ]; then
    echo "     hamt_in_place  ok    ${in_place}/${total} in place (${pct}%)"
  else
    echo "     hamt_in_place  FAIL  ${in_place}/${total} in place (${pct}%, budget ${hamt_rate_budget}%)"
    [ -z "$label" ] || printf 'red\t%s\t%s\n' "$label" hamt_in_place >> "$obs"
    [ -n "$label" ] ||
      fail "the map/set write path lost in-place reuse. See c/infer.proj_demands
      and docs/perceus-design.md 6.4; scripts/array-contract cannot see this."
  fi

  steal_total=$((stolen + steal_dup))
  steal_pct=$((stolen * 100 / (steal_total == 0 ? 1 : steal_total)))
  if [ "$steal_total" -gt 0 ] &&
      [ "$((stolen * 100))" -ge "$((steal_total * steal_rate_budget))" ]; then
    echo "     child_steal_taken  ok    ${stolen}/${steal_total} taken (${steal_pct}%)"
  else
    echo "     child_steal_taken  FAIL  ${stolen}/${steal_total} taken (${steal_pct}%, budget ${steal_rate_budget}%)"
    [ -z "$label" ] || printf 'red\t%s\t%s\n' "$label" child_steal_taken >> "$obs"
    [ -n "$label" ] ||
      fail "hamt.node_put stopped stealing its descent child"
  fi
}

# The focused #30 leg. Its only difference from the direct accumulator is one
# record owner around the map; without c/rc.dawn's projection scheduling the
# answer stays correct but every hamt root arrives shared. Keeping the two
# programs separate makes `hamt_in_place` a negative control for the record
# mutant instead of letting one aggregate percentage hide which layer moved.
run_record_leg() { # label flips compiler obs-file [std-dir]
  local label="$1" flips="$2" compiler="$3" obs="$4" std_dir="${5:-}"
  local std_args=()
  [ -z "$std_dir" ] || std_args=(--std "$std_dir")
  local dir="$work/${label:-clean}/record"
  mkdir -p "$dir"
  DAWN_RC_MODE_FLIPS="$flips" "$compiler" "$emitc_subcmd" "${std_args[@]}" "$here/record_update_native.dawn" \
    -o "$dir/record.c"
  "$cc_bin" "${cc_o2_flags[@]}" \
    -I "$root/runtime/c" \
    -o "$dir/record" "$dir/record.c" "$work/dawn_rt_o2.o" -lm

  ( ulimit -v 4000000 && DAWN_RC_STATS=1 timeout 300 "$dir/record" \
      > "$dir/out.txt" 2> "$dir/err.txt" ) || true

  if grep -q '^done 200000 7$' "$dir/out.txt"; then
    echo "     record_finished  ok"
  else
    echo "     record_finished  FAIL"
    [ -z "$label" ] || printf 'red\t%s\t%s\n' "$label" record_finished >> "$obs"
  fi

  local stats in_place copied total pct
  stats="$(grep '^rc-stats:' "$dir/err.txt" || true)"
  read -r in_place copied <<EOF
$(printf '%s\n' "$stats" | sed -n \
  's/^rc-stats: array_with in-place \([0-9]*\), copied \([0-9]*\),.*$/\1 \2/p')
EOF
  [ -n "${copied:-}" ] || fail "no rc-stats line in ${label:-the clean run}'s record stderr"
  total=$((in_place + copied))
  [ "$total" -gt 0 ] || fail "${label:-the clean run}'s record made no array_with calls"
  pct=$((in_place * 100 / total))
  if [ "$((in_place * 100))" -ge "$((total * record_rate_budget))" ]; then
    echo "     record_spread_in_place  ok    ${in_place}/${total} in place (${pct}%)"
  else
    echo "     record_spread_in_place  FAIL  ${in_place}/${total} in place (${pct}%, budget ${record_rate_budget}%)"
    [ -z "$label" ] || printf 'red\t%s\t%s\n' "$label" record_spread_in_place >> "$obs"
    [ -n "$label" ] ||
      fail "record-update lowering kept the spread owner alive across map.insert"
  fi
}

# The roster the matrix names has to be the roster this script checks, or the
# comparison below is between two different questions.
awk -F '\t' '$1 == "assert" { print $2 }' "$here/matrix.txt" > "$work/roster.txt"
printf 'finished\nhamt_in_place\nchild_steal_taken\nrecord_finished\nrecord_spread_in_place\n' > "$work/ran.txt"
diff -u "$work/roster.txt" "$work/ran.txt" ||
  fail "matrix.txt names a different assertion roster than run.sh checks"
awk -F '\t' '$1 == "role" { print $2 }' "$here/matrix.txt" > "$work/mutants.txt"
printf 'borrow-hamt-assoc-again\nkeep-record-spread-source\nget-hamt-child-again\n' > "$work/mutants.ran.txt"
diff -u "$work/mutants.txt" "$work/mutants.ran.txt" ||
  fail "matrix.txt names a different mutant roster than run.sh executes"

run_clean_group() {
  mkdir -p "$work/clean"
  : > "$work/clean/obs.txt"
  run_leg "" "" "$compiler_cli" "$work/clean/obs.txt"
  run_record_leg "" "" "$compiler_cli" "$work/clean/obs.txt"
}

run_borrow_group() {
  local mutation=borrow-hamt-assoc-again
  local spec='std/hamt:assoc:3:0=both'
  mkdir -p "$work/$mutation"
  : > "$work/$mutation/obs.txt"
  run_leg "$mutation" "$spec" "$compiler_cli" "$work/$mutation/obs.txt"
  run_record_leg "$mutation" "$spec" "$compiler_cli" "$work/$mutation/obs.txt"
}

run_spread_group() {
  local mutation=keep-record-spread-source
  local mdir="$work/$mutation/compiler"
  mkdir -p "$mdir"
  : > "$work/$mutation/obs.txt"
  if [ -n "$dawnc" ]; then
    local native_entry
    native_entry="$(python3 -B "$root/scripts/native-source-tree.py" "$mdir/src")"
    # The anchor lives in mutate.py, so mutation-anchor-preflight.py proves it
    # matches exactly once before any build, not only when this contract runs.
    python3 "$here/mutate.py" "$mutation" "$mdir/src"
    mkdir -p "$mdir/c"
    if ! "$dawnc" emitc "$native_entry" --split "$mdir/c" \
        > "$mdir/build.out" 2>&1 ||
        ! CC="$cc_bin" python3 -B "$root/scripts/cc-mutant-units.py" \
          --opt O0 --cache-dir "$work/mutant-o0-cache" \
          --rt-obj "$work/dawn_rt_o0.o" --jobs "$jobs" \
          --runtime "$root/runtime/c" -o "$mdir/dawn" "$mdir/c" \
          >> "$mdir/build.out" 2>&1; then
      cat "$mdir/build.out" >&2
      fail "$mutation did not compile"
    fi
    rm -rf "$mdir/c" "$mdir/src"
  else
    cp -R "$root/selfhost" "$mdir/selfhost"
    cp -R "$root/compiler-plan" "$mdir/compiler-plan"
    ln -s "$root/packages" "$mdir/packages"
    # The anchor lives in mutate.py, so mutation-anchor-preflight.py proves it
    # matches exactly once before any build, not only when this contract runs.
    python3 "$here/mutate.py" "$mutation" "$mdir"
    if ! "$compiler_cli" build "$mdir/selfhost" -o "$mdir/compiler.jar" \
        > "$mdir/build.out" 2>&1; then
      cat "$mdir/build.out" >&2
      fail "$mutation did not compile"
    fi
    printf '#!/bin/sh\nexec "%s" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "%s" "$@"\n' \
      "$java_bin" "$mdir/compiler.jar" > "$mdir/dawn"
    chmod +x "$mdir/dawn"
  fi
  run_leg "$mutation" "" "$mdir/dawn" "$work/$mutation/obs.txt"
  run_record_leg "$mutation" "" "$mdir/dawn" "$work/$mutation/obs.txt"
}

run_get_child_group() {
  local mutation=get-hamt-child-again
  local sdir="$work/$mutation/std"
  mkdir -p "$work/$mutation"
  : > "$work/$mutation/obs.txt"
  cp -R "$root/std" "$sdir"
  python3 "$here/mutate.py" "$mutation" "$work/$mutation"
  run_leg "$mutation" "" "$compiler_cli" "$work/$mutation/obs.txt" "$sdir"
  run_record_leg "$mutation" "" "$compiler_cli" "$work/$mutation/obs.txt" "$sdir"
}

# Schedule all 4 independent groups in LPT order (the compiler-build mutant
# first) across a bounded pool, then replay stdout and fail-closed checks in
# exact original order.
mkdir -p "$work/logs"
running=0
launch_group() { # id fn
  local id="$1" fn="$2"
  while [ "$running" -ge "$jobs" ]; do
    wait -n || true
    running=$((running - 1))
  done
  (
    (
      set -euo pipefail
      "$fn"
    ) > "$work/logs/$id.out" 2> "$work/logs/$id.err"
    printf '%d\n' "$?" > "$work/logs/$id.rc"
  ) &
  running=$((running + 1))
}

launch_group keep-record-spread-source run_spread_group
launch_group clean run_clean_group
launch_group borrow-hamt-assoc-again run_borrow_group
launch_group get-hamt-child-again run_get_child_group
while [ "$running" -gt 0 ]; do
  wait -n || true
  running=$((running - 1))
done

echo "== clean =="
cat "$work/logs/clean.out"
rc="$(cat "$work/logs/clean.rc" 2>/dev/null || echo 1)"
if [ "$rc" != "0" ]; then
  cat "$work/logs/clean.err" >&2
  exit "$rc"
fi

echo "== mutants =="
for mutation in borrow-hamt-assoc-again keep-record-spread-source get-hamt-child-again; do
  echo "  $mutation"
  cat "$work/logs/$mutation.out"
  rc="$(cat "$work/logs/$mutation.rc" 2>/dev/null || echo 1)"
  if [ "$rc" != "0" ]; then
    cat "$work/logs/$mutation.err" >&2
    exit "$rc"
  fi
  case "$mutation" in
    borrow-hamt-assoc-again)
      cmp -s "$work/clean/direct/insert.c" "$work/$mutation/direct/insert.c" &&
        fail "$mutation changed nothing"
      ;;
    keep-record-spread-source)
      cmp -s "$work/clean/record/record.c" "$work/$mutation/record/record.c" &&
        fail "$mutation changed no record-update C"
      ;;
    get-hamt-child-again)
      cmp -s "$work/clean/direct/insert.c" "$work/$mutation/direct/insert.c" &&
        fail "$mutation changed no hamt C"
      ;;
  esac
  cat "$work/$mutation/obs.txt" >> "$observed"
done

expected="$work/expected.txt"
awk -F '\t' '$1 == "red" { print }' "$here/matrix.txt" | LC_ALL=C sort > "$expected"
LC_ALL=C sort -o "$observed" "$observed"
diff -u "$expected" "$observed" || fail "the observed red set differs from matrix.txt"

# A control may not be red under any mutant, and an owner has to be red under
# its own and no other -- which is what "owns" means.
while IFS=$'\t' read -r _ assertion; do
  grep -q "	${assertion}\$" "$observed" &&
    fail "a mutant reddened the control $assertion"
done < <(awk -F '\t' '$1 == "control" { print }' "$here/matrix.txt")
while IFS=$'\t' read -r _ mutation owner; do
  [ "$(grep -Fxc "$(printf 'red\t%s\t%s' "$mutation" "$owner")" "$observed")" -eq 1 ] ||
    fail "$mutation does not redden the assertion it owns"
done < <(awk -F '\t' '$1 == "owner" { print }' "$here/matrix.txt")

echo "map reuse contract ok"
