#!/usr/bin/env bash
# Run the test blocks of every source package.
#
# Discovery, not a list (GOV-07). The gate this replaced named five packages by
# hand in .github/workflows/gates.yml; the five it named were the five that
# existed, so it was correct and blind at the same time. A sixth package would
# have joined the tree untested, and nothing would have said so -- forgetting to
# extend a list looks exactly like not having written one. The same lesson had
# already been learned for examples/ (scripts/example-tests.sh); this is it
# applied to packages/.
#
# A package is a directory under packages/ with a dawn.toml. playground/ is a
# consumer rather than a package -- it has its own dawn.toml and [deps] onto
# these -- so it is named separately, and that naming is the whole exemption
# list: there is no way to opt a packages/ entry out.
#
# `dawn test` errors on a target with no test blocks rather than passing
# vacuously, so a package that asserts nothing reds here instead of being
# skipped. That is the intended reading of "every package with a suite of its
# own": every package must have one.
set -euo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

cd "$(dirname "$0")/.."

units=()
for m in packages/*/dawn.toml; do
  [ -e "$m" ] || continue
  units+=("$(dirname "$m")")
done

if [ "${#units[@]}" -lt 5 ]; then
  echo "FAIL: found only ${#units[@]} package(s) under packages/; the tree cannot have shrunk that far" >&2
  exit 1
fi

# The consumers: they exercise the packages through [deps], which is a
# different claim from the packages' own suites and worth keeping in the gate.
units+=(playground)

detect_jobs() {
  local raw="${DAWN_PACKAGE_TESTS_JOBS:-}"
  if [ -n "$raw" ]; then
    case "$raw" in
      ''|*[!0-9]*) echo "error: DAWN_PACKAGE_TESTS_JOBS must be a positive integer: $raw" >&2; exit 2 ;;
    esac
    [ "$raw" -ge 1 ] || { echo "error: DAWN_PACKAGE_TESTS_JOBS must be >= 1: $raw" >&2; exit 2; }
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
work="$(mktemp -d "${TMPDIR:-/tmp}/package-tests.XXXXXX")"
trap 'rm -rf "$work"' EXIT

./bin/dawn --version > /dev/null
head_java="$(DAWN_LAUNCHER_PRINT_JAVA=1 ./bin/dawn)"
head_jar="$root/build/dawn-selfhost.jar"
head_cli="$work/head-cli"
printf '#!/bin/sh\nDAWN_STD="${DAWN_STD:-%s}" exec "%s" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g -XX:+UseSerialGC -jar "%s" "$@"\n' \
  "$root/std" "$head_java" "$head_jar" > "$head_cli"
chmod +x "$head_cli"

fail=0
dep_ran_in_pool=0
if [ "$jobs" -le 1 ] || [ "${#units[@]}" -le 1 ]; then
  for u in "${units[@]}"; do
    echo "== $u"
    if ! "$head_cli" test "$u"; then
      fail=1
    fi
  done
else
  # Schedule dependency-test-contract (heaviest, independent product ownership
  # contract) alongside the package suites in LPT order, replaying all logs in
  # exact original order.
  dispatch_indices=()
  if command -v python3 >/dev/null 2>&1; then
    while IFS= read -r idx; do
      dispatch_indices+=("$idx")
    done < <(python3 -c '
import pathlib, sys
def weight(p):
    root = pathlib.Path(p)
    return sum(f.stat().st_size for f in root.rglob("*.dawn") if f.is_file())
order = sorted(range(len(sys.argv) - 1), key=lambda i: weight(sys.argv[i + 1]), reverse=True)
for i in order:
    print(i)
' "${units[@]}")
  else
    for i in "${!units[@]}"; do dispatch_indices+=("$i"); done
  fi

  pool_pids=()
  pool_running=0
  dep_ran_in_pool=1
  (
    rc=0
    python3 scripts/dependency-test-contract/run.py > "$work/dep.out" 2>&1 || rc=$?
    printf '%s\n' "$rc" > "$work/dep.rc"
  ) &
  pool_pids+=("$!")
  pool_running=$((pool_running + 1))

  for idx in "${dispatch_indices[@]}"; do
    u="${units[$idx]}"
    while [ "$pool_running" -ge "$jobs" ]; do
      wait -n || true
      pool_running=$((pool_running - 1))
    done
    (
      rc=0
      "$head_cli" test "$u" > "$work/$idx.out" 2>&1 || rc=$?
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
  echo "FAIL: a package's test blocks did not pass" >&2
  exit 1
fi
echo "OK: ${#units[@]} package unit(s), every test block run"

# Product ownership is independent of whether the package suites pass.
if [ "$dep_ran_in_pool" -eq 1 ]; then
  if [ -f "$work/dep.out" ]; then
    cat "$work/dep.out"
  fi
  dep_rc=1
  if [ -f "$work/dep.rc" ]; then
    dep_rc="$(cat "$work/dep.rc")"
  fi
  exit "$dep_rc"
else
  python3 scripts/dependency-test-contract/run.py
fi
