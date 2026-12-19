#!/usr/bin/env bash
# The narrow-float contract: std/narrow against an exact rational oracle, on
# both backends, with a live mutant per rounding rule.
#
#   ./scripts/narrow-contract/run.sh
#   ./scripts/narrow-contract/run.sh --dawnc <native dawnc> [--skip-jvm]
#   ./scripts/narrow-contract/run.sh --jvm-only
#
# Three kinds of check, answering three questions:
#
#   corpus    -- the corpus is what gen.py generates. The oracle is the
#                generator (fractions.Fraction, from the definition), and the
#                corpus is its output written down as literals; a corpus
#                edited by hand, or a generator changed without rerunning it,
#                would make the two say different things while both looked
#                current. gen.py --check regenerates in memory and compares.
#   contract  -- the corpus program on the JVM and on the native backend, each
#                against narrow_round.expect. The same entry runs in
#                scripts/spike-native (with the sanitizer, in the native-diff
#                job); it runs here too because the mutants below are only
#                evidence next to a clean run that the same script saw pass.
#   mutant    -- one rounding rule removed from a copy of std/narrow.dawn, the
#                corpus run against that copy on both backends, and one named
#                section required to report disagreements on both. A mutant
#                that stays green means the section that should own it is
#                decoration; a mutant red on one backend only means the two
#                do not compile the same rule.
#
# The rules and their owners (the section each must redden; the other
# sections it happens to move are printed, not required):
#
#   ties-away          ties to even -> ties away from zero     bf16 round ties
#   no-subnormal-clamp the quantum is never clamped to emin    bf16 round subnormal
#   emax-off-by-one    bf16's emax is 128 instead of 127       bf16 round overflow
#   away-ties-down     NearestAway breaks a tie toward zero    bf16 mode NearestAway
#   directed-swap      Down and Up trade places (#378)         bf16 mode Down
#   up-extra-ulp       Up steps an exact value up a quantum    f32 mode Up
#   down-ignores-sign  Down steps every inexact magnitude up   f32 mode Down
#
# The last four live in round_binary's `mode` match, which round_bf16 never
# reaches (it takes the default); the `mode` sections are the only ones that
# can see them, and directed-swap stayed green on all 27 sections the corpus
# had before them (#378).
#
# `--std` points a compile at the edited copy, as scripts/atomic-write-contract
# does for std/io. The anchors live in mutate.py, where
# mutation-anchor-preflight.py proves each one matches exactly once before any
# build, so a refactor that moves one fails there instead of silently
# un-mutating here.
#
# `no-subnormal-clamp`'s anchor carries the two comment lines above the
# statement it rewrites, and that is not decoration: knife T4 added a
# DIRECTED rounding function next to `round_binary`, and the two decompose
# the same way, so the statement alone stopped matching once (2 matches) and
# this script said so rather than un-mutating. Knife K1 folded the directed
# modes into `round_binary`'s `mode: Rounding`, so the statement is unique
# again; the comment stays in the anchor so that the next rounder written
# the same way is refused rather than silently mutated in its place.
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/narrow-contract"
program="$root/scripts/spike-native/narrow_round.dawn"
expect="$root/scripts/spike-native/narrow_round.expect"
cc_bin="${CC:-cc}"

dawnc="${DAWNC_BIN:-}"
skip_jvm=0
jvm_only=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2; exit 2; }
      shift
      ;;
    --skip-jvm)
      skip_jvm=1
      shift
      ;;
    --jvm-only)
      jvm_only=1
      shift
      ;;
    *)
      echo "usage: run.sh [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2
      exit 2
      ;;
  esac
done

if [ "$skip_jvm" -eq 1 ] && [ "$jvm_only" -eq 1 ]; then
  echo "error: --skip-jvm and --jvm-only are mutually exclusive" >&2
  exit 2
fi
if [ "$jvm_only" -eq 1 ] && [ -n "$dawnc" ]; then
  echo "error: --jvm-only cannot be combined with --dawnc / DAWNC_BIN" >&2
  exit 2
fi

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
  skip_jvm=1
fi

run_jvm=1
run_native=1
if [ "$skip_jvm" -eq 1 ]; then
  run_jvm=0
fi
if [ "$jvm_only" -eq 1 ]; then
  run_native=0
fi

work="$(mktemp -d)"
# a failure while mutants are still running stops them before their files go
trap 'kill ${pids[*]:-} 2> /dev/null || true; wait 2> /dev/null || true; rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

if command -v md5sum > /dev/null 2>&1; then
  digest() { md5sum "$1" | cut -d' ' -f1; }
else
  digest() { md5 -q "$1"; }
fi

# ---------------------------------------------------------------- corpus

python3 "$here/gen.py" --check || fail "the corpus is not what gen.py generates"

# ---------------------------------------------------------------- toolchain

detect_jobs() {
  local raw="${DAWN_NARROW_JOBS:-${NARROW_JOBS:-}}"
  if [ -n "$raw" ]; then
    case "$raw" in
      ''|*[!0-9]*) echo "error: DAWN_NARROW_JOBS/NARROW_JOBS must be a positive integer: $raw" >&2; exit 2 ;;
    esac
    [ "$raw" -ge 1 ] || { echo "error: DAWN_NARROW_JOBS/NARROW_JOBS must be >= 1: $raw" >&2; exit 2; }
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

jobs_max="$(detect_jobs)"

if [ -z "$dawnc" ]; then
  "$root/bin/dawn" --version > /dev/null
  head_java="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn")"
  head_jar="$root/build/dawn-selfhost.jar"
  head_cli="$work/head-cli"
  printf '#!/bin/sh\nexec "%s" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g -XX:+UseSerialGC -jar "%s" "$@"\n' \
    "$head_java" "$head_jar" > "$head_cli"
  chmod +x "$head_cli"
fi

# The runtime is compiled once; every native build below links this object.
rt_obj="$work/dawn_rt.o"
if [ "$run_native" -eq 1 ]; then
  "$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    -I "$root/runtime/c" -c -o "$rt_obj" "$root/runtime/c/dawn_rt.c" ||
    fail "the C runtime does not compile"
fi

# A copy of std the caller may edit.
fork_std() { # dst
  rm -rf "$1"
  cp -r "$root/std" "$1"
}

run_jvm() { # stddir, out
  "$head_cli" run --std "$1" "$program" > "$2" 2> "$2.err"
}

run_native() { # stddir, out
  local stddir="$1" out="$2"
  if [ -n "$dawnc" ]; then
    "$dawnc" emitc --std "$stddir" "$program" -o "$out.c" > "$out.emit" 2>&1 ||
      { cat "$out.emit" >&2; fail "native emit failed"; }
  else
    "$head_cli" __emitc --std "$stddir" "$program" -o "$out.c" > "$out.emit" 2>&1 ||
      { cat "$out.emit" >&2; fail "native emit failed"; }
  fi
  "$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    -I "$root/runtime/c" -o "$out.bin" "$out.c" "$rt_obj" -lm > "$out.cc" 2>&1 ||
    { cat "$out.cc" >&2; fail "native compile failed"; }
  "$out.bin" > "$out" 2> "$out.err"
  rm -f "$out.bin"
}

# ---------------------------------------------------------------- contract + mutants

# The owning section's summary line must report a non-zero count on each active
# backend. The program must have run to completion (the `total:` line is the
# witness): a mutant that crashes proves nothing about the rule.
expect_red() { # name, owner, jvm-out, native-out
  local name="$1" owner="$2"
  local backend out backends=()
  [ "$run_jvm" -eq 1 ] && backends+=(jvm)
  [ "$run_native" -eq 1 ] && backends+=(native)
  for backend in "${backends[@]}"; do
    if [ "$backend" = jvm ]; then out="$3"; else out="$4"; fi
    grep -q '^total: ' "$out" || { cat "$out" >&2; fail "$name mutant did not run to completion on $backend"; }
    if grep -q "^$owner: [0-9]* cases, 0 bad\$" "$out"; then
      fail "$name mutant stayed green on $backend: '$owner' still reports 0 bad"
    fi
    grep -q "^$owner: [0-9]* cases, [1-9][0-9]* bad\$" "$out" ||
      { cat "$out" >&2; fail "$name mutant: '$owner' summary line missing on $backend"; }
  done
  local moved
  if [ "$run_jvm" -eq 0 ]; then
    moved=$(grep -c ' cases, [1-9][0-9]* bad$' "$4")
    echo "PASS  mutant: $name ('$owner' turned red on native; $moved section(s) moved)"
  elif [ "$run_native" -eq 0 ]; then
    moved=$(grep -c ' cases, [1-9][0-9]* bad$' "$3")
    echo "PASS  mutant: $name ('$owner' turned red on jvm; $moved section(s) moved)"
  else
    moved=$(grep -c ' cases, [1-9][0-9]* bad$' "$3")
    echo "PASS  mutant: $name ('$owner' turned red on both backends; $moved section(s) moved)"
  fi
}

fork_std "$work/std-clean"

# Prepare each mutant's forked std up front, then schedule clean + the 14
# independent (mutant, jvm) and (mutant, native) legs in one bounded worker pool
# so all 4 cores stay full from start to finish. Clean contract verdicts are
# checked first, followed by mutants in exact declaration order.
mutant_names=()
mutant_owners=()
prepare_mutant() { # name, owner
  local name="$1" owner="$2"
  local stddir="$work/$name/std"
  mkdir -p "$work/$name"
  fork_std "$stddir"
  local before after
  before=$(digest "$stddir/narrow.dawn")
  # Rewrite the registered anchor in the forked std, or fail.
  python3 "$here/mutate.py" "$name" "$work/$name"
  after=$(digest "$stddir/narrow.dawn")
  printf '      %s: std/narrow.dawn md5 %s -> %s\n' "$name" "$before" "$after" > "$work/$name.md5"
  mutant_names+=("$name")
  mutant_owners+=("$owner")
}

# 1. Ties away from zero instead of to even. A midpoint with an even
#    significand below it now goes up.
prepare_mutant ties-away "bf16 round ties"

# 2. No subnormal clamp: below emin the quantum keeps shrinking with the
#    exponent, so a tiny value keeps all p bits instead of landing on the
#    grid.
prepare_mutant no-subnormal-clamp "bf16 round subnormal"

# 3. The overflow threshold one binade too high: a value that should round
#    to infinity rounds to 2^128 instead.
prepare_mutant emax-off-by-one "bf16 round overflow"

# 4. NearestAway takes the smaller magnitude on a tie: the tie cells of the
#    mode section, and nothing else, disagree.
prepare_mutant away-ties-down "bf16 mode NearestAway"

# 5. Down and Up swapped, both the step and the overflow saturation (#378).
#    Every inexact cell of either sign moves, and so do the overflow cells.
prepare_mutant directed-swap "bf16 mode Down"

# 6. Up steps a positive value that is already on the grid: the on-grid
#    cells of the mode section, through round_f32's `mode` argument.
prepare_mutant up-extra-ulp "f32 mode Up"

# 7. Down ignores the sign and rounds a positive inexact value away from
#    zero, the way it must round a negative one.
prepare_mutant down-ignores-sign "f32 mode Down"

pids=()
pool_running=0
pool_launch() {
  if [ "$jobs_max" -le 1 ]; then
    "$@" || true
    return
  fi
  while [ "$pool_running" -ge "$jobs_max" ]; do
    wait -n || true
    pool_running=$((pool_running - 1))
  done
  "$@" &
  pids+=("$!")
  pool_running=$((pool_running + 1))
}

run_clean_jvm_leg() {
  local rc=0
  run_jvm "$work/std-clean" "$work/clean.jvm" || rc=$?
  printf '%s\n' "$rc" > "$work/clean.jvm.rc"
}

run_clean_native_leg() {
  local rc=0
  run_native "$work/std-clean" "$work/clean.native" > "$work/clean.native.log" 2>&1 || rc=$?
  printf '%s\n' "$rc" > "$work/clean.native.rc"
}

run_mutant_jvm_leg() { # name
  local name="$1" rc=0
  run_jvm "$work/$name/std" "$work/$name.jvm" || rc=$?
  printf '%s\n' "$rc" > "$work/$name.jvm.rc"
}

run_mutant_native_leg() { # name
  local name="$1" rc=0
  run_native "$work/$name/std" "$work/$name.native" > "$work/$name.native.log" 2>&1 || rc=$?
  printf '%s\n' "$rc" > "$work/$name.native.rc"
}

# Schedule clean + heavier native legs first (LPT), then JVM legs when active.
if [ "$run_native" -eq 1 ]; then
  pool_launch run_clean_native_leg
  for name in "${mutant_names[@]}"; do
    pool_launch run_mutant_native_leg "$name"
  done
fi
if [ "$run_jvm" -eq 1 ]; then
  pool_launch run_clean_jvm_leg
  for name in "${mutant_names[@]}"; do
    pool_launch run_mutant_jvm_leg "$name"
  done
fi
for pid in "${pids[@]}"; do
  wait "$pid" || true
done
pids=()

if [ "$run_jvm" -eq 1 ]; then
  if [ ! -f "$work/clean.jvm.rc" ] || [ "$(cat "$work/clean.jvm.rc")" != 0 ]; then
    [ -f "$work/clean.jvm.err" ] && cat "$work/clean.jvm.err" >&2
    fail "the corpus does not run on the JVM"
  fi
  cmp -s "$expect" "$work/clean.jvm" || { diff "$expect" "$work/clean.jvm" >&2 || true; fail "JVM output differs from narrow_round.expect"; }
  echo "PASS  contract: jvm matches the oracle ($(grep -c ' cases, ' "$work/clean.jvm") sections)"
fi

if [ "$run_native" -eq 1 ]; then
  if [ ! -f "$work/clean.native.rc" ] || [ "$(cat "$work/clean.native.rc")" != 0 ]; then
    [ -f "$work/clean.native.log" ] && cat "$work/clean.native.log" >&2
    [ -f "$work/clean.native.err" ] && cat "$work/clean.native.err" >&2
    fail "the corpus does not run natively"
  fi
  cmp -s "$expect" "$work/clean.native" || { diff "$expect" "$work/clean.native" >&2 || true; fail "native output differs from narrow_round.expect"; }
  if [ "$run_jvm" -eq 0 ]; then
    echo "PASS  contract: native matches the oracle ($(grep -c ' cases, ' "$work/clean.native") sections)"
  else
    echo "PASS  contract: native matches the oracle"
  fi
fi

for idx in "${!mutant_names[@]}"; do
  name="${mutant_names[$idx]}"
  owner="${mutant_owners[$idx]}"
  cat "$work/$name.md5"
  if [ "$run_jvm" -eq 1 ]; then
    if [ ! -f "$work/$name.jvm.rc" ] || [ "$(cat "$work/$name.jvm.rc")" != 0 ]; then
      [ -f "$work/$name.jvm.err" ] && cat "$work/$name.jvm.err" >&2
      fail "$name mutant did not compile and run on the JVM"
    fi
  fi
  if [ "$run_native" -eq 1 ]; then
    if [ ! -f "$work/$name.native.rc" ] || [ "$(cat "$work/$name.native.rc")" != 0 ]; then
      [ -f "$work/$name.native.log" ] && cat "$work/$name.native.log" >&2
      [ -f "$work/$name.native.err" ] && cat "$work/$name.native.err" >&2
      fail "$name mutant did not compile and run natively"
    fi
  fi
  expect_red "$name" "$owner" "$work/$name.jvm" "$work/$name.native"
done

if [ "$jvm_only" -eq 1 ]; then
  echo "narrow contract ok (--jvm-only: gen.py oracle, JVM baseline, 7 JVM mutants)"
elif [ "$skip_jvm" -eq 1 ]; then
  echo "narrow contract ok (--dawnc/--skip-jvm: gen.py oracle, native baseline, 7 native mutants; JVM legs skipped)"
else
  echo "narrow contract ok"
fi
