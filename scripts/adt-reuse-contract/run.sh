#!/usr/bin/env bash
# The ADT reset/reuse contract (docs/perceus-reuse-design.md 4.2, 6.3).
#
#   ./scripts/adt-reuse-contract/run.sh
#   ./scripts/adt-reuse-contract/run.sh --dawnc <native dawnc>
#
# Reuse is invisible from the program: it prints the same bytes with or
# without it, and a stale read of a reused block is not an AddressSanitizer
# report because the block stays allocated. So this reads three different
# things, and each of them needs its own oracle.
#
#   answers      stdout against expected.txt, recorded from the compiler before
#                reuse existed. The shared-tree witness lives here: an old tree
#                is kept alive across `incr`, and a reuse that rebuilt a node
#                somebody else still held changes its sum.
#   finished     exit status, AddressSanitizer and LeakSanitizer over the same
#                runs, which include a suspension between a reset and its reuse
#                (`ask`, an effect handler) and a caught panic between them
#                (`boom`). The token is an ordinary owned local, and these are
#                the paths that make sure the frame's cleanup agrees.
#   rates        the runtime's counters, read as a difference between two sizes
#                of one workload so that setup cancels: a steady state of
#                `update` allocates no node at all, and `incr` over a tree or a
#                list reuses the node it visits (95% budget).
#
# The runtime is built with DAWN_REUSE_POISON, which fills a reset node's slots
# with a non-canonical word, so a field read that should have come before the
# reset faults instead of reading what the next owner has not written yet.
#
# Then one private compiler per mutation (mutate.py) and one private runtime
# (rc-contract/mutate.py), each taking away one thing; the red set each one
# produces has to be the one matrix.txt records, owner included. The green of
# a gate that has never seen a red is not evidence.
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/adt-reuse-contract"
cc_bin="${CC:-cc}"
rate_budget=95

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

jobs="${DAWN_ADT_REUSE_JOBS:-$(default_jobs)}"
case "$jobs" in
  ''|*[!0-9]*|0) fail "invalid DAWN_ADT_REUSE_JOBS: $jobs (must be a positive integer)" ;;
esac

observed="$work/observed.txt"
: > "$observed"

# The runs, in the order expected.txt has their stdout. Every run is a
# separate process so each counter line belongs to one workload.
runs=("update 10000" "update 20000" "tree 2000 2" "tree 2000 12" "list 2000 2" "list 2000 12"
      "shared" "ask 200" "boom 200" "loopy" "steal")

# stat <err-file> <field>: taken, missed or allocs of one run.
stat() {
  case "$2" in
    taken) sed -n 's/^rc-stats:.*adt reuse taken \([0-9]*\), missed [0-9]*$/\1/p' "$1" ;;
    missed) sed -n 's/^rc-stats:.*adt reuse taken [0-9]*, missed \([0-9]*\)$/\1/p' "$1" ;;
    allocs) sed -n 's/^rc-contract: adt allocs \([0-9]*\)$/\1/p' "$1" ;;
    steal_unique) sed -n 's/^rc-stats: adt steal unique \([0-9]*\), shared [0-9]*$/\1/p' "$1" ;;
    steal_shared) sed -n 's/^rc-stats: adt steal unique [0-9]*, shared \([0-9]*\)$/\1/p' "$1" ;;
  esac
}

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
  # emitted C and native ASan probe flags are unchanged.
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

# Precompile untouched dawn_rt.c once for the clean leg and the compiler-only
# mutants; runtime mutants still compile their own mutated dawn_rt.c.
cc_asan_flags=(-std=c11 -g -O1 -fno-omit-frame-pointer -fwrapv -fexceptions
  -fno-strict-aliasing -ffp-contract=off -fsanitize=address -pthread -w
  -DDAWN_RC_CONTRACT -DDAWN_REUSE_POISON)
"$cc_bin" "${cc_asan_flags[@]}" -I "$root/runtime/c" \
  -c -o "$work/dawn_rt_asan.o" "$root/runtime/c/dawn_rt.c"

# judge <label> <compiler> <runtime-dir> <outdir> <obs-file>: one leg. Appends
# `red <label> <assertion>` lines to <obs-file> for a mutant and fails on a red
# clean leg.
judge() {
  local label="$1" compiler="$2" rt="$3" dir="$4" obs="$5"
  mkdir -p "$dir"
  : > "$obs"
  red_or_fail() {
    local assertion="$1" detail="$2"
    if [ -z "$label" ]; then
      echo "     $assertion  FAIL"
      [ -z "$detail" ] || printf '%s\n' "$detail" | sed -n '1,15p' >&2
      fail "$assertion is red on the production build"
    fi
    echo "     $assertion  red"
    printf 'red\t%s\t%s\n' "$label" "$assertion" >> "$obs"
  }

  if ! "$compiler" "$emitc_subcmd" "$here/probe.dawn" -o "$dir/probe.c" > "$dir/emit.out" 2>&1; then
    red_or_fail emits "$(tail -5 "$dir/emit.out")"
    return 0
  fi
  echo "     emits  ok"
  local rt_input="$rt/dawn_rt.c"
  if [ "$rt" = "$root/runtime/c" ]; then
    rt_input="$work/dawn_rt_asan.o"
  fi
  if ! "$cc_bin" "${cc_asan_flags[@]}" -I "$rt" \
      -o "$dir/probe" "$dir/probe.c" "$rt_input" -lm > "$dir/cc.out" 2>&1; then
    red_or_fail emits "$(tail -5 "$dir/cc.out")"
    return 0
  fi

  local i=0 bad="" a
  : > "$dir/stdout.txt"
  for a in "${runs[@]}"; do
    i=$((i + 1))
    local rc=0
    # shellcheck disable=SC2086
    ( ASAN_OPTIONS=detect_leaks=1 DAWN_RC_STATS=1 timeout 300 "$dir/probe" $a \
        >> "$dir/stdout.txt" 2> "$dir/err$i.txt" < /dev/null ) || rc=$?
    if [ "$rc" -ne 0 ] || grep -Eq 'ERROR: (Address|Leak)Sanitizer' "$dir/err$i.txt"; then
      bad="$bad
run '$a': exit $rc: $(grep -m1 -E 'ERROR|SUMMARY' "$dir/err$i.txt" || true)"
    fi
  done
  if [ -z "$bad" ]; then echo "     finished  ok"; else red_or_fail finished "$bad"; fi
  if diff -q "$here/expected.txt" "$dir/stdout.txt" > /dev/null; then
    echo "     answers  ok"
  else
    red_or_fail answers "$(diff "$here/expected.txt" "$dir/stdout.txt" | head -8)"
  fi

  # rates, as differences of two sizes of one workload (runs 1..2, 3..4, 5..6)
  local t1 t2 a1 a2 want
  t1=$(stat "$dir/err1.txt" taken); t2=$(stat "$dir/err2.txt" taken)
  a1=$(stat "$dir/err1.txt" allocs); a2=$(stat "$dir/err2.txt" allocs)
  if [ -n "$t1$t2$a1$a2" ] && [ "$a2" -eq "$a1" ] && [ "$((t2 - t1))" -eq 50000 ]; then
    echo "     update_zero_alloc  ok    +10000 steps: +$((t2 - t1)) reuses, +$((a2 - a1)) allocations"
  else
    red_or_fail update_zero_alloc "reuses ${t1:-?}->${t2:-?}, allocations ${a1:-?}->${a2:-?}"
  fi
  local pair name i1 i2 n reps
  for pair in "3:4:tree_reuse_rate:2000:10" "5:6:list_reuse_rate:2000:10"; do
    IFS=: read -r i1 i2 name n reps <<< "$pair"
    t1=$(stat "$dir/err$i1.txt" taken); t2=$(stat "$dir/err$i2.txt" taken)
    a1=$(stat "$dir/err$i1.txt" allocs); a2=$(stat "$dir/err$i2.txt" allocs)
    want=$((n * reps))
    if [ -n "$t1$t2$a1$a2" ] && [ "$(((t2 - t1) * 100))" -ge "$((want * rate_budget))" ] &&
        [ "$(((a2 - a1) * 100))" -le "$((want * (100 - rate_budget)))" ]; then
      echo "     $name  ok    $((t2 - t1))/$want visits reused, $((a2 - a1)) allocated"
    else
      red_or_fail "$name" "reuses ${t1:-?}->${t2:-?}, allocations ${a1:-?}->${a2:-?}, visits $want"
    fi
  done
  t1=$(stat "$dir/err8.txt" taken)
  if [ -n "$t1" ] && [ "$((t1 * 100))" -ge "$((200 * rate_budget))" ]; then
    echo "     ask_reuse  ok    $t1/200 reused across a suspension"
  else
    red_or_fail ask_reuse "reuses ${t1:-?} of 200"
  fi
  # Stealing must actually run on both paths, or the steal case's answers say
  # nothing about either: the unique tree and the shared one each take it.
  t1=$(stat "$dir/err11.txt" steal_unique); t2=$(stat "$dir/err11.txt" steal_shared)
  if [ -n "$t1$t2" ] && [ "$t1" -gt 0 ] && [ "$t2" -gt 0 ]; then
    echo "     steal_paths  ok    $t1 unique, $t2 shared"
  else
    red_or_fail steal_paths "unique ${t1:-?}, shared ${t2:-?}"
  fi
}

# The rosters the matrix names have to be the ones checked here.
awk -F '\t' '$1 == "assert" { print $2 }' "$here/matrix.txt" > "$work/roster.txt"
printf 'emits\nfinished\nanswers\nupdate_zero_alloc\ntree_reuse_rate\nlist_reuse_rate\nask_reuse\nsteal_paths\n' > "$work/ran.txt"
diff -u "$work/roster.txt" "$work/ran.txt" ||
  fail "matrix.txt names a different assertion roster than run.sh checks"
mutations=(pairing-off reuse-leaks-the-token reset-keeps-the-slot reuse-across-loops
           steal-mask-dropped steal-mask-all)
rt_mutations=(reset-ignores-sharing steal-releases-stolen steal-shared-forgets-the-count)
awk -F '\t' '$1 == "role" && $3 == "counted" { print $2 }' "$here/matrix.txt" > "$work/mutants.txt"
printf '%s\n' "${mutations[@]}" > "$work/mutants.ran.txt"
diff -u "$work/mutants.txt" "$work/mutants.ran.txt" ||
  fail "matrix.txt names a different mutant roster than run.sh executes"

run_compiler_mutant_task() { # mutation
  local m="$1" mdir="$work/$1/compiler"
  mkdir -p "$mdir" "$work/$m/task"
  if [ -n "$dawnc" ]; then
    local native_entry
    native_entry="$(python3 -B "$root/scripts/native-source-tree.py" "$mdir/src")"
    python3 "$here/mutate.py" "$m" "$mdir/src"
    mkdir -p "$mdir/c"
    if ! "$dawnc" emitc "$native_entry" --split "$mdir/c" > "$mdir/build.out" 2>&1 ||
        ! CC="$cc_bin" python3 -B "$root/scripts/cc-mutant-units.py" \
          --opt O0 --cache-dir "$work/mutant-o0-cache" \
          --rt-obj "$work/dawn_rt_o0.o" --jobs 1 \
          --runtime "$root/runtime/c" -o "$mdir/dawn" "$mdir/c" \
          >> "$mdir/build.out" 2>&1; then
      cat "$mdir/build.out" >&2
      echo "FAIL: $m did not compile" >&2
      return 1
    fi
    rm -rf "$mdir/c" "$mdir/src"
  else
    cp -R "$root/selfhost" "$mdir/selfhost"
    cp -R "$root/compiler-plan" "$mdir/compiler-plan"
    ln -s "$root/packages" "$mdir/packages"
    python3 "$here/mutate.py" "$m" "$mdir"
    if ! "$compiler_cli" build "$mdir/selfhost" -o "$mdir/compiler.jar" > "$mdir/build.out" 2>&1; then
      cat "$mdir/build.out" >&2
      echo "FAIL: $m did not compile" >&2
      return 1
    fi
    printf '#!/bin/sh\nexec "%s" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "%s" "$@"\n' \
      "$java_bin" "$mdir/compiler.jar" > "$mdir/dawn"
    chmod +x "$mdir/dawn"
  fi
  judge "$m" "$mdir/dawn" "$root/runtime/c" "$work/$m/out" "$work/$m/task/obs.txt"
}

run_rt_mutant_task() { # mutation
  local m="$1"
  mkdir -p "$work/$m/rt" "$work/$m/task"
  cp "$root/runtime/c/dawn_rt.c" "$root/runtime/c/dawn_rt.h" "$work/$m/rt/"
  python3 "$root/scripts/rc-contract/mutate.py" "$m" "$work/$m/rt"
  cmp -s "$root/runtime/c/dawn_rt.c" "$work/$m/rt/dawn_rt.c" && fail "$m changed nothing"
  judge "$m" "$compiler_cli" "$work/$m/rt" "$work/$m/out" "$work/$m/task/obs.txt"
}

run_clean_task() {
  mkdir -p "$work/clean-task"
  judge "" "$compiler_cli" "$root/runtime/c" "$work/clean" "$work/clean-task/obs.txt"
}

# Schedule all 10 independent legs in LPT order (the 6 compiler build+judge
# legs first, then clean and the 3 runtime mutant legs) across a bounded pool,
# then replay stdout and fail-closed checks in exact original order.
mkdir -p "$work/logs"
running=0
launch_task() { # id fn [arg]
  local id="$1" fn="$2" arg="${3:-}"
  while [ "$running" -ge "$jobs" ]; do
    wait -n || true
    running=$((running - 1))
  done
  (
    (
      set -euo pipefail
      if [ -n "$arg" ]; then
        "$fn" "$arg"
      else
        "$fn"
      fi
    ) > "$work/logs/$id.out" 2> "$work/logs/$id.err"
    printf '%d\n' "$?" > "$work/logs/$id.rc"
  ) &
  running=$((running + 1))
}

for m in "${mutations[@]}"; do
  launch_task "cm-$m" run_compiler_mutant_task "$m"
done
launch_task "clean" run_clean_task
for m in "${rt_mutations[@]}"; do
  launch_task "rt-$m" run_rt_mutant_task "$m"
done
while [ "$running" -gt 0 ]; do
  wait -n || true
  running=$((running - 1))
done

# Fail closed if any compiler mutant failed to build, matching original Phase 1.
for m in "${mutations[@]}"; do
  if [ ! -x "$work/$m/compiler/dawn" ]; then
    cat "$work/logs/cm-$m.err" >&2
    fail "a mutant compiler did not build"
  fi
done

echo "== clean =="
cat "$work/logs/clean.out"
rc="$(cat "$work/logs/clean.rc" 2>/dev/null || echo 1)"
if [ "$rc" != "0" ]; then
  cat "$work/logs/clean.err" >&2
  exit "$rc"
fi

echo "== mutants =="
for m in "${mutations[@]}"; do
  echo "  $m"
  cat "$work/logs/cm-$m.out"
  rc="$(cat "$work/logs/cm-$m.rc" 2>/dev/null || echo 1)"
  if [ "$rc" != "0" ]; then
    cat "$work/logs/cm-$m.err" >&2
    exit "$rc"
  fi
  if [ -f "$work/$m/out/probe.c" ] && cmp -s "$work/clean/probe.c" "$work/$m/out/probe.c"; then
    fail "$m changed no emitted C: the mutation never engaged"
  fi
  cat "$work/$m/task/obs.txt" >> "$observed"
done

for m in "${rt_mutations[@]}"; do
  echo "  $m"
  cat "$work/logs/rt-$m.out"
  rc="$(cat "$work/logs/rt-$m.rc" 2>/dev/null || echo 1)"
  if [ "$rc" != "0" ]; then
    cat "$work/logs/rt-$m.err" >&2
    exit "$rc"
  fi
  cat "$work/$m/task/obs.txt" >> "$observed"
done

awk -F '\t' '$1 == "red" { print }' "$here/matrix.txt" | LC_ALL=C sort > "$work/expected.txt"
LC_ALL=C sort -o "$observed" "$observed"
diff -u "$work/expected.txt" "$observed" || fail "the observed red set differs from matrix.txt"

while IFS=$'\t' read -r _ mutation owner; do
  [ "$(grep -Fxc "$(printf 'red\t%s\t%s' "$mutation" "$owner")" "$observed")" -eq 1 ] ||
    fail "$mutation does not redden the assertion it owns"
done < <(awk -F '\t' '$1 == "owner" { print }' "$here/matrix.txt")

echo "adt reuse contract ok"
