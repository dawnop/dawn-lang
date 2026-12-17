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

cd "$(dirname "$0")/.."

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

root="$(pwd)"
jobs="$(detect_jobs)"
work="$(mktemp -d "${TMPDIR:-/tmp}/example-tests.XXXXXX")"
trap 'rm -rf "$work"' EXIT

./bin/dawn --version > /dev/null
head_java="$(DAWN_LAUNCHER_PRINT_JAVA=1 ./bin/dawn 2>/dev/null || true)"
head_jar="$root/build/dawn-selfhost.jar"
head_cli=""
if [ -n "$head_java" ] && [ -x "$head_java" ] && [ -f "$head_jar" ]; then
  head_cli="$work/head-cli"
  printf '#!/bin/sh\nDAWN_STD="${DAWN_STD:-%s}" exec "%s" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g -XX:+UseSerialGC -jar "%s" "$@"\n' \
    "$root/std" "$head_java" "$head_jar" > "$head_cli"
  chmod +x "$head_cli"
fi

run_unit() {
  local u="$1"
  if [ -n "$head_cli" ]; then
    "$head_cli" test "$u"
  else
    ./bin/dawn test "$u"
  fi
}

fail=0
if [ "$jobs" -le 1 ] || [ "${#units[@]}" -le 1 ]; then
  for u in "${units[@]}"; do
    echo "== $u"
    if ! run_unit "$u"; then
      fail=1
    fi
  done
else
  pool_pids=()
  pool_running=0
  for idx in "${!units[@]}"; do
    u="${units[$idx]}"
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

  for idx in "${!units[@]}"; do
    u="${units[$idx]}"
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
echo "OK: ${#units[@]} example unit(s), every test block run"
