#!/usr/bin/env bash
# Build tracked Java fixtures into a private file:// repository, then compile
# an observed LSP server and every behavioral mutant from private selfhost
# copies. Bootstrap is only the compiler runner; fixture resolution cannot use
# a public repository, ignored jar, or pre-existing selfhost build artifact.
#
# Opt-in native mode (`--dawnc <native dawnc>` or `DAWNC_BIN`) runs the 11
# pure-Dawn workspace cases and compiles/runs their 13 pure-Dawn behavioral
# mutants natively without invoking Java, while explicitly reporting the 9
# JVM/Maven-lease cases and 9 lease mutants as skipped.
set -euo pipefail

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/lsp-workspace-contract"
default_dawn="$root/bin/dawn"
dawn=${DAWN_BIN:-"$default_dawn"}
dawnc="${DAWNC_BIN:-}"
cc_bin="${CC:-cc}"

usage() {
  echo "usage: run.sh [--dawnc <native dawnc>]" >&2
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || usage
      shift
      ;;
    *)
      usage
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/lsp-workspace-contract.XXXXXX")"
head_java=java
head_jar=
jobs=1
cc_per_worker=1

cleanup() {
  local p
  if [ -d "$work/active-pids" ]; then
    for p in "$work/active-pids"/*; do
      [ -f "$p" ] || continue
      p=$(basename "$p")
      pkill -KILL -P "$p" 2>/dev/null || true
      kill -KILL "$p" 2>/dev/null || true
    done
  fi
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  echo "lsp-workspace-contract: $*" >&2
  exit 1
}

detect_jobs() {
  if [ -n "${DAWN_LSP_CONTRACT_JOBS:-}" ]; then
    case "$DAWN_LSP_CONTRACT_JOBS" in
      ''|*[!0-9]*|0) fail "DAWN_LSP_CONTRACT_JOBS must be a positive integer: $DAWN_LSP_CONTRACT_JOBS" ;;
    esac
    jobs=$DAWN_LSP_CONTRACT_JOBS
    return 0
  fi
  jobs=$(python3 -c 'import os
c = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
print(max(1, min(c, 4)))')
}

if [ -n "$dawnc" ]; then
  for command in python3 "$cc_bin"; do
    command -v "$command" > /dev/null || fail "missing required command: $command"
  done
else
  for command in java javac jar python3; do
    command -v "$command" > /dev/null || fail "missing required command: $command"
  done
fi

# The design heading is a hard count claim. Its case roster is workspace.py's
# CASES dictionary; its mutant roster is the top-level expect_mutant_red calls
# below, because only a call that compiles a mutant and runs its owning case is
# a behavioral negative control. The preflight also perturbs both documented
# counts so a checker that can no longer go red fails before the expensive
# private compiler builds begin.
python3 "$here/roster_check.py" --self-test

detect_jobs
repo="$work/maven"
mkdir -p "$repo"

if [ -n "$dawnc" ]; then
  avail_cpus=$(python3 -c 'import os; print(len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1))')
  cc_per_worker=$((avail_cpus / jobs))
  [ "$cc_per_worker" -lt 1 ] && cc_per_worker=1
  [ "$cc_per_worker" -gt 8 ] && cc_per_worker=8
  cc_cache="$work/cc-cache"
  mkdir -p "$cc_cache"
  if [ -z "${DAWN_STD:-}" ] && [ -d "$root/std" ]; then
    export DAWN_STD="$root/std"
  fi
else
  "$dawn" --version > "$work/version.out" 2> "$work/version.err" || {
    cat "$work/version.out" >&2
    cat "$work/version.err" >&2
    fail "current compiler did not initialize"
  }
  if [ -z "${DAWN_BIN:-}" ]; then
    head_java=$(DAWN_LAUNCHER_PRINT_JAVA=1 "$dawn" | tail -n 1)
    [ -n "$head_java" ] || fail "could not resolve launcher java"
    head_jar="$root/build/dawn-selfhost.jar"
    if [ -z "${DAWN_STD:-}" ] && [ -d "$root/std" ]; then
      export DAWN_STD="$root/std"
    fi
  fi

  build_fixture() {
    local flavor=$1
    local artifact="api-$flavor"
    local classes="$work/classes-$flavor"
    local target="$repo/fixture/$artifact/1"
    mkdir -p "$classes" "$target"
    javac --release 17 -d "$classes" \
      "$here/fixtures/$flavor/src/fixture/Shared.java"
    jar --create --file "$target/$artifact-1.jar" -C "$classes" .
    cat > "$target/$artifact-1.pom" <<EOF
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <groupId>fixture</groupId>
  <artifactId>$artifact</artifactId>
  <version>1</version>
</project>
EOF
  }

  build_fixture a
  build_fixture b
fi

is_pure_dawn_case() {
  case "$1" in
    live-overlay|unsaved-module|current-module-completion|source-root-identity|did-close|diagnostics-current|diagnostics-empty|diagnostics-source-view|duplicate-canonical|symlink-identity|definition-root)
      return 0 ;;
    *)
      return 1 ;;
  esac
}

prepare_subject() {
  local name=$1
  SUBJECT="$work/$name"
  mkdir -p "$SUBJECT"
  if [ -n "$dawnc" ]; then
    SUBJECT_BIN="$SUBJECT/dawnc"
    SUBJECT_NATIVE_ENTRY="$(python3 -B "$root/scripts/native-source-tree.py" "$SUBJECT/tree")"
    SUBJECT_SELFHOST="$SUBJECT/tree/selfhost"
  else
    SUBJECT_JAR="$SUBJECT/compiler.jar"
    cp -R "$root/selfhost" "$SUBJECT/selfhost"
    rm -rf "$SUBJECT/selfhost/build" "$SUBJECT/selfhost/.dawn"
    cp -R "$root/compiler-plan" "$SUBJECT/compiler-plan"
    rm -rf "$SUBJECT/compiler-plan/build" "$SUBJECT/compiler-plan/.dawn"
    ln -s "$root/packages" "$SUBJECT/packages"
    SUBJECT_SELFHOST="$SUBJECT/selfhost"
  fi
}

compile_native_units() {
  local units_dir=$1
  local out_bin=$2
  local cjobs=$3
  python3 -B - "$cc_bin" "$root/runtime/c" "$cc_cache" "$units_dir" "$out_bin" "$cjobs" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import subprocess
import sys

cc_bin = sys.argv[1]
runtime_dir = Path(sys.argv[2])
cache_dir = Path(sys.argv[3])
units_dir = Path(sys.argv[4])
out_bin = Path(sys.argv[5])
cjobs = max(1, int(sys.argv[6]))

rt_h = runtime_dir / "dawn_rt.h"
rt_c = runtime_dir / "dawn_rt.c"
prog_h = units_dir / "dawn_prog.h"
# Mutants are throwaway binaries exercised on a single small LSP fixture, so
# -O0 avoids paying -O2 codegen cost 13 times while preserving full C semantics.
ccflags = [
    "-std=c11",
    "-Wno-parentheses-equality",
    "-O0",
    "-fwrapv",
    "-fexceptions",
    "-fno-strict-aliasing",
    "-ffp-contract=off",
    "-pthread",
    "-I",
    str(runtime_dir),
]
rt_h_bytes = rt_h.read_bytes()
prog_h_bytes = prog_h.read_bytes() if prog_h.is_file() else b""
base_key = ("\0".join([cc_bin, *ccflags]) + "\0").encode("utf-8")

srcs = sorted(units_dir.glob("tu*.c"))
if not srcs:
    main_c = units_dir / "main.c"
    if not main_c.is_file():
        raise SystemExit(f"no translation units in {units_dir}")
    srcs = [main_c]
srcs.append(rt_c)

def obj_for(src: Path) -> tuple[Path, Path]:
    h = hashlib.sha256()
    h.update(base_key)
    h.update(rt_h_bytes)
    if src != rt_c:
        h.update(prog_h_bytes)
    h.update(src.read_bytes())
    return src, cache_dir / f"{h.hexdigest()}.o"

pairs = [obj_for(s) for s in srcs]
missing = [(src, obj) for src, obj in pairs if not obj.is_file()]
missing.sort(key=lambda item: -item[0].stat().st_size)

def build_one(item: tuple[Path, Path]) -> None:
    src, obj = item
    if obj.is_file():
        return
    tmp = cache_dir / f".{obj.name}.{os.getpid()}.tmp"
    try:
        res = subprocess.run([cc_bin, *ccflags, "-c", str(src), "-o", str(tmp)])
        if res.returncode != 0:
            raise SystemExit(res.returncode)
        os.replace(tmp, obj)
    finally:
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass

if missing:
    with ThreadPoolExecutor(max_workers=cjobs) as pool:
        list(pool.map(build_one, missing))

if str(out_bin) != "-":
    link = subprocess.run(
        [cc_bin, *ccflags, "-o", str(out_bin), *[str(obj) for _, obj in pairs], "-lm"]
    )
    if link.returncode != 0:
        raise SystemExit(link.returncode)
PY
}

build_subject() {
  local name=$1
  if [ -n "$dawnc" ]; then
    mkdir -p "$SUBJECT/c"
    if ! "$dawnc" emitc "$SUBJECT_NATIVE_ENTRY" --split "$SUBJECT/c" \
        > "$SUBJECT/build.out" 2> "$SUBJECT/build.err" ||
        ! compile_native_units "$SUBJECT/c" "$SUBJECT_BIN" "$cc_per_worker" \
          >> "$SUBJECT/build.out" 2>> "$SUBJECT/build.err"; then
      cat "$SUBJECT/build.out" >&2
      cat "$SUBJECT/build.err" >&2
      fail "$name private native selfhost did not compile"
    fi
    return 0
  fi
  # Use warmed JAR + C1-only strictly for the short-lived mutant build step;
  # the tested LSP server below keeps its unmodified JVM flags.
  if [ -n "$head_jar" ]; then
    if ! JDK_JAVA_OPTIONS="${JDK_JAVA_OPTIONS:--XX:TieredStopAtLevel=1}" \
        DAWN_SELFHOST_CP="" "$head_java" -XX:-UsePerfData -Xss512m -Xmx2g \
        -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$head_jar" build \
        "$SUBJECT/selfhost" -o "$SUBJECT_JAR" --std "$root/std" \
        --vendor org/objectweb/asm --vendor coursierapi \
        > "$SUBJECT/build.out" 2> "$SUBJECT/build.err"; then
      cat "$SUBJECT/build.out" >&2
      cat "$SUBJECT/build.err" >&2
      fail "$name private selfhost did not compile"
    fi
  else
    if ! DAWN_SELFHOST_CP="" "$dawn" build "$SUBJECT/selfhost" \
        -o "$SUBJECT_JAR" --std "$root/std" \
        --vendor org/objectweb/asm --vendor coursierapi \
        > "$SUBJECT/build.out" 2> "$SUBJECT/build.err"; then
      cat "$SUBJECT/build.out" >&2
      cat "$SUBJECT/build.err" >&2
      fail "$name private selfhost did not compile"
    fi
  fi
}

run_contract() {
  local server_path=$1
  local contract_work=$2
  shift 2
  if [ -n "$dawnc" ]; then
    python3 "$here/workspace.py" "$@" \
      --repo "$root" \
      --fixture-root "$contract_work/fixtures" \
      --maven-repo "$repo" \
      --cache "$contract_work/cache" \
      -- "$server_path" lsp
  else
    python3 "$here/workspace.py" "$@" \
      --repo "$root" \
      --fixture-root "$contract_work/fixtures" \
      --maven-repo "$repo" \
      --cache "$contract_work/cache" \
      -- java -XX:-UsePerfData -Xss512m -Xmx2g -jar "$server_path" lsp
  fi
}

if [ -n "$dawnc" ]; then
  if ! run_contract "$dawnc" "$work" --pure-dawn-only > "$work/positive.out" 2>&1; then
    cat "$work/positive.out" >&2
    fail "positive native workspace contract failed"
  fi
  cat "$work/positive.out"
  # Pre-populate the content-addressed .o cache once from the unmutated native
  # source tree so the 13 single-file mutants only recompile changed units.
  prepare_subject cache-seed
  mkdir -p "$SUBJECT/c"
  if ! "$dawnc" emitc "$SUBJECT_NATIVE_ENTRY" --split "$SUBJECT/c" \
      > "$SUBJECT/build.out" 2> "$SUBJECT/build.err" ||
      ! compile_native_units "$SUBJECT/c" "-" "$avail_cpus" \
        >> "$SUBJECT/build.out" 2>> "$SUBJECT/build.err"; then
    cat "$SUBJECT/build.out" >&2
    cat "$SUBJECT/build.err" >&2
    fail "native unit cache warm-up failed"
  fi
  rm -rf "$SUBJECT"
else
  prepare_subject observed
  python3 "$here/mutate.py" observe "$SUBJECT_SELFHOST"
  build_subject observed
  if ! run_contract "$SUBJECT_JAR" "$work" > "$work/positive.out" 2>&1; then
    cat "$work/positive.out" >&2
    fail "positive workspace contract failed"
  fi
  cat "$work/positive.out"
  rm -rf "$SUBJECT"
fi

q_name=()
q_case=()
q_expected=()
q_merged_cp=()
skipped_mutants=()

run_one_mutant() {
  local name=$1
  local case_name=$2
  local expected=$3
  local merged_cp=$4
  prepare_subject "mutant-$name"
  if [ -n "$merged_cp" ]; then
    export DAWN_LSP_MUTANT_MERGED_CP="$merged_cp"
  else
    unset DAWN_LSP_MUTANT_MERGED_CP
  fi
  python3 "$here/mutate.py" "$name" "$SUBJECT_SELFHOST"
  build_subject "$name mutant"
  echo "PASS  $name mutant compiles"
  set +e
  if [ -n "$dawnc" ]; then
    run_contract "$SUBJECT_BIN" "$SUBJECT" --case "$case_name" \
      > "$SUBJECT/run.out" 2>&1
  else
    run_contract "$SUBJECT_JAR" "$SUBJECT" --case "$case_name" \
      > "$SUBJECT/run.out" 2>&1
  fi
  local status=$?
  set -e
  unset DAWN_LSP_MUTANT_MERGED_CP
  if [ "$status" -eq 0 ]; then
    fail "$name mutant stayed green"
  fi
  if ! grep -Fq "$expected" "$SUBJECT/run.out"; then
    cat "$SUBJECT/run.out" >&2
    fail "$name mutant missed its owning assertion"
  fi
  echo "PASS  $name mutant compiles, then turns $case_name red"
  rm -rf "$SUBJECT"
}

expect_mutant_red() {
  if [ -n "$dawnc" ] && ! is_pure_dawn_case "$2"; then
    skipped_mutants+=("$1")
    return 0
  fi
  q_name+=("$1")
  q_case+=("$2")
  q_expected+=("$3")
  q_merged_cp+=("${DAWN_LSP_MUTANT_MERGED_CP:-}")
}

run_queued_mutants() {
  local total=${#q_name[@]}
  local out_dir="$work/mutant-out"
  mkdir -p "$out_dir" "$work/active-pids"
  if [ "$jobs" -le 1 ] || [ "$total" -le 1 ]; then
    local idx
    for ((idx = 0; idx < total; idx++)); do
      run_one_mutant "${q_name[$idx]}" "${q_case[$idx]}" "${q_expected[$idx]}" "${q_merged_cp[$idx]}"
    done
    return 0
  fi
  local -a pids=()
  local -a pid_idx=()
  local next=0 running=0 idx rc done_pid finished_i k p
  while [ "$next" -lt "$total" ] || [ "$running" -gt 0 ]; do
    while [ "$running" -lt "$jobs" ] && [ "$next" -lt "$total" ]; do
      idx=$next
      next=$((next + 1))
      (
        run_one_mutant "${q_name[$idx]}" "${q_case[$idx]}" "${q_expected[$idx]}" "${q_merged_cp[$idx]}"
      ) >"$out_dir/$idx.out" 2>"$out_dir/$idx.err" &
      p=$!
      : > "$work/active-pids/$p"
      pids+=("$p")
      pid_idx+=("$idx")
      running=$((running + 1))
    done
    done_pid=""
    rc=0
    wait -n -p done_pid "${pids[@]}" || rc=$?
    rm -f "$work/active-pids/$done_pid"
    local -a new_pids=() new_idx=()
    finished_i=-1
    for ((k = 0; k < ${#pids[@]}; k++)); do
      if [ "${pids[$k]}" = "$done_pid" ]; then
        finished_i=${pid_idx[$k]}
      else
        new_pids+=("${pids[$k]}")
        new_idx+=("${pid_idx[$k]}")
      fi
    done
    if [ "${#new_pids[@]}" -gt 0 ]; then
      pids=("${new_pids[@]}")
      pid_idx=("${new_idx[@]}")
    else
      pids=()
      pid_idx=()
    fi
    running=${#pids[@]}
    if [ "$rc" -ne 0 ]; then
      if [ "${#pids[@]}" -gt 0 ]; then
        for p in "${pids[@]}"; do
          pkill -KILL -P "$p" 2>/dev/null || true
          kill -KILL "$p" 2>/dev/null || true
          rm -f "$work/active-pids/$p"
        done
        wait "${pids[@]}" 2>/dev/null || true
      fi
      if [ "$finished_i" -ge 0 ]; then
        if [ -s "$out_dir/$finished_i.out" ]; then cat "$out_dir/$finished_i.out" >&2; fi
        if [ -s "$out_dir/$finished_i.err" ]; then cat "$out_dir/$finished_i.err" >&2; fi
      fi
      exit "$rc"
    fi
  done
  for ((idx = 0; idx < total; idx++)); do
    if [ -s "$out_dir/$idx.out" ]; then cat "$out_dir/$idx.out"; fi
  done
}

expect_mutant_red single-overlay live-overlay SINGLE_OVERLAY_NOT_SHARED
expect_mutant_red didclose-no-rebuild did-close DIDCLOSE_ROLLBACK_MISSING
expect_mutant_red only-current-diagnostics diagnostics-current WORKSPACE_DIAGNOSTICS_CURRENT_ONLY
expect_mutant_red drop-diagnostics-version diagnostics-current DIAGNOSTIC_VERSION_MISSING
expect_mutant_red unopened-version-zero did-close UNOPENED_URI_VERSION_PUBLISHED
expect_mutant_red skip-empty-diagnostics diagnostics-empty EMPTY_DIAGNOSTIC_CLEAR_MISSING
expect_mutant_red wrong-source-view diagnostics-source-view DIAGNOSTIC_SOURCE_VIEW_MISMATCH
expect_mutant_red duplicate-last-wins duplicate-canonical DUPLICATE_CANONICAL_LAST_WINS
expect_mutant_red lexical-identity symlink-identity SYMLINK_IDENTITY_SPLIT
expect_mutant_red ignore-unsaved-module unsaved-module UNSAVED_MODULE_IGNORED
expect_mutant_red current-module-self current-module-completion CURRENT_MODULE_SELF_SUGGESTED
expect_mutant_red extensionless-project-member extensionless-standalone EXTENSIONLESS_JOINED_PROJECT
expect_mutant_red project-only-identity source-root-identity SOURCE_ROOT_WORKSPACE_MERGED
expect_mutant_red global-definition definition-root GLOBAL_DEFINITION_LEAK

merged_cp="$repo/fixture/api-a/1/api-a-1.jar$(python3 -c 'import os; print(os.pathsep, end="")')$repo/fixture/api-b/1/api-b-1.jar"
export DAWN_LSP_MUTANT_MERGED_CP="$merged_cp"
expect_mutant_red merged-java-lease java-roots JAVA_WORKSPACE_LEASE_SHARED
unset DAWN_LSP_MUTANT_MERGED_CP

expect_mutant_red last-close-retains-lease lease-lifecycle LAST_CLOSE_LEASE_RETAINED
expect_mutant_red retry-unavailable-on-change unavailable-retry UNAVAILABLE_DIDCHANGE_RETRIED
expect_mutant_red refresh-skips-replan manifest-refresh MANIFEST_REFRESH_MISSING
expect_mutant_red exit-bypasses-cleanup lease-cleanup EXIT_CLEANUP_BYPASSED
expect_mutant_red close-uncaught close-failure CLOSE_FAILURE_SKIPPED_REMAINING
expect_mutant_red external-owner-clears external-diagnostics EXTERNAL_DIAGNOSTIC_AGGREGATION_MISMATCH
expect_mutant_red standalone-system-loader standalone STANDALONE_SYSTEM_LOADER_LEAK

run_queued_mutants
if [ -n "$dawnc" ]; then
  for skipped_m in "${skipped_mutants[@]}"; do
    echo "SKIP  $skipped_m mutant (requires JVM/Maven lease contract)"
  done
  echo "lsp-workspace-contract: OK (native pure-Dawn subset: 11 cases, ${#q_name[@]} mutants; 9 JVM/Maven-lease cases and ${#skipped_mutants[@]} mutants skipped)"
else
  echo "lsp-workspace-contract: OK"
fi
