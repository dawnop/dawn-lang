#!/usr/bin/env bash
# Init flags, both halves, and the mutants that say the assertions are looking.
#
#   ./scripts/wasm-dom-contract/flags.sh
#
# Flags are the one string the page knows and the guest does not, handed to an
# application's `init` on the first turn and never again
# (`tea_dom/reactor.serve_with_flags`). run.sh calls this before it builds
# anything, because neither leg needs a wasm toolchain.
#
# It is here rather than in a gate of its own for the reason keyed-ops.sh and
# payload.sh are: it is about the same files the transcripts are about, and it
# pins what those transcripts cannot reach. Both demo applications start from a
# constant, so their transcripts are byte-identical whether the bridge sends a
# `flags` field, drops one, or invents one -- there is nothing in either tree
# that a flag could change.
#
# Two legs, one per half of the boundary:
#
#   host    node drives `Reactor.init` and `mount` straight (flags.mjs). What
#           it holds is the request line: absent stays absent, a string is
#           carried verbatim, and `mount`'s option reaches the first turn.
#   guest   bin/dawn runs examples/projects/tea_dom_flags over the session
#           pinned in scripts/example-main-contract/registry.json, which is an
#           application whose whole view is a function of its flags.
#
# The guest leg reads that registry rather than keeping a transcript of its
# own. One golden and not two: the registry entry is what CI already enforces
# on every push, and what this adds is the evidence that the pin has teeth --
# a second copy here could only drift away from it.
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

if ! command -v node >/dev/null; then
  echo "MISSING: node is not on PATH (it is the bridge's runtime)." >&2
  exit 1
fi
if [ -z "$dawnc" ]; then
  dawn="${DAWN_BIN:-$root/bin/dawn}"
  if [ ! -x "$dawn" ]; then
    echo "MISSING: $dawn is not executable (the guest leg compiles Dawn)." >&2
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

if [ -n "$dawnc" ]; then
  export DAWN_STD="${DAWN_STD:-$root/std}"
  dawn_cmd=("$dawnc")
  dawn_run_flags=(-O0 --std "$root/std")
else
  dawn_cmd=("$dawn")
  dawn_run_flags=()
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

# Copy only packages/tea-dom (the package flags mutants edit); symlink the
# rest of packages/ so workers avoid duplicating untouched libraries.
plant_packages_for_tea_dom() { # <dir>
  mkdir -p "$1/packages"
  local p
  for p in "$root/packages"/*; do
    local base
    base="$(basename "$p")"
    if [ "$base" = tea-dom ]; then
      cp -r "$p" "$1/packages/tea-dom"
    else
      ln -s "$p" "$1/packages/$base"
    fi
  done
}

plant_host() { # <dir>
  rm -rf "$1"
  mkdir -p "$1/scripts"
  plant_packages_for_tea_dom "$1"
  cp -r "$here" "$1/scripts/wasm-dom-contract"
}

plant_guest() { # <dir>
  rm -rf "$1"
  mkdir -p "$1/examples/projects"
  plant_packages_for_tea_dom "$1"
  cp -r "$root/examples/projects/tea_dom_flags" "$1/examples/projects/tea_dom_flags"
}

if ! python3 - "$root/scripts/example-main-contract/registry.json" "$work" <<'PY'
import json
import pathlib
import sys

registry, work = sys.argv[1], pathlib.Path(sys.argv[2])
target = "examples/projects/tea_dom_flags"
with open(registry, encoding="utf-8") as source:
    entries = json.load(source)["targets"]
cases = [case for entry in entries if entry["target"] == target for case in entry["cases"]]
if len(cases) != 1:
    sys.exit(f"expected exactly one registered case for {target}, found {len(cases)}")
(work / "stdin.txt").write_text(cases[0]["stdin"], encoding="utf-8")
(work / "expected.txt").write_text(cases[0]["stdout"], encoding="utf-8")
PY
then
  echo "FAIL: could not read the pinned session out of the example-main registry" >&2
  exit 1
fi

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

run_host_base() {
  if node --no-warnings "$here/flags.mjs" >"$work/host.txt" 2>&1; then
    printf '0\n' >"$work/host.status"
  else
    printf '1\n' >"$work/host.status"
  fi
}

run_host_mutant() { # <name>
  local name="$1" tree="$work/tree-$1" reason
  plant_host "$tree"
  if ! reason="$(python3 "$here/mutate.py" "$name" "$tree" 2>&1)"; then
    printf 'not-applied\n' >"$work/$name.status"
    printf '%s\n' "$reason" >"$work/$name.reason"
    return
  fi
  if node --no-warnings "$tree/scripts/wasm-dom-contract/flags.mjs" >/dev/null 2>&1; then
    printf 'survived\n' >"$work/$name.status"
  else
    printf 'killed\n' >"$work/$name.status"
  fi
}

run_guest_base() {
  local tree="$work/base"
  plant_guest "$tree"
  if "${dawn_cmd[@]}" run "${dawn_run_flags[@]}" "$tree/examples/projects/tea_dom_flags" \
    <"$work/stdin.txt" >"$work/guest-actual.txt" 2>/dev/null &&
    cmp -s "$work/guest-actual.txt" "$work/expected.txt"; then
    printf '0\n' >"$work/guest-base.status"
  else
    printf '1\n' >"$work/guest-base.status"
  fi
}

run_guest_mutant() { # <name>
  local name="$1" tree="$work/tree-$1" reason
  plant_guest "$tree"
  if ! reason="$(python3 "$here/mutate.py" "$name" "$tree" 2>&1)"; then
    printf 'not-applied\n' >"$work/$name.status"
    printf '%s\n' "$reason" >"$work/$name.reason"
    return
  fi
  if "${dawn_cmd[@]}" run "${dawn_run_flags[@]}" "$tree/examples/projects/tea_dom_flags" \
    <"$work/stdin.txt" >"$work/$name-actual.txt" 2>/dev/null &&
    cmp -s "$work/$name-actual.txt" "$work/expected.txt"; then
    printf 'survived\n' >"$work/$name.status"
  else
    printf 'killed\n' >"$work/$name.status"
  fi
}

# Schedule guest Dawn runs first (longer) alongside fast host node checks.
pool_launch run_guest_base
pool_launch run_guest_mutant flags-ignored-at-the-turn
pool_launch run_guest_mutant flags-never-decoded
pool_launch run_host_base
pool_launch run_host_mutant absent-flag-becomes-empty
pool_launch run_host_mutant mount-drops-the-flags
pool_drain

if [ "$(cat "$work/host.status")" = 0 ]; then
  echo "OK   host flags: $(grep -c '^OK' "$work/host.txt") assertions"
else
  echo "FAIL: the host flag assertions are red before any mutant was applied:" >&2
  cat "$work/host.txt" >&2
  exit 1
fi

fail=0
holes=0
killed=0
report_mutant() { # <name>
  local name="$1"
  case "$(cat "$work/$name.status")" in
    not-applied)
      echo "NOT APPLIED: $name ($(cat "$work/$name.reason"); the mutant is vacuous)"
      holes=$((holes + 1)) ;;
    survived)
      echo "HOLE: $name survived, the assertions do not see it"
      holes=$((holes + 1)) ;;
    killed)
      echo "killed: $name"
      killed=$((killed + 1)) ;;
  esac
}

report_mutant absent-flag-becomes-empty
report_mutant mount-drops-the-flags

if [ "$(cat "$work/guest-base.status")" = 0 ]; then
  echo "OK   guest flags: the pinned session replays, byte for byte"
else
  echo "FAIL: the pinned flags session is red before any mutant was applied:" >&2
  diff -u "$work/expected.txt" "$work/guest-actual.txt" | sed -n '1,20p' >&2
  exit 1
fi

report_mutant flags-ignored-at-the-turn
report_mutant flags-never-decoded

if [ "$holes" -ne 0 ]; then
  echo "FAIL: $holes of $((holes + killed)) flag mutant(s) unaccounted for" >&2
  fail=1
fi
if [ "$fail" != 0 ]; then exit 1; fi
echo "flags ok ($killed/$((holes + killed)) mutants killed)"
