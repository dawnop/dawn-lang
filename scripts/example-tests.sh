#!/usr/bin/env bash
# Run the test blocks of every example. Entry points are a separate contract:
# scripts/example-main-contract/run.py executes every gallery `main` with its
# registered argv/stdin and checks stdout, stderr, and exit byte-for-byte.
#
# Discovery, not a list. The gate this replaced named two files by hand, so the
# other eleven examples carried assertions nothing ever executed -- and a new
# example joined them by default, silently, because forgetting to extend a list
# looks exactly like not having written one. Here a file that exists is a file
# whose test blocks run; the main-contract gate independently covers programs.
#
# The unit rule is the site generator's (site/src/gen/examples.dawn): under
# examples/<group>/, a directory with a src/ in it is one multi-module project,
# and any other .dawn file is one program.
#
# `dawn test` errors on a file with no test blocks rather than passing
# vacuously, which is the behaviour this script wants: an example with nothing
# to assert is a gap, and it reds here instead of being skipped.
set -euo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"

dawnc="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: example-tests.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: example-tests.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      shift
      ;;
    *)
      echo "usage: example-tests.sh [--dawnc <native dawnc>]" >&2
      exit 2
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
fi

cd "$root"

units=()
for group in examples/*/; do
  for entry in "$group"*; do
    if [ -d "$entry" ]; then
      if [ -d "$entry/src" ]; then units+=("${entry%/}"); fi
    elif [ "${entry##*.}" = dawn ]; then
      units+=("$entry")
    fi
  done
done

if [ "${#units[@]}" -lt 10 ]; then
  echo "FAIL: found only ${#units[@]} example unit(s); the tree cannot have shrunk that far" >&2
  exit 1
fi

detect_jobs() {
  local raw="${DAWN_EXAMPLE_TESTS_JOBS:-}"
  if [ -n "$raw" ]; then
    case "$raw" in
      ''|*[!0-9]*) echo "error: DAWN_EXAMPLE_TESTS_JOBS must be a positive integer: $raw" >&2; exit 2 ;;
    esac
    [ "$raw" -ge 1 ] || { echo "error: DAWN_EXAMPLE_TESTS_JOBS must be >= 1: $raw" >&2; exit 2; }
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
work="$(mktemp -d "${TMPDIR:-/tmp}/example-tests.XXXXXX")"
trap 'rm -rf "$work"' EXIT

unit_uses_java() {
  local u="$1"
  if [ -d "$u" ]; then
    if [ -f "$u/dawn.toml" ] && grep -Eq '^[[:space:]]*\[java-deps\]' "$u/dawn.toml"; then
      return 0
    fi
    if [ -d "$u/src" ] && grep -Eqr '^[[:space:]]*use[[:space:]]+java[[:space:]]' "$u/src"; then
      return 0
    fi
    return 1
  fi
  grep -Eq '^[[:space:]]*use[[:space:]]+java[[:space:]]' "$u"
}

run_units=("${units[@]}")
skipped_java=()
if [ -n "$dawnc" ]; then
  run_units=()
  for u in "${units[@]}"; do
    if unit_uses_java "$u"; then
      skipped_java+=("$u")
    else
      run_units+=("$u")
    fi
  done
  if [ "${#run_units[@]}" -lt 10 ]; then
    echo "FAIL: found only ${#run_units[@]} pure-Dawn example unit(s) under --dawnc" >&2
    exit 1
  fi
fi

head_cli=""
if [ -z "$dawnc" ]; then
  ./bin/dawn --version > /dev/null
  head_java="$(DAWN_LAUNCHER_PRINT_JAVA=1 ./bin/dawn 2>/dev/null || true)"
  head_jar="$root/build/dawn-selfhost.jar"
  if [ -n "$head_java" ] && [ -x "$head_java" ] && [ -f "$head_jar" ]; then
    head_cli="$work/head-cli"
    printf '#!/bin/sh\nDAWN_STD="${DAWN_STD:-%s}" exec "%s" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g -XX:+UseSerialGC -jar "%s" "$@"\n' \
      "$root/std" "$head_java" "$head_jar" > "$head_cli"
    chmod +x "$head_cli"
  fi
fi

run_unit() {
  local u="$1"
  if [ -n "$dawnc" ]; then
    "$dawnc" test "$u"
  elif [ -n "$head_cli" ]; then
    "$head_cli" test "$u"
  else
    ./bin/dawn test "$u"
  fi
}

fail=0
if [ -n "$dawnc" ] && [ "${#skipped_java[@]}" -gt 0 ]; then
  for u in "${skipped_java[@]}"; do
    rc=0
    "$dawnc" check "$u" > "$work/skip.out" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ] || ! grep -Fq '`use java` is not available in this compiler' "$work/skip.out"; then
      cat "$work/skip.out" >&2
      echo "FAIL: $u was classified as use-java but native check did not refuse it (rc=$rc)" >&2
      fail=1
    else
      echo "SKIP (use java; native refusal verified): $u"
    fi
  done
fi

if [ "$jobs" -le 1 ] || [ "${#run_units[@]}" -le 1 ]; then
  for u in "${run_units[@]}"; do
    echo "== $u"
    if ! run_unit "$u"; then
      fail=1
    fi
  done
else
  pool_pids=()
  pool_running=0
  for idx in "${!run_units[@]}"; do
    u="${run_units[$idx]}"
    while [ "$pool_running" -ge "$jobs" ]; do
      wait -n || true
      pool_running=$((pool_running - 1))
    done
    (
      rc=0
      run_unit "$u" > "$work/$idx.out" 2>&1 || rc=$?
      printf '%s\n' "$rc" > "$work/$idx.rc"
    ) &
    pool_pids+=("$!")
    pool_running=$((pool_running + 1))
  done
  for pid in "${pool_pids[@]}"; do
    wait "$pid" || true
  done

  for idx in "${!run_units[@]}"; do
    u="${run_units[$idx]}"
    echo "== $u"
    if [ -f "$work/$idx.out" ]; then
      cat "$work/$idx.out"
    fi
    if [ ! -f "$work/$idx.rc" ] || [ "$(cat "$work/$idx.rc")" != 0 ]; then
      fail=1
    fi
  done
fi

if [ "$fail" != 0 ]; then
  echo "FAIL: an example's test blocks did not pass" >&2
  exit 1
fi
if [ -n "$dawnc" ]; then
  echo "OK: ${#run_units[@]} native example unit(s) passed; ${#skipped_java[@]} use-java unit(s) skipped under --dawnc (${skipped_java[*]:-none})"
else
  echo "OK: ${#units[@]} example unit(s), every test block run"
fi
