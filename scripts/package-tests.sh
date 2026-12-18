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

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"

dawnc="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: package-tests.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: package-tests.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      shift
      ;;
    *)
      echo "usage: package-tests.sh [--dawnc <native dawnc>]" >&2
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

jobs="$(detect_jobs)"
work="$(mktemp -d "${TMPDIR:-/tmp}/package-tests.XXXXXX")"
trap 'rm -rf "$work"' EXIT

pkg_uses_java() {
  local u="$1"
  if [ -f "$u/dawn.toml" ] && grep -Eq '^[[:space:]]*\[java-deps\]' "$u/dawn.toml"; then
    return 0
  fi
  if [ -d "$u/src" ] && grep -Eqr '^[[:space:]]*use[[:space:]]+java[[:space:]]' "$u/src"; then
    return 0
  fi
  return 1
}

run_units=("${units[@]}")
skipped_java=()
if [ -n "$dawnc" ]; then
  run_units=()
  for u in "${units[@]}"; do
    if pkg_uses_java "$u"; then
      skipped_java+=("$u")
    else
      run_units+=("$u")
    fi
  done
  if [ "${#run_units[@]}" -lt 5 ]; then
    echo "FAIL: found only ${#run_units[@]} native package unit(s) under --dawnc" >&2
    exit 1
  fi
fi

if [ -n "$dawnc" ]; then
  head_cli="$dawnc"
  dep_cmd=(python3 scripts/dependency-test-contract/run.py --dawnc "$dawnc")
  # playground/src/play/exec.dawn tests id_of_tool(java_bin()), which only
  # checks that an existing tool answers `-version` with exit 0 and non-empty
  # stdout. Provide a tiny non-Java probe executable when PLAY_JAVA is unset so
  # all 132 playground tests run natively under --dawnc with zero Java calls.
  play_java_probe="$work/play-tool-probe"
  printf '#!/bin/sh\n[ "$1" = "-version" ] && exec "%s" --version\nexit 1\n' "$dawnc" > "$play_java_probe"
  chmod +x "$play_java_probe"
else
  ./bin/dawn --version > /dev/null
  head_java="$(DAWN_LAUNCHER_PRINT_JAVA=1 ./bin/dawn)"
  head_jar="$root/build/dawn-selfhost.jar"
  head_cli="$work/head-cli"
  printf '#!/bin/sh\nDAWN_STD="${DAWN_STD:-%s}" exec "%s" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g -XX:+UseSerialGC -jar "%s" "$@"\n' \
    "$root/std" "$head_java" "$head_jar" > "$head_cli"
  chmod +x "$head_cli"
  dep_cmd=(python3 scripts/dependency-test-contract/run.py)
fi

run_pkg_unit() {
  local u="$1"
  if [ -n "$dawnc" ] && [ "$u" = "playground" ] && [ -z "${PLAY_JAVA:-}" ]; then
    PLAY_JAVA="$play_java_probe" "$head_cli" test "$u"
  else
    "$head_cli" test "$u"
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

dep_ran_in_pool=0
if [ "$jobs" -le 1 ] || [ "${#run_units[@]}" -le 1 ]; then
  for u in "${run_units[@]}"; do
    echo "== $u"
    if ! run_pkg_unit "$u"; then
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
' "${run_units[@]}")
  else
    for i in "${!run_units[@]}"; do dispatch_indices+=("$i"); done
  fi

  pool_pids=()
  pool_running=0
  dep_ran_in_pool=1
  (
    rc=0
    "${dep_cmd[@]}" > "$work/dep.out" 2>&1 || rc=$?
    printf '%s\n' "$rc" > "$work/dep.rc"
  ) &
  pool_pids+=("$!")
  pool_running=$((pool_running + 1))

  for idx in "${dispatch_indices[@]}"; do
    u="${run_units[$idx]}"
    while [ "$pool_running" -ge "$jobs" ]; do
      wait -n || true
      pool_running=$((pool_running - 1))
    done
    (
      rc=0
      run_pkg_unit "$u" > "$work/$idx.out" 2>&1 || rc=$?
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
  echo "FAIL: a package's test blocks did not pass" >&2
  exit 1
fi
if [ -n "$dawnc" ]; then
  echo "OK: ${#run_units[@]} native package unit(s) passed; ${#skipped_java[@]} use-java unit(s) skipped under --dawnc (${skipped_java[*]:-none})"
else
  echo "OK: ${#units[@]} package unit(s), every test block run"
fi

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
  "${dep_cmd[@]}"
fi
