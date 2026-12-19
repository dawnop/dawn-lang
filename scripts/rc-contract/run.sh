#!/usr/bin/env bash
# Contract test for the C runtime's reference counting (perceus-design.md).
#
#   ./scripts/rc-contract/run.sh
#
# Two runs, because the two things worth checking need different settings:
#
#   * under AddressSanitizer, where a drop that does not recurse is a reported
#     leak and a drop that recurses twice is a double free. Neither is visible
#     from inside the program, which is why the oracle is the sanitizer rather
#     than printed output.
#   * under a small stack, where a drop that went back to C recursion crashes
#     on the 200k-node chain instead of quietly working until some larger
#     input. `ulimit -s` is the whole point of this second run.
#   * under AddressSanitizer *with* the slab allocator (-DDAWN_SLAB_FORCE),
#     which the sanitized run above deliberately does not have. Blocks that
#     are not malloc's are blocks the sanitizer knows nothing about, so
#     dawn_rt.c poisons the free ones by hand and poison_probe.c asks whether
#     that works. This leg cannot carry leak assertions -- LSan has no way to
#     be told about an object it did not allocate -- so it runs with
#     detect_leaks=0 and the legs above keep that half untouched.
#
# Strings and Bytes are counted like everything else (they joined the ledger
# 2026-07-29), so the sanitized run keeps leak detection on and a reported
# leak here is always a real one. Only the --rc=leak run turns it off: that
# mode leaks everything on purpose.
#
# A last run mutates the runtime instead of the test. The green of a gate
# that has never seen a red is not evidence, and the properties the singleton
# knife added -- two constructions of one field-less tag are one object, and
# that object is out of the ledger -- are invisible from Dawn, so nothing else
# in the tree can go red when they stop holding. matrix.txt records which
# assertions each mutant reddens; this compares that record with what the
# mutated runtime actually does. A mutant of the allocator's *behaviour* is
# compiled without the sanitizers: it leaks the objects it no longer shares,
# on purpose, and a leak report would drown the per-assertion answer this run
# exists to read. A mutant of the *poisoning* is the other way round, because
# without the sanitizer there is nothing there to break; those are the
# `poisoned` role in matrix.txt and they are read off the probes. A mutant of
# the *batch tail* is a third: the production batch of 32KiB never reaches
# the boundary it moves, so it is read off a build with a 1024-byte batch and
# is held to leaving the whole assertion roster alone. A fourth role,
# `benign`, is a positive control: a real edit to the runtime that nothing
# here is entitled to notice, held to the baseline output rather than to a
# red set. Without one, "this mutant reddens nothing" and "this mutant was
# never built" look identical from the matrix.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$root/scripts/rc-contract"
cc_bin="${CC:-cc}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# DAWN_RC_CONTRACT exposes logical allocator state only to these test builds;
# production objects and their hot path do not contain that observation port.
# DAWN_REUSE_POISON is the same kind of test-only switch: it makes a reset ADT
# node's slots unreadable (dawn_rt.c, above `dawn_adt_reset`).
warn=(-DDAWN_RC_CONTRACT -DDAWN_REUSE_POISON -Wall -Wextra -Werror -Wno-unused-parameter)

# Pinned rather than inherited, because both halves of it decide whether the
# poisoning leg means anything. allow_user_poisoning defaults on, and a
# caller who had turned it off would turn every poison call in dawn_rt.c into
# a no-op: the probes would go quiet and the leg would pass while measuring
# nothing. detect_leaks is off because leak detection cannot work on slab
# blocks at all (dawn_rt.h beside DAWN_SLAB_ACTIVE), and a leg that cannot
# fail a leak assertion should not be seen to make one.
asan_opts=detect_leaks=0,allow_user_poisoning=1

# The probe roster, as name, argv mode, and the verdict the sanitizer is
# expected to reach: `poisoned` for a use-after-poison report, `clean` for
# no report at all. Compared against matrix.txt's `probe` records the same
# way the assertion roster is compared against rc_test.c's output.
#
# The last line is a record of what this leg does not catch, kept as a probe
# rather than as a comment. Two live neighbours are both unpoisoned, so an
# overflow from one into the other has nothing in the shadow to trip over;
# catching it needs red zones between blocks, and dawn_rt.c ("manual
# poisoning") says why there are none. Written down as an expectation so
# that the day it changes, this reddens and the record has to be rewritten
# deliberately instead of a gap quietly closing unnoticed.
probes=$(
  cat <<'EOF'
slab_block_stays_clean_while_live	live	clean
slab_poisons_a_freed_block	uaf	poisoned
slab_poisons_the_whole_block	uaf-write	poisoned
slab_catches_a_double_free	double-free	poisoned
slab_poisons_an_unissued_neighbour	overflow	poisoned
slab_misses_an_overflow_into_a_live_neighbour	overflow-live	clean
EOF
)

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

jobs="${DAWN_RC_CONTRACT_JOBS:-$(default_jobs)}"
case "$jobs" in
  ''|*[!0-9]*|0) fail "invalid DAWN_RC_CONTRACT_JOBS: $jobs (must be a positive integer)" ;;
esac

python3 "$here/matrix_check.py" --self-test
python3 "$here/matrix_check.py" "$here/matrix.txt"

# The runtime does not get its blocks from malloc, and the redirection that
# says so is a macro inside dawn_rt.c: it reaches that translation unit and
# nothing else. So a `free()` written anywhere else in the tree is handed an
# address libc never issued, which under AddressSanitizer is a reported
# bad-free and without it is undefined. `dawn_free` is exported for exactly
# this, and this is what keeps the count of bare calls at zero.
echo "== no bare free outside the runtime =="
stray="$(grep -rn --include='*.c' --include='*.cc' --include='*.h' \
  -E '(^|[^_[:alnum:]])free[[:space:]]*\(' "$root/runtime" "$root/scripts" |
  grep -v "^$root/runtime/c/dawn_rt.c:" || true)"
if [ -n "$stray" ]; then
  echo "$stray" >&2
  fail "a bare free() outside runtime/c/dawn_rt.c; call dawn_free instead"
fi

# Precompile test harness object files once for reuse by mutants that leave
# dawn_rt.h untouched; any mutant editing dawn_rt.h compiles both sources fresh.
mkdir -p "$work/obj" "$work/base-logs"
base_running=0
launch_base() { # id cmd...
  local id="$1"; shift
  while [ "$base_running" -ge "$jobs" ]; do
    wait -n || true
    base_running=$((base_running - 1))
  done
  (
    (
      set -euo pipefail
      "$@"
    ) > "$work/base-logs/$id.out" 2>&1
    printf '%d\n' "$?" > "$work/base-logs/$id.rc"
  ) &
  base_running=$((base_running + 1))
}

launch_base rc_asan "$cc_bin" -std=c11 -O1 -g -fsanitize=address -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  "${warn[@]}" -I "$root/runtime/c" \
  -o "$work/rc_asan" "$here/rc_test.c" "$root/runtime/c/dawn_rt.c"
launch_base rc_test_plain_o "$cc_bin" -std=c11 -O1 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  "${warn[@]}" -I "$root/runtime/c" -c -o "$work/obj/rc_test_plain.o" "$here/rc_test.c"
launch_base rc_inline "$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  -DDAWN_RT_INLINE_RC "${warn[@]}" -I "$root/runtime/c" \
  -o "$work/rc_inline" "$here/rc_test.c" "$root/runtime/c/dawn_rt.c"
launch_base tail_o "$cc_bin" -std=c11 -O1 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  -DDAWN_SL_BATCH=1024 "${warn[@]}" -I "$root/runtime/c" -c -o "$work/obj/slab_batch_tail.o" "$here/slab_batch_tail.c"
launch_base rc_test_poisoned_o "$cc_bin" -std=c11 -O1 -g -fsanitize=address -DDAWN_SLAB_FORCE \
  -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  "${warn[@]}" -I "$root/runtime/c" -c -o "$work/obj/rc_test_poisoned.o" "$here/rc_test.c"
launch_base poison_probe_o "$cc_bin" -std=c11 -O1 -g -fsanitize=address -DDAWN_SLAB_FORCE \
  -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  "${warn[@]}" -I "$root/runtime/c" -c -o "$work/obj/poison_probe.o" "$here/poison_probe.c"
launch_base rt_plain_o "$cc_bin" -std=c11 -O1 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  "${warn[@]}" -I "$root/runtime/c" -c -o "$work/obj/dawn_rt_plain.o" "$root/runtime/c/dawn_rt.c"
launch_base rt_tail_o "$cc_bin" -std=c11 -O1 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  -DDAWN_SL_BATCH=1024 "${warn[@]}" -I "$root/runtime/c" -c -o "$work/obj/dawn_rt_tail.o" "$root/runtime/c/dawn_rt.c"
launch_base rt_poisoned_o "$cc_bin" -std=c11 -O1 -g -fsanitize=address -DDAWN_SLAB_FORCE \
  -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  "${warn[@]}" -I "$root/runtime/c" -c -o "$work/obj/dawn_rt_poisoned.o" "$root/runtime/c/dawn_rt.c"
launch_base domain_tls_plain_o "$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  "${warn[@]}" -I "$root/runtime/c" -c -o "$work/obj/domain_tls_plain.o" "$here/domain_tls_test.c"
launch_base domain_tls_asan "$cc_bin" -std=c11 -O1 -g -fsanitize=address,undefined -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  "${warn[@]}" -I "$root/runtime/c" \
  -o "$work/domain_tls_asan" "$here/domain_tls_test.c" "$root/runtime/c/dawn_rt.c"
launch_base domain_tls_poisoned_o "$cc_bin" -std=c11 -O1 -g -fsanitize=address -DDAWN_SLAB_FORCE \
  -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  "${warn[@]}" -I "$root/runtime/c" -c -o "$work/obj/domain_tls_poisoned.o" "$here/domain_tls_test.c"

while [ "$base_running" -gt 0 ]; do
  wait -n || true
  base_running=$((base_running - 1))
done
for id in rc_asan rc_test_plain_o rc_inline tail_o rc_test_poisoned_o poison_probe_o rt_plain_o rt_tail_o rt_poisoned_o domain_tls_plain_o domain_tls_asan domain_tls_poisoned_o; do
  rc="$(cat "$work/base-logs/$id.rc" 2>/dev/null || echo 1)"
  if [ "$rc" != "0" ]; then
    cat "$work/base-logs/$id.out" >&2
    fail "baseline build $id failed"
  fi
done

"$cc_bin" -std=c11 -O1 -pthread -o "$work/rc_plain" "$work/obj/rc_test_plain.o" "$work/obj/dawn_rt_plain.o"
"$cc_bin" -std=c11 -O1 -pthread -o "$work/tail" "$work/obj/slab_batch_tail.o" "$work/obj/dawn_rt_tail.o"
"$cc_bin" -std=c11 -O1 -g -fsanitize=address -pthread -o "$work/rc_asan_slab" "$work/obj/rc_test_poisoned.o" "$work/obj/dawn_rt_poisoned.o"
"$cc_bin" -std=c11 -O1 -g -fsanitize=address -pthread -o "$work/probe" "$work/obj/poison_probe.o" "$work/obj/dawn_rt_poisoned.o"
"$cc_bin" -std=c11 -O2 -pthread -o "$work/domain_tls_plain" "$work/obj/domain_tls_plain.o" "$work/obj/dawn_rt_plain.o"
"$cc_bin" -std=c11 -O1 -g -fsanitize=address -pthread -o "$work/domain_tls_slab_asan" "$work/obj/domain_tls_poisoned.o" "$work/obj/dawn_rt_poisoned.o"

echo "== multi-domain tls isolation =="
"$work/domain_tls_plain"
"$work/domain_tls_asan"
ASAN_OPTIONS=detect_leaks=0 "$work/domain_tls_slab_asan"

echo "== sanitized =="
"$work/rc_asan"
ASAN_OPTIONS=detect_leaks=0 "$work/rc_asan" leak

# ASan replaces the allocator and grows stack frames, so the stack-depth check
# has to be a plain build.
echo "== small stack =="
( ulimit -s 512 && "$work/rc_plain" )

# The inline dup/drop fast paths (dawn_rt.h, -DDAWN_RT_INLINE_RC) are a second
# spelling of the same counting rules, and the default build never compiles
# them. This leg is what keeps that spelling from rotting: the same roster,
# at -O2 so the inlined copies are the ones that run.
echo "== inline rc fast paths =="
"$work/rc_inline"

# Residency questions get a fresh process too. The full roster is still run
# above to catch interactions, but neither verdict may depend on pages or ASan
# shadow made resident by an earlier case.
#
# Both cases are slab cases, so both print SKIP rather than an answer on a
# build without the allocator -- and a SKIP exits zero, which is a leg that
# passes without having asked anything. `isolated` is what refuses that.
isolated() { # asan-options binary label case...
  local opts="$1" bin="$2" label="$3" case
  shift 3
  for case in "$@"; do
    ASAN_OPTIONS="$opts" "$bin" --case "$case" > "$work/isolated.out"
    cat "$work/isolated.out"
    if grep -q ' SKIP$' "$work/isolated.out"; then
      fail "$case skipped on the $label build; the isolated leg asked nothing"
    fi
  done
}

echo "== isolated slab residency =="
isolated "" "$work/rc_plain" plain \
  slab_materializes_on_demand slab_returns_pages slab_returns_before_blocking

# The roster the matrix names has to be the roster the binary runs, or the
# comparison below is between two different questions.
"$work/rc_plain" > "$work/baseline.out"
awk -F '\t' '$1 == "assert" { print $2 }' "$here/matrix.txt" > "$work/roster.txt"
sed '/^ok$/d' "$work/baseline.out" | awk '{ print $1 }' > "$work/ran.txt"
diff -u "$work/roster.txt" "$work/ran.txt" ||
  fail "matrix.txt names a different assertion roster than rc_test.c runs"
if grep -q ' FAIL$' "$work/baseline.out"; then
  fail "the unmutated runtime does not satisfy the contract"
fi

build_plain() { # runtime-dir output
  local harness="$here/rc_test.c"
  if cmp -s "$root/runtime/c/dawn_rt.h" "$1/dawn_rt.h"; then
    harness="$work/obj/rc_test_plain.o"
  fi
  "$cc_bin" -std=c11 -O1 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    "${warn[@]}" -I "$1" -o "$2" "$harness" "$1/dawn_rt.c"
}

build_poisoned() { # runtime-dir source output
  local harness="$2"
  if cmp -s "$root/runtime/c/dawn_rt.h" "$1/dawn_rt.h"; then
    case "$2" in
      "$here/rc_test.c") harness="$work/obj/rc_test_poisoned.o" ;;
      "$here/poison_probe.c") harness="$work/obj/poison_probe.o" ;;
    esac
  fi
  "$cc_bin" -std=c11 -O1 -g -fsanitize=address -DDAWN_SLAB_FORCE \
    -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    "${warn[@]}" -I "$1" -o "$3" "$harness" "$1/dawn_rt.c"
}

# The third configuration, and the only one in which a batch tail exists: a
# 1024-byte batch under a 1152-byte class. The production 32KiB batch cannot
# produce one, so this build is where the boundary is observable at all.
build_tail() { # runtime-dir output
  local harness="$here/slab_batch_tail.c"
  if cmp -s "$root/runtime/c/dawn_rt.h" "$1/dawn_rt.h"; then
    harness="$work/obj/slab_batch_tail.o"
  fi
  "$cc_bin" -std=c11 -O1 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    -DDAWN_SL_BATCH=1024 "${warn[@]}" -I "$1" \
    -o "$2" "$harness" "$1/dawn_rt.c"
}

# A batch smaller than a size class can end with no further complete block in
# the logical slab. Keep that supported configuration as a narrow contract:
# the slow path must consume the tail and move to the next 64KiB slot rather
# than extending the last block through the slot boundary.
#
# It has a roster in matrix.txt and a mutant that owns it, which it did not
# have when it was written: a leg that only ever runs against a correct
# runtime is a leg whose green means nothing, and this one was green against
# a runtime with no batching in it at all.
echo "== slab batch tail =="
"$work/tail" > "$work/tail_baseline.out"
cat "$work/tail_baseline.out"
awk -F '\t' '$1 == "tail" { print $2 }' "$here/matrix.txt" > "$work/tail_roster.txt"
awk '{ print $1 }' "$work/tail_baseline.out" > "$work/tail_ran.txt"
diff -u "$work/tail_roster.txt" "$work/tail_ran.txt" ||
  fail "matrix.txt names a different tail roster than slab_batch_tail.c runs"
if grep -q ' FAIL$' "$work/tail_baseline.out"; then
  fail "the unmutated runtime extends a batch tail past its logical slab"
fi

# One process per probe, because the sanitizer's verdict is an abort and not
# a line of output. The verdict becomes the same `<name> PASS|FAIL` stream
# rc_test.c prints, so the red sets below are read the one way whichever leg
# produced them.
#
# The report, not the exit status, is what is read: without the poisoning
# these probes leave the free list holding a block twice and the object
# header holding a link, so whether the runtime then trips its own "drop of a
# value with rc=..." check depends on whether the low half of a slab address
# happens to look like a count. That is a coin flip on the address layout,
# and a harness whose answer turns on it would be flaky. A run that did not
# report a use-after-poison did not detect anything, however it ended, so
# that is `clean`. A death by signal is still refused: it means the verdict
# was never observed.
run_probes() { # binary output
  local bin="$1" out="$2" name mode want status got
  : > "$out"
  while IFS=$'\t' read -r name mode want; do
    set +e
    ASAN_OPTIONS="$asan_opts" "$bin" "$mode" > "$out.probe.out" 2> "$out.probe.err"
    status=$?
    set -e
    [ "$status" -lt 128 ] ||
      fail "probe $name died on signal $((status - 128))"
    got=clean
    if grep -q 'ERROR: AddressSanitizer: use-after-poison' "$out.probe.err"; then
      got=poisoned
    fi
    if [ "$got" = "$want" ]; then
      printf '%s PASS\n' "$name" >> "$out"
    else
      printf '%s FAIL\n' "$name" >> "$out"
    fi
  done <<< "$probes"
}

# The allocator under the sanitizer, which is the one build where both are
# present. Every assertion has to run here -- a SKIP would mean the force
# switch stopped working and the leg went vacuous -- and then the probes ask
# the questions that need the sanitizer to answer.
echo "== sanitized, with the allocator =="
ASAN_OPTIONS="$asan_opts" "$work/rc_asan_slab" > "$work/forced.out"
sed '/^ok$/d' "$work/forced.out" | awk '{ print $1 }' > "$work/forced_ran.txt"
diff -u "$work/roster.txt" "$work/forced_ran.txt" ||
  fail "the forced build ran a different assertion roster"
if grep -q ' SKIP$' "$work/forced.out"; then
  fail "-DDAWN_SLAB_FORCE did not bring the allocator into the sanitized build"
fi
if grep -q ' FAIL$' "$work/forced.out"; then
  fail "the allocator does not satisfy the contract under the sanitizer"
fi

echo "== isolated slab residency, sanitized =="
isolated "$asan_opts" "$work/rc_asan_slab" forced \
  slab_materializes_on_demand slab_returns_pages slab_returns_before_blocking

awk -F '\t' '$1 == "probe" { print $2 }' "$here/matrix.txt" > "$work/probe_roster.txt"
cut -f1 <<< "$probes" > "$work/probe_ran.txt"
diff -u "$work/probe_roster.txt" "$work/probe_ran.txt" ||
  fail "matrix.txt names a different probe roster than run.sh runs"

run_probes "$work/probe" "$work/probe_baseline.txt"
if grep -q ' FAIL$' "$work/probe_baseline.txt"; then
  cat "$work/probe_baseline.txt" >&2
  fail "the unmutated runtime does not poison its free blocks"
fi

echo "== mutants =="

build_one_mutant() { # mutation role
  local mutation="$1" role="$2" dir="$work/$1"
  mkdir -p "$dir"
  cp "$root/runtime/c/dawn_rt.c" "$root/runtime/c/dawn_rt.h" "$dir/"
  python3 "$here/mutate.py" "$mutation" "$dir"
  cmp -s "$root/runtime/c/dawn_rt.h" "$dir/dawn_rt.h" &&
    cmp -s "$root/runtime/c/dawn_rt.c" "$dir/dawn_rt.c" &&
    fail "$mutation changed nothing"
  if [ "$role" = poisoned ]; then
    build_poisoned "$dir" "$here/rc_test.c" "$dir/rc_test" > "$dir/cc.out" 2>&1 ||
      { cat "$dir/cc.out" >&2; fail "$mutation did not compile"; }
    build_poisoned "$dir" "$here/poison_probe.c" "$dir/probe" >> "$dir/cc.out" 2>&1 ||
      { cat "$dir/cc.out" >&2; fail "$mutation did not compile"; }
    return 0
  fi
  build_plain "$dir" "$dir/rc_test" > "$dir/cc.out" 2>&1 ||
    { cat "$dir/cc.out" >&2; fail "$mutation did not compile"; }
  if [ "$role" = tail ] || [ "$role" = benign ]; then
    build_tail "$dir" "$dir/tail" >> "$dir/cc.out" 2>&1 ||
      { cat "$dir/cc.out" >&2; fail "$mutation did not compile"; }
  fi
}

run_one_mutant() { # mutation role
  local mutation="$1" role="$2" dir="$work/$1" status
  if [ "$role" = poisoned ]; then
    # The poisoning is not behaviour, so a mutant of it must leave every
    # answer the program prints alone: the roster is the control here, and
    # the red set comes from the probes.
    ASAN_OPTIONS="$asan_opts" "$dir/rc_test" > "$dir/out.txt" 2> "$dir/err.txt" ||
      { cat "$dir/out.txt" "$dir/err.txt" >&2; fail "$mutation broke the allocator"; }
    if grep -qE ' (FAIL|SKIP)$' "$dir/out.txt"; then
      cat "$dir/out.txt" >&2
      fail "$mutation is more than a change of poisoning"
    fi
    run_probes "$dir/probe" "$dir/probes.txt"
    grep -q ' FAIL$' "$dir/probes.txt" || fail "$mutation reddened no probe"
    awk -v m="$mutation" '$2 == "FAIL" { printf "red\t%s\t%s\n", m, $1 }' \
      "$dir/probes.txt" >> "$observed"
    echo "OK   $mutation"
    return 0
  fi
  if [ "$role" = tail ]; then
    # Two claims, and the harness reads both. The production configuration
    # must not notice: the code this mutant edits is unreachable at a 32KiB
    # batch, so the whole roster stays byte for byte what the unmutated
    # runtime printed. Then the 1024-byte-batch build, where the boundary
    # exists, has to go red. Dropping either half would leave a leg that
    # cannot fail or a mutant whose owner is somewhere nobody looks.
    "$dir/rc_test" > "$dir/out.txt" 2> "$dir/err.txt" ||
      { cat "$dir/out.txt" "$dir/err.txt" >&2
        fail "$mutation did not leave the production roster alone"; }
    diff -u "$work/baseline.out" "$dir/out.txt" ||
      fail "$mutation changed an answer the production batch is entitled to keep"
    set +e
    "$dir/tail" > "$dir/tail.txt" 2> "$dir/tail.err"
    status=$?
    set -e
    [ "$status" -lt 128 ] || fail "$mutation died on signal $((status - 128))"
    grep -q ' FAIL$' "$dir/tail.txt" || fail "$mutation reddened no tail check"
    awk -v m="$mutation" '$2 == "FAIL" { printf "red\t%s\t%s\n", m, $1 }' \
      "$dir/tail.txt" >> "$observed"
    echo "OK   $mutation"
    return 0
  fi
  # A mutant is expected to exit nonzero; what must not happen is a crash or a
  # signal, which would mean the red set was never fully observed.
  set +e
  "$dir/rc_test" > "$dir/out.txt" 2> "$dir/err.txt"
  status=$?
  set -e
  [ "$status" -lt 128 ] || fail "$mutation died on signal $((status - 128))"
  if [ "$role" = benign ]; then
    # The positive control, the other way round from everything else here: it
    # has to compile, run, and leave the whole roster green. Its red set is
    # empty by declaration, and matrix_check.py refuses a benign mutant that
    # names one, so nothing is appended below.
    [ "$status" -eq 0 ] || { cat "$dir/out.txt" >&2; fail "$mutation reddened something"; }
    diff -u "$work/baseline.out" "$dir/out.txt" ||
      fail "$mutation changed an answer"
    # Both rosters, because one of the two benign mutants edits code that only
    # the 1024-byte-batch build reaches: held to the assertion roster alone,
    # its green would be the green of a build that never executed it.
    "$dir/tail" > "$dir/tail.txt" 2> "$dir/tail.err" ||
      { cat "$dir/tail.txt" "$dir/tail.err" >&2
        fail "$mutation reddened the tail check"; }
    diff -u "$work/tail_baseline.out" "$dir/tail.txt" ||
      fail "$mutation changed a tail verdict"
    echo "OK   $mutation (stays green, as recorded)"
    return 0
  fi
  [ "$status" -ne 0 ] || fail "$mutation passed every assertion"
  awk -v m="$mutation" '$2 == "FAIL" { printf "red\t%s\t%s\n", m, $1 }' \
    "$dir/out.txt" >> "$observed"
  echo "OK   $mutation"
}

mut_names=()
mut_roles=()
while IFS=$'\t' read -r mutation role; do
  mut_names+=("$mutation")
  mut_roles+=("$role")
done < <(awk -F '\t' '$1 == "role" { printf "%s\t%s\n", $2, $3 }' "$here/matrix.txt")

# Phase 1: mutate and compile all mutant binaries in parallel (LPT order:
# two-build roles first). Phase 2 executes the compiled test binaries serially
# so residency (mincore, /proc/*/statm, usleep) and decay-interval probes never
# contend with concurrent compiler or 64MiB allocator runs.
mkdir -p "$work/mut-logs"
running=0
launch_build() { # idx
  local idx="$1" m="${mut_names[$1]}" r="${mut_roles[$1]}"
  while [ "$running" -ge "$jobs" ]; do
    wait -n || true
    running=$((running - 1))
  done
  (
    (
      set -euo pipefail
      build_one_mutant "$m" "$r"
    ) > "$work/mut-logs/$idx.out" 2> "$work/mut-logs/$idx.err"
    printf '%d\n' "$?" > "$work/mut-logs/$idx.rc"
  ) &
  running=$((running + 1))
}

for idx in "${!mut_names[@]}"; do
  case "${mut_roles[$idx]}" in
    poisoned|tail|benign) launch_build "$idx" ;;
  esac
done
for idx in "${!mut_names[@]}"; do
  case "${mut_roles[$idx]}" in
    poisoned|tail|benign) ;;
    *) launch_build "$idx" ;;
  esac
done
while [ "$running" -gt 0 ]; do
  wait -n || true
  running=$((running - 1))
done

for idx in "${!mut_names[@]}"; do
  rc="$(cat "$work/mut-logs/$idx.rc" 2>/dev/null || echo 1)"
  if [ "$rc" != "0" ]; then
    cat "$work/mut-logs/$idx.err" >&2
    exit "$rc"
  fi
done

observed="$work/observed.txt"
: > "$observed"
for idx in "${!mut_names[@]}"; do
  run_one_mutant "${mut_names[$idx]}" "${mut_roles[$idx]}"
done

expected="$work/expected.txt"
awk -F '\t' '$1 == "red" { print }' "$here/matrix.txt" | LC_ALL=C sort > "$expected"
LC_ALL=C sort -o "$observed" "$observed"
if ! diff -u "$expected" "$observed"; then
  while IFS=$'\t' read -r _ mut _; do
    if [ -s "$work/$mut/err.txt" ]; then
      echo "--- $mut stderr ---" >&2
      cat "$work/$mut/err.txt" >&2
    fi
  done < <(comm -13 "$expected" "$observed" | awk -F '\t' '!seen[$2]++')
  fail "the observed red set differs from matrix.txt"
fi

# The owner has to be red under the mutant that claims it, which is the half
# of "owns" that can be checked here; matrix_check.py has already refused a
# file where two mutants claim one assertion.
while IFS=$'\t' read -r _ mutation owner; do
  [ "$(grep -Fxc "$(printf 'red\t%s\t%s' "$mutation" "$owner")" "$observed")" -eq 1 ] ||
    fail "$mutation does not redden the assertion it owns"
done < <(awk -F '\t' '$1 == "owner" { print }' "$here/matrix.txt")

echo "rc contract ok"
