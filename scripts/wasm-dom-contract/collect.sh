#!/usr/bin/env bash
# The direct-style collector, and the mutants that say its assertions are
# looking.
#
#   ./scripts/wasm-dom-contract/collect.sh
#
# A `Node`'s child list can be built by a collector: a body performs `emit`
# once per child and a `with handle` with a state cell accumulates them
# (docs/handler-state-design.md). scripts/wasm-dom-contract/collect is the
# fixture that does it, and this script holds it to the three verdicts §7.3 of
# that document pins.
#
# It is here rather than in a gate of its own because it is about the trees
# the transcripts are made of, and it runs *before* run.sh builds anything
# because it needs bin/dawn and nothing else: no wasm toolchain, no node. The
# three verdicts are asserted on pure `tea_core` values.
#
# Why the transcripts cannot stand in for it: a transcript records what
# crossed the boundary, and the boundary is handed a finished node. How that
# node's children were *constructed* is invisible to the encoder
# (tea-block-children-design.md §7 says exactly this), so a collector that
# reverses its children, or lets an inner container's children leak into its
# parent, is caught by the transcripts only on the shapes the two applications
# happen to build, and by nothing at all on the shapes they do not.
#
# Each mutant edits a copy of the fixture's collector and must turn the
# assertions red. The edit is checked for having applied: a sed that matched
# nothing would report a clean tree as a killed mutant, which is how a mutant
# harness goes quietly blind.
set -uo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$root/scripts/wasm-dom-contract"
# shellcheck source=scripts/native_driver_contract.sh
. "$root/scripts/native_driver_contract.sh"

dawnc=""
dawnc_requested=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] || { echo "error: --dawnc requires a path" >&2; exit 2; }
      dawnc="$2"
      dawnc_requested=1
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      dawnc_requested=1
      shift
      ;;
    *)
      echo "usage: $0 [--dawnc <path>]" >&2
      exit 2
      ;;
  esac
done
if [ "$dawnc_requested" -eq 0 ] && [ "${DAWNC_BIN+x}" = x ]; then
  dawnc="$DAWNC_BIN"
  dawnc_requested=1
fi
if [ "$dawnc_requested" -eq 1 ]; then
  if [ -z "$dawnc" ]; then
    echo "error: --dawnc/DAWNC_BIN requires a non-empty path" >&2
    exit 2
  fi
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")" || exit $?
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if [ -z "$dawnc" ]; then
  dawn="${DAWN_BIN:-$root/bin/dawn}"
  if [ ! -x "$dawn" ]; then
    echo "MISSING: $dawn is not executable (this leg compiles Dawn, not wasm)." >&2
    exit 1
  fi
fi

detect_jobs() {
  local raw="${DAWN_WASM_CONTRACT_JOBS:-}"
  if [ -n "$raw" ]; then
    case "$raw" in
      ''|*[!0-9]*) echo "error: DAWN_WASM_CONTRACT_JOBS must be a positive integer: $raw" >&2; exit 2 ;;
    esac
    [ "$raw" -ge 1 ] || { echo "error: DAWN_WASM_CONTRACT_JOBS must be >= 1: $raw" >&2; exit 2; }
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

jobs="$(detect_jobs)"

# Warm bin/dawn once and reuse its exact java + built JAR directly across
# parallel test workers to skip repeated SHA-256 stamps and C2 warmup.
if [ -n "$dawnc" ]; then
  export DAWN_STD="${DAWN_STD:-$root/std}"
  dawn_cmd=("$dawnc")
  dawn_test_flags=(-O0 --std "$root/std")
else
  dawn_cmd=("$dawn")
  dawn_test_flags=()
  if [ "$dawn" = "$root/bin/dawn" ]; then
    if [ -n "${DAWN_WASM_DOM_JAVA:-}" ] && [ -n "${DAWN_WASM_DOM_SJAR:-}" ] && [ -f "$DAWN_WASM_DOM_SJAR" ]; then
      java_bin="$DAWN_WASM_DOM_JAVA"
      sjar="$DAWN_WASM_DOM_SJAR"
    else
      "$dawn" --version >/dev/null || exit 1
      java_bin="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$dawn")" || exit 1
      sjar="$root/build/dawn-selfhost.jar"
    fi
    if [ -n "$java_bin" ] && [ -f "$sjar" ]; then
      export DAWN_STD="${DAWN_STD:-$root/std}"
      dawn_cmd=("$java_bin" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g -XX:+UseSerialGC -jar "$sjar")
    fi
  fi
fi

# The fixture is copied rather than run in place, because every mutant below
# is an edit to it. Its `[deps]` are relative to where it sits, so they are
# rewritten to absolute paths into the real tree: the packages are read, never
# edited, and copying them too would make bin/dawn rebuild the toolchain once
# per mutant.
plant() { # <dir>
  rm -rf "$1"
  mkdir -p "$(dirname "$1")"
  cp -r "$here/collect" "$1"
  sed -i "s|\"\.\./\.\./\.\./packages/|\"$root/packages/|" "$1/dawn.toml"
}

# Packages are read-only for the search collector mutants (only search.dawn is
# edited), so symlinking packages avoids copying the whole packages/ tree 4x.
plant_search() { # <dir>
  rm -rf "$1"
  mkdir -p "$1/examples/projects"
  ln -s "$root/packages" "$1/packages"
  cp -r "$root/examples/projects/tea_dom_search" "$1/examples/projects/tea_dom_search"
}

pool_pids=()
pool_running=0
pool_launch() {
  if [ "$jobs" -le 1 ]; then
    "$@" || true
    return
  fi
  while [ "$pool_running" -ge "$jobs" ]; do
    wait -n || true
    pool_running=$((pool_running - 1))
  done
  "$@" &
  pool_pids+=("$!")
  pool_running=$((pool_running + 1))
}
pool_drain() {
  local pid
  for pid in "${pool_pids[@]}"; do
    wait "$pid" || true
  done
  pool_pids=()
  pool_running=0
}

# name | sed program over the fixture's src/collect.dawn
mutants=(
  # Verdict two, "emit order is child order": the cell prepends instead of
  # appending. Every child is still there and the element is still one
  # element, so nothing about the shape of the tree moves; only the order
  # does, and only an assertion that compares whole lists sees it.
  'emit-order-reversed|s|acc = acc ++ \[w\]|acc = [w] ++ acc|'
  # Verdict one, "a nested container collects its own children": the
  # container stops installing a collector of its own and forwards its body's
  # children to whoever installed the outer one. The inner children arrive in
  # the parent, flattened, and the `ul` that should have held them is empty.
  'nested-leaks-into-outer|s|  emit(el(tag, kids= kids))|  for w in kids { emit(w) }|'
  # The other half of the same verdict: the container installs its collector,
  # reads it, and then drops what it read. Nothing leaks upward this time,
  # the children simply cease to exist -- which is what an assertion on the
  # outer list alone would not distinguish from the mutant above.
  'nested-drops-its-kids|s|  emit(el(tag, kids= kids))|  emit(el(tag, kids= []))|'
  # Verdict three, "a false condition emits nothing at all": the branch runs
  # whatever the condition said. This is the mutant that says the assertion
  # on the false case has teeth, since a collector that emitted a placeholder
  # for an untaken branch would look identical from inside the true case.
  'false-branch-emits|s|    if show {|    if true {|'
  # And the cell itself: a collector that starts from something nobody
  # emitted. Held separately because the three verdicts above are all about
  # what a body says, and this one is about the cell answering with more than
  # it was told.
  'cell-seeded|s|var acc: List\[Node\[Int\]\] = \[\]|var acc: List[Node[Int]] = [text("ghost")]|'
)

prod=(
  'groups-leak-into-outer|s|        emit(section(g, rows))|        for w in rows { emit(w) }|'
  'every-entry-emitted|s|    if r > 0 \&\& k.group >= 0 {|    if k.group >= 0 {|'
  'selection-cell-crosstalk|s|      if len(hits) == sel {|      if len(hits) == sel + 1 {|'
)

run_base() {
  local fixture="$work/base"
  plant "$fixture"
  if "${dawn_cmd[@]}" test "${dawn_test_flags[@]}" "$fixture" >"$work/base.txt" 2>&1; then
    printf '0\n' >"$work/base.status"
  else
    printf '1\n' >"$work/base.status"
  fi
}

run_fixture_mutant() { # <name> <sed-prog>
  local name="$1" prog="$2" tree="$work/$1" target before
  plant "$tree"
  target="$tree/src/collect.dawn"
  before="$(md5sum "$target")"
  sed -i "$prog" "$target"
  if [ "$before" = "$(md5sum "$target")" ]; then
    printf 'not-applied\n' >"$work/$name.status"
    return
  fi
  if "${dawn_cmd[@]}" test "${dawn_test_flags[@]}" "$tree" >"$work/$name.txt" 2>&1; then
    printf 'survived\n' >"$work/$name.status"
  else
    printf 'killed\n' >"$work/$name.status"
  fi
}

run_search_base() {
  local search_base="$work/search-base"
  plant_search "$search_base"
  if "${dawn_cmd[@]}" test "${dawn_test_flags[@]}" "$search_base/examples/projects/tea_dom_search" >"$work/search.txt" 2>&1; then
    printf '0\n' >"$work/search.status"
  else
    printf '1\n' >"$work/search.status"
  fi
}

run_prod_mutant() { # <name> <sed-prog>
  local name="$1" prog="$2" tree="$work/prod-$1" target before
  plant_search "$tree"
  target="$tree/examples/projects/tea_dom_search/src/search.dawn"
  before="$(md5sum "$target")"
  sed -i "$prog" "$target"
  if [ "$before" = "$(md5sum "$target")" ]; then
    printf 'not-applied\n' >"$work/$name.status"
    return
  fi
  if "${dawn_cmd[@]}" test "${dawn_test_flags[@]}" "$tree/examples/projects/tea_dom_search" >"$work/$name.txt" 2>&1; then
    printf 'survived\n' >"$work/$name.status"
  else
    printf 'killed\n' >"$work/$name.status"
  fi
}

# Schedule larger tea_dom_search tasks first (LPT) alongside fixture tasks.
pool_launch run_search_base
for m in "${prod[@]}"; do
  pool_launch run_prod_mutant "${m%%|*}" "${m#*|}"
done
pool_launch run_base
for m in "${mutants[@]}"; do
  pool_launch run_fixture_mutant "${m%%|*}" "${m#*|}"
done
pool_drain

if [ "$(cat "$work/base.status")" = 0 ]; then
  echo "OK   collector: $(grep -c '^PASS  collect ::' "$work/base.txt") assertions"
else
  echo "FAIL: the collector assertions are red before any mutant was applied:" >&2
  cat "$work/base.txt" >&2
  exit 1
fi

fail=0
holes=0
killed=0
for m in "${mutants[@]}"; do
  name="${m%%|*}"
  case "$(cat "$work/$name.status")" in
    not-applied)
      echo "NOT APPLIED: $name (the sed matched nothing; the mutant is vacuous)"
      holes=$((holes + 1)) ;;
    survived)
      echo "HOLE: $name survived, the assertions do not see it"
      holes=$((holes + 1)) ;;
    killed)
      echo "killed: $name"
      killed=$((killed + 1)) ;;
  esac
done

if [ "$(cat "$work/search.status")" = 0 ]; then
  echo "OK   panel collector: $(grep -c '^PASS  search ::' "$work/search.txt") assertions"
else
  echo "FAIL: the search panel's assertions are red before any mutant was applied:" >&2
  cat "$work/search.txt" >&2
  exit 1
fi

for m in "${prod[@]}"; do
  name="${m%%|*}"
  case "$(cat "$work/$name.status")" in
    not-applied)
      echo "NOT APPLIED: $name (the sed matched nothing; the mutant is vacuous)"
      holes=$((holes + 1)) ;;
    survived)
      echo "HOLE: $name survived, the panel's assertions do not see it"
      holes=$((holes + 1)) ;;
    killed)
      echo "killed: $name"
      killed=$((killed + 1)) ;;
  esac
done

total=$((${#mutants[@]} + ${#prod[@]}))
if [ "$holes" -ne 0 ]; then
  echo "FAIL: $holes of $total collector mutant(s) unaccounted for" >&2
  fail=1
fi
if [ "$fail" != 0 ]; then exit 1; fi
echo "collector ok ($killed/$total mutants killed)"
