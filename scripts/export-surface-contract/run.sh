#!/usr/bin/env bash
# SEM-07 public API surface contract (docs/public-surface-design.md).
#
# Two halves. The first checks what the validator accepts and rejects, message
# by message. The second builds one mutant compiler per rule, each of which
# must *compile and run* before its assertion counts -- "the mutant did not
# build" proves nothing about the rule (design §十二).
#
#   ./scripts/export-surface-contract/run.sh              # everything
#   ./scripts/export-surface-contract/run.sh --dawnc <native dawnc>
#   ./scripts/export-surface-contract/run.sh --shard 1/2  # fixtures + half
#   ./scripts/export-surface-contract/run.sh --self-test  # the harness itself
#
# Sharding exists because a mutant costs one whole compiler build. The shard
# split is a CI wall-clock decision and nothing else: every shard runs the
# fixture contract, and the mutants are divided round-robin.
#
# --self-test is one negative control over this file rather than over the
# compiler, and it needs no compiler of its own: see self_test below.
set -euo pipefail

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
cc_bin="${CC:-cc}"
default_dawn="$root/bin/dawn"
here="$root/scripts/export-surface-contract"
cases="$here/cases"
work=$(mktemp -d "${TMPDIR:-/tmp}/export-surface-contract.XXXXXX")
task_tmp="$work"
java_cmd=java
head_jar=
jobs=1
head_jvm_opts=(-XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -Dsun.zip.disableMemoryMapping=true)
mutant_jvm_opts=(-XX:-UsePerfData -Xss512m -Xmx1536m -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -Dsun.zip.disableMemoryMapping=true)
# `mutant_diverges` deliberately triggers infinite recursion in the checker;
# omit `-Xss512m` there so StackOverflowError trips promptly instead of burning
# a 512 MB thread stack.
mutant_diverge_jvm_opts=(-XX:-UsePerfData -Xmx1536m -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -Dsun.zip.disableMemoryMapping=true)

terminate_pgid() {
  local pgid=$1
  kill -TERM -- "-$pgid" 2>/dev/null || true
  kill -KILL -- "-$pgid" 2>/dev/null || true
}

cleanup() {
  local p pgid
  if [ -d "$work/active-pgids" ]; then
    for p in "$work/active-pgids"/*; do
      [ -f "$p" ] || continue
      pgid=$(basename "$p")
      terminate_pgid "$pgid"
      rm -f "$p"
    done
  fi
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

shard_i=1
shard_n=1
only=
self_test_only=
dawnc="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --shard)
      [ "$#" -ge 2 ] || { echo "usage: run.sh [--shard I/N] [--only M] [--self-test] [--dawnc PATH]" >&2; exit 2; }
      shard_i=${2%%/*}; shard_n=${2##*/}
      shift 2
      ;;
    --only)
      [ "$#" -ge 2 ] || { echo "usage: run.sh [--shard I/N] [--only M] [--self-test] [--dawnc PATH]" >&2; exit 2; }
      only=$2
      shift 2
      ;;
    --self-test)
      self_test_only=yes
      shift
      ;;
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--shard I/N] [--only M] [--self-test] [--dawnc PATH]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--shard I/N] [--only M] [--self-test] [--dawnc PATH]" >&2; exit 2; }
      shift
      ;;
    *)
      echo "usage: run.sh [--shard I/N] [--only M] [--self-test] [--dawnc PATH]" >&2
      exit 2
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
  dawn="$dawnc"
else
  dawn=${DAWN_BIN:-"$default_dawn"}
fi

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

detect_jobs() {
  if [ -n "${DAWN_EXPORT_SURFACE_JOBS:-}" ]; then
    case "$DAWN_EXPORT_SURFACE_JOBS" in
      ''|*[!0-9]*|0) fail "DAWN_EXPORT_SURFACE_JOBS must be a positive integer: $DAWN_EXPORT_SURFACE_JOBS" ;;
    esac
    jobs=$DAWN_EXPORT_SURFACE_JOBS
    return 0
  fi
  jobs=$(python3 -c 'import os
c = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
print(max(1, min(c, 4)))')
}

warm_compiler() {
  if [ -n "$dawnc" ]; then
    "$dawnc" --version > /dev/null
    if [ -z "${DAWN_STD:-}" ] && [ -d "$root/std" ]; then
      export DAWN_STD="$root/std"
    fi
    "$cc_bin" -std=c11 -Wno-parentheses-equality -O0 -fwrapv -fexceptions \
      -fno-strict-aliasing -ffp-contract=off -pthread -I "$root/runtime/c" \
      -c -o "$work/dawn_rt_o0.o" "$root/runtime/c/dawn_rt.c"
  elif [ -z "${DAWN_BIN:-}" ]; then
    "$dawn" --version > /dev/null
    local resolved
    resolved=$(DAWN_LAUNCHER_PRINT_JAVA=1 "$dawn" | tail -n 1)
    [ -n "$resolved" ] || fail "could not resolve launcher java"
    java_cmd=$resolved
    head_jar="$root/build/dawn-selfhost.jar"
    if [ -z "${DAWN_STD:-}" ] && [ -d "$root/std" ]; then
      export DAWN_STD="$root/std"
    fi
  else
    run_dawn "$dawn" --version > /dev/null
  fi
}

run_dawn() {
  local compiler=$1
  shift
  local jtmp="$task_tmp/jtmp"
  mkdir -p "$jtmp"
  case "$compiler" in
    *.jar) "$java_cmd" "${mutant_jvm_opts[@]}" "-Djava.io.tmpdir=$jtmp" -jar "$compiler" "$@" ;;
    *)
      if [ -n "$head_jar" ] && [ "$compiler" = "$default_dawn" ]; then
        "$java_cmd" "${head_jvm_opts[@]}" "-Djava.io.tmpdir=$jtmp" -jar "$head_jar" "$@"
      else
        "$compiler" "$@"
      fi
      ;;
  esac
}

# Run `$fn "$item"` across up to `$jobs` concurrent process-group-isolated
# workers with per-task temp directories, fail-closed process-group termination
# on first error (leaving zero orphan Java grandchildren), and deterministic
# stdout ordering matching the input item order.
run_parallel_tasks() {
  local fn=$1 out_dir=$2
  shift 2
  local items=("$@")
  local total=${#items[@]}
  [ "$total" -gt 0 ] || return 0
  mkdir -p "$out_dir" "$work/active-pgids"
  if [ "$jobs" -le 1 ] || [ "$total" -le 1 ]; then
    local idx
    for ((idx = 0; idx < total; idx++)); do
      task_tmp="$out_dir/tmp-$idx"
      mkdir -p "$task_tmp/tmp"
      TMPDIR="$task_tmp/tmp" "$fn" "${items[$idx]}"
      rm -rf "$task_tmp"
    done
    task_tmp="$work"
    return 0
  fi
  local -a pids=()
  local -a pid_idx=()
  local next=0 running=0 idx rc done_pid finished_i k p
  while [ "$next" -lt "$total" ] || [ "$running" -gt 0 ]; do
    while [ "$running" -lt "$jobs" ] && [ "$next" -lt "$total" ]; do
      idx=$next
      next=$((next + 1))
      set -m
      (
        trap - EXIT INT TERM
        set +m
        task_tmp="$out_dir/tmp-$idx"
        mkdir -p "$task_tmp/tmp"
        export TMPDIR="$task_tmp/tmp"
        "$fn" "${items[$idx]}"
        rm -rf "$task_tmp"
      ) >"$out_dir/$idx.out" 2>"$out_dir/$idx.err" &
      p=$!
      set +m
      : > "$work/active-pgids/$p"
      pids+=("$p")
      pid_idx+=("$idx")
      running=$((running + 1))
    done
    done_pid=""
    rc=0
    wait -n -p done_pid "${pids[@]}" || rc=$?
    rm -f "$work/active-pgids/$done_pid"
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
          terminate_pgid "$p"
          rm -f "$work/active-pgids/$p"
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

# every `D` line of a single-file check, tab-separated
diags_of() {
  local compiler=$1 source=$2 out
  out=$(mktemp "$task_tmp/diags.XXXXXX")
  run_dawn "$compiler" __check "$source" > "$out" 2>&1 || true
  # A compiler that cannot load the bundled std prints one `error:` line and
  # no diagnostics at all. Left silent, that reads as "accepted" to
  # mutant_adds and as "red" to mutant_drops, both wrongly; so the error
  # lines come through when there is nothing else, and the two assertions
  # refuse them by name below.
  grep '^D' "$out" || grep '^error:' "$out" || true
  rm -f "$out"
}

refuse_std_break() {
  local mutation=$1 name=$2 got=$3
  case "$got" in
    *"does not load"*)
      echo "$got" >&2
      fail "$mutation: the bundled std does not load under this mutant, so $name never ran; that channel is mutant_breaks_std's" ;;
  esac
}

# ---- one mutant compiler -------------------------------------------------
#
# Up here rather than beside its callers because the self-test below is the
# only caller that must run before the fixture contract does.

build_mutant() {
  # Bind `mutation` in its own `local` statement before expanding `$work/$mutation`:
  # Bash expands all arguments of a single `local` command before assigning any of
  # them, so `local mutation=$1 dir="$work/$mutation"` reads any outer `mutation`
  # value instead of `$1` and collapses every parallel worker into one directory.
  local mutation=$1
  local dir="$work/$mutation"
  mkdir -p "$dir"
  cp -R "$root/selfhost" "$dir/selfhost"
  rm -rf "$dir/selfhost/build" "$dir/selfhost/.dawn"
  ln -s "$root/packages" "$dir/packages"
  ln -s "$root/compiler-plan" "$dir/compiler-plan"
  # mutate.py's exit status, before anything is built. An anchor that has
  # drifted under a multi-edit mutation leaves the tree carrying half of it
  # (`surface-after-bodies` writes one edit here and one in the backfill
  # table), and a build of that tree answers a question nobody asked: the
  # contract still goes red, for a reason the mutant does not document.
  # Unchecked, that was silent, because this function runs inside a command
  # substitution and errexit does not reach into one.
  if ! python3 "$here/mutate.py" "$mutation" "$dir" > "$dir/mutate.out" 2>&1; then
    cat "$dir/mutate.out" >&2
    fail "$mutation: mutate.py did not apply the mutation, so no mutant was built"
  fi
  if [ -n "$dawnc" ]; then
    local c_dir="$dir/units"
    rm -rf "$c_dir"
    python3 - "$dir/selfhost/dawn.toml" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
out = []
skipping = False
for line in p.read_text(encoding="utf-8").splitlines(True):
    s = line.strip()
    if s.startswith("["):
        skipping = (s == "[java-deps]")
    if not skipping:
        out.append(line)
p.write_text("".join(out), encoding="utf-8")
PY
    if ! "$dawnc" emitc "$dir/selfhost/src/nmain.dawn" --split "$c_dir" --std "$root/std" \
        > "$dir/build.out" 2>&1; then
      cat "$dir/build.out" >&2
      fail "$mutation mutant did not emit C"
    fi
    if ! python3 - "$c_dir" "$root/runtime/c" "$work/dawn_rt_o0.o" "$dir/dawnc" \
        >> "$dir/build.out" 2>&1 <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile

units_dir = Path(sys.argv[1])
rt_dir = Path(sys.argv[2])
rt_obj = sys.argv[3]
out_bin = sys.argv[4]
cc = os.environ.get("CC") or "cc"

srcs = sorted(units_dir.glob("tu*.c"))
if not srcs:
    srcs = [units_dir / "main.c"]

flags = [
    "-std=c11", "-Wno-parentheses-equality", "-O0", "-fwrapv", "-fexceptions",
    "-fno-strict-aliasing", "-ffp-contract=off", "-pthread",
    "-I", str(units_dir), "-I", str(rt_dir),
]

with tempfile.TemporaryDirectory(prefix="dawn-export-cc-") as objdir:
    objs = []
    for idx, src in enumerate(srcs):
        obj = os.path.join(objdir, f"{idx:03d}.o")
        rc = subprocess.run([cc] + flags + ["-c", str(src), "-o", obj]).returncode
        if rc != 0:
            sys.exit(rc)
        objs.append(obj)
    objs.append(rt_obj)
    link = subprocess.run([cc] + flags + ["-o", out_bin] + objs + ["-lm"])
    sys.exit(link.returncode)
PY
    then
      cat "$dir/build.out" >&2
      fail "$mutation mutant did not compile"
    fi
    rm -rf "$c_dir"
    if ! "$dir/dawnc" --version > "$dir/version.out" 2>&1; then
      cat "$dir/version.out" >&2
      fail "$mutation mutant compiled but could not run"
    fi
    printf '%s\n' "$dir/dawnc"
    return
  fi
  local tmp_jar="$dir/compiler.tmp.jar"
  local jtmp="$task_tmp/jtmp"
  mkdir -p "$jtmp"
  rm -f "$tmp_jar"
  # `build/dawn-selfhost.jar` already vendors ASM and the Coursier interface
  # (bin/dawn builds with --vendor and emits no build/lib directory). Setting
  # DAWN_SELFHOST_CP="" skips `maybe_with_deps` so parallel mutant builds never
  # contend on Coursier or re-exec a second JVM per worker, and vendoring both
  # packages directly keeps every mutant JAR self-contained with zero lib/ copy.
  if ! DAWN_SELFHOST_CP="" \
       run_dawn "$dawn" build "$dir/selfhost" -o "$tmp_jar" --std "$root/std" \
       --vendor org/objectweb/asm --vendor coursierapi > "$dir/build.out" 2>&1; then
    cat "$dir/build.out" >&2
    fail "$mutation mutant did not compile"
  fi
  if ! python3 -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    names = set(zf.namelist())
for req in ("META-INF/MANIFEST.MF", "main.class", "driver/analyze.class"):
    if req not in names:
        raise SystemExit(f"missing {req} in {sys.argv[1]}")
' "$tmp_jar" > "$dir/zipcheck.out" 2>&1; then
    ls -la "$tmp_jar" >&2 2>/dev/null || true
    cat "$dir/build.out" >&2
    cat "$dir/zipcheck.out" >&2
    fail "$mutation mutant jar is incomplete"
  fi
  if ! "$java_cmd" "${mutant_jvm_opts[@]}" "-Djava.io.tmpdir=$jtmp" -jar "$tmp_jar" --version > "$dir/version.out" 2>&1; then
    cat "$dir/version.out" >&2
    fail "$mutation mutant compiled but could not run"
  fi
  mv -f "$tmp_jar" "$dir/compiler.jar"
  printf '%s\n' "$dir/compiler.jar"
}

# ---- self-test -----------------------------------------------------------
#
# The negative control for the check above. It takes the anchor of a real
# mutation out of a copy of the tree, points build_mutant at the copy, and
# requires the harness to stop with mutate.py's own words and without starting
# a build. Removing the status check turns this red the way it has to be
# turned red: the drifted tree gets built instead.
#
# The compiler here is a stub that records being run, so "before any build" is
# asserted and not assumed. Nothing real is compiled and nothing outside $work
# is touched, which is why this costs a copy of selfhost and no more.

self_test() {
  local mutation=surface-after-bodies
  local scratch="$work/self-test" out="$work/self-test.out"
  mkdir -p "$scratch"
  cp -R "$root/selfhost" "$scratch/selfhost"

  python3 - "$here" "$scratch" "$mutation" <<'EOF'
import importlib.util
import sys
from pathlib import Path

here, scratch, mutation = sys.argv[1], Path(sys.argv[2]), sys.argv[3]
spec = importlib.util.spec_from_file_location("mutate", here + "/mutate.py")
mutate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mutate)
# The backfill edit, which is the one that lands second: the tree is already
# half mutated by the time its anchor is looked for.
rel, old, _new = mutate.EXTRA_EDITS[mutation]
path = scratch / rel
text = path.read_text()
if text.count(old) != 1:
    raise SystemExit(f"self-test: {mutation}'s backfill anchor is already drifted")
path.write_text(text.replace(old, "", 1))
EOF

  printf '#!/bin/sh\ntouch %s\nexit 1\n' "$scratch/a-build-was-started" > "$scratch/stub-compiler"
  chmod +x "$scratch/stub-compiler"

  # build_mutant reads $root and $dawn, so the scratch tree and the stub are
  # handed to it exactly the way a real run hands it the real ones. This mode
  # is terminal, so they are not put back. The call is wrapped in a subshell
  # because `fail` exits, and a control over what `fail` reports has to
  # survive it being reached.
  root=$scratch
  dawn=$scratch/stub-compiler
  if ( build_mutant "$mutation" ) > "$out" 2>&1; then
    cat "$out" >&2
    fail "self-test: a drifted anchor produced a mutant"
  fi
  if ! grep -Fq 'mutation anchor drifted' "$out"; then
    cat "$out" >&2
    fail "self-test: the harness stopped, but not for the drift it was given"
  fi
  if [ -e "$scratch/a-build-was-started" ]; then
    cat "$out" >&2
    fail "self-test: the half-mutated tree was built before the drift was noticed"
  fi
  echo "PASS  a drifted mutation anchor stops the harness before any build"

  # Negative control 2: when one parallel worker fails, every sibling worker's
  # entire process group (including grandchildren spawned inside nested
  # subshells) is terminated immediately with zero orphan processes left behind.
  local pg_dir="$work/self-test-pg"
  mkdir -p "$pg_dir"
  local gc_pid_file="$pg_dir/grandchild.pid"
  _self_test_pg_worker() {
    case "$1" in
      sleeper)
        (
          sleep 60 &
          printf '%s\n' "$!" > "$gc_pid_file"
          wait
        ) ;;
      failer)
        local _i=0
        while [ ! -s "$gc_pid_file" ] && [ "$_i" -lt 100 ]; do
          sleep 0.02
          _i=$((_i + 1))
        done
        fail "deliberate worker failure" ;;
    esac
  }
  local old_jobs=$jobs
  jobs=2
  if ( run_parallel_tasks _self_test_pg_worker "$pg_dir/out" sleeper failer ) > "$pg_dir/run.out" 2>&1; then
    jobs=$old_jobs
    fail "self-test: parallel fail-fast did not exit non-zero"
  fi
  jobs=$old_jobs
  [ -s "$gc_pid_file" ] || fail "self-test: grandchild sleeper did not start"
  local gc_pid
  gc_pid=$(cat "$gc_pid_file")
  if kill -0 "$gc_pid" 2>/dev/null; then
    kill -KILL "$gc_pid" 2>/dev/null || true
    fail "self-test: orphan grandchild pid $gc_pid survived parallel worker failure"
  fi
  echo "PASS  parallel worker failure reaps sibling process groups with zero orphans"
  # Negative control 3: a stale global `mutation` variable must never hijack
  # `build_mutant`'s work directory (Bash expands all arguments of a single
  # `local` statement before binding any of them).
  rm -rf "$work/$mutation" "$work/stale-global-dir"
  if (
    mutation=stale-global-dir
    build_mutant "surface-after-bodies"
  ) > "$out" 2>&1; then
    cat "$out" >&2
    fail "self-test: drifted mutant built under stale global mutation guard"
  fi
  if [ -e "$work/stale-global-dir" ]; then
    fail "self-test: build_mutant wrote into stale global directory instead of its argument"
  fi
  if [ ! -d "$work/surface-after-bodies" ]; then
    fail "self-test: build_mutant did not create its own per-mutant directory"
  fi
  rm -rf "$work/surface-after-bodies"
  echo "PASS  build_mutant isolates per-mutant directories despite a stale global mutation variable"
}

if [ -n "$self_test_only" ]; then
  self_test
  echo "OK: 3 negative controls over the harness itself"
  exit 0
fi

# ---- assertions on the real compiler -------------------------------------

expect_clean() {
  local name=$1 got
  got=$(diags_of "$dawn" "$cases/$name.dawn")
  [ -z "$got" ] || {
    echo "$got" >&2
    fail "$name: an accepted surface was rejected"
  }
}

expect_diags() {
  local name=$1 count=$2
  shift 2
  local got n
  got=$(diags_of "$dawn" "$cases/$name.dawn")
  n=$(printf '%s' "$got" | grep -c '^D' || true)
  [ "$n" -eq "$count" ] || {
    echo "$got" >&2
    fail "$name: expected $count diagnostic(s), got $n"
  }
  local message
  for message in "$@"; do
    grep -Fq "$message" <<<"$got" || {
      echo "$got" >&2
      fail "$name: missing expected diagnostic: $message"
    }
  done
}

# The `impls` array of the one module `dawn doc` is pointed at, one entry per
# line. Read out of the JSON rather than grepped for, so "the array is empty"
# and "the key is gone" cannot look alike.
doc_impls() {
  local compiler=$1 source=$2 out
  out=$(mktemp "$task_tmp/doc.XXXXXX")
  run_dawn "$compiler" doc "$source" > "$out" 2>&1 || {
    cat "$out" >&2
    fail "doc $source did not run"
  }
  python3 -c 'import json,sys
d = json.load(open(sys.argv[1]))
mods = d["modules"]
assert len(mods) == 1, mods
print("\n".join(mods[0]["impls"]))' "$out"
  rm -f "$out"
}

expect_doc_impls() {
  local name=$1 want=$2 got
  got=$(doc_impls "${3:-$dawn}" "$cases/$name.dawn")
  [ "$got" = "$want" ] || {
    fail "$name: doc published [$got], wanted [$want]"
  }
}

expect_project_ok() {
  local out
  out=$(mktemp "$task_tmp/proj.XXXXXX")
  run_dawn "$dawn" check "$here/$1" > "$out" 2>&1 || {
    cat "$out" >&2
    fail "$1: an accepted project was rejected"
  }
  rm -f "$out"
}

expect_project_fails() {
  local name=$1 message=$2 out
  out=$(mktemp "$task_tmp/proj.XXXXXX")
  if run_dawn "$dawn" check "$here/$name" > "$out" 2>&1; then
    fail "$name: a rejected project was accepted"
  fi
  grep -Fq "$message" "$out" || {
    cat "$out" >&2
    fail "$name: missing expected diagnostic: $message"
  }
  rm -f "$out"
}

# ---- the bundled standard library, for the StdOnly audience --------------
#
# `StdOnly` is not reachable from a fixture: only `std/hamt` and `std/pvec` are
# internal-std modules, and a module's identity comes from where it is loaded.
# So the two Array cases mutate a copy of the real std instead: one adds a
# world-facing `pub` root that names `Array` (must be refused), the other adds
# an internal-std one (must be accepted, and its element still checked).

std_copy() {
  local dir="$work/std.$1"
  rm -rf "$dir"
  cp -R "$root/std" "$dir"
  printf '%s\n' "$dir"
}

check_with_std() {
  local stddir=$1 compiler=${2:-$dawn} out
  out=$(mktemp "$task_tmp/std-check.XXXXXX")
  run_dawn "$compiler" check --std "$stddir" "$cases/accepted.dawn" > "$out" 2>&1 && {
    rm -f "$out"
    printf '%s\n' ok
    return 0
  }
  cat "$out"
  rm -f "$out"
}

expect_std_refuses() {
  local stddir=$1 message=$2 got
  got=$(check_with_std "$stddir")
  grep -Fq "$message" <<<"$got" || {
    printf '%s\n' "$got" >&2
    fail "the bundled std was accepted, or refused for another reason: $message"
  }
}

expect_std_ok() {
  local stddir=$1 got
  got=$(check_with_std "$stddir")
  [ "$got" = ok ] || {
    printf '%s\n' "$got" >&2
    fail "the bundled std no longer loads"
  }
}

world_std=$(std_copy world)
cat >> "$world_std/bytes.dawn" <<'EOF'

pub fn surface_contract_world_array(a: Array[Int]) -> Int = array_len(a)
EOF

# std/hamt and std/pvec declare with `pub(pkg)`, so the real std no longer
# has a `pub` root in either; this copy puts one back. It names `Array` and
# nothing private, so it must be accepted: a `pub` in an internal-std module
# still stops at `StdOnly`, and that is the only thing that keeps it legal.
internal_pub_std=$(std_copy internal-pub)
cat >> "$internal_pub_std/pvec.dawn" <<'EOF'

pub fn surface_contract_internal_pub_array(a: Array[Int]) -> Int = array_len(a)
EOF

internal_std=$(std_copy internal)
cat >> "$internal_std/pvec.dawn" <<'EOF'

type SurfaceContractSecret = | SurfaceContractSecret

pub fn surface_contract_internal_array(a: Array[SurfaceContractSecret]) -> Int = array_len(a)
EOF

# ---- the fixture contract ------------------------------------------------

detect_jobs
warm_compiler

# Every name `dawn doc` publishes for one module, sorted, one per line.
doc_names() {
  local compiler=$1 source=$2 out
  out=$(mktemp "$task_tmp/docn.XXXXXX")
  run_dawn "$compiler" doc "$source" > "$out" 2>&1 || {
    cat "$out" >&2
    fail "doc $source did not run"
  }
  python3 -c 'import json,sys
d = json.load(open(sys.argv[1]))
m = d["modules"][0]
names = [x["name"] for k in ("fns", "types", "consts", "traits", "effects") for x in m[k]]
print("\n".join(sorted(names + ["impl " + i for i in m["impls"]])))' "$out"
  rm -f "$out"
}

doc_pkg_want='Ask
Col
MAX
Measure
Open
api
impl Measure[Open]'

# All 43 independent fixture assertions, dispatched across the bounded worker
# pool while preserving every single positive and negative check verbatim.
run_fixture_case() {
  local first got
  case "$1" in
    1) expect_clean accepted ;;
    2) expect_clean accept_private_impl ;;
    3) expect_clean accept_recursive_adt ;;
    4) expect_diags reject_alias 1 'public alias `Published` exposes private type `Secret`' ;;
    5) expect_diags reject_private_opaque 1 \
         'public function `hidden_id` exposes private type `HiddenId`' ;;
    6) expect_diags reject_opaque_arg 1 'public function `leak` exposes private type `Secret`' ;;
    7) expect_diags reject_adt_arg 1 'public function `leak` exposes private type `Secret`' ;;
    8) expect_diags reject_adt_field 1 'public type `Packet` exposes private type `Secret`' ;;
    9) expect_diags reject_const 1 'public constant `LEAK` exposes private type `Secret`' ;;
    10) expect_diags reject_trait_constraint 1 \
          'public function `keep` exposes private trait `Hidden`' ;;
    11) expect_diags reject_trait_method 1 \
          'public trait `Reveals` method `reveal` exposes private type `Secret`' ;;
    12) expect_diags reject_effect_op 1 \
          'public effect `Reveals` operation `reveal` exposes private type `Secret`' ;;
    13) expect_diags reject_private_effect 1 \
          'public function `raise_hidden` exposes private effect `Hidden`' ;;
    14) expect_diags reject_assoc_binding 1 \
          'observable impl `HasItem[PublicBox[T]]` exposes private type `Secret`' ;;
    15) expect_diags reject_impl_constraint 1 \
          'observable impl `HasItem[Holder[T]]` exposes private trait `Hidden`' ;;
    16) expect_diags reject_assoc_trait 2 \
          'function `project` return type projection `Item` trait -> private trait `Hidden`' ;;
    17) expect_diags reject_list_element 1 'function `leak` return type list element' ;;
    18) expect_diags reject_map_key 1 'function `leak` parameter `m` map key' ;;
    19) expect_diags reject_map_value 1 'function `leak` parameter `m` map value' ;;
    20) expect_diags reject_set_element 1 'function `leak` parameter `s` set element' ;;
    21) expect_diags reject_tuple_element 1 'function `leak` return type tuple element #2' ;;
    22) expect_diags reject_fn_param 1 'function `leak` parameter `f` function parameter #1' ;;
    23) expect_diags reject_fn_return 1 'function `leak` parameter `f` function return type' ;;
    24) expect_diags unused_export 1 'public function `never_used` exposes private type `Secret`' ;;
    25)
      # design §八: every occurrence, not just the first, and each on its own token
      expect_diags reject_two_occurrences 2 \
        'function `leak` parameter `a` -> private type `Secret`' \
        'function `leak` parameter `b` list element -> private type `Secret`' ;;
    26)
      # design §六: `main`'s empty label set is main check's rule, and SEM-07 does
      # not report a second diagnostic about the same public effect
      expect_diags main_effect 1 'main cannot declare the effect `Ask`' ;;
    27)
      # design §三: the surface diagnostic precedes an unrelated body diagnostic
      first=$(diags_of "$dawn" "$cases/order_before_body.dawn" | sed -n 1p)
      case "$first" in
        *'public function `leak` exposes private type `Secret`'*) ;;
        *) echo "$first" >&2; fail "the surface diagnostic no longer comes first" ;;
      esac ;;
    28)
      # design §7.2: `dawn doc` publishes the impls a reader of this API can name.
      # The fixture registers three and publishes one, so "no filter" (three) and
      # "filter everything" (none) are both failures, and the schema is untouched.
      expect_doc_impls doc_impls 'Rank[Card]' ;;
    29) expect_project_ok consumer ;;
    30) expect_project_fails consumer_leak 'public function `imported_leak` exposes private type `Secret`' ;;
    31) expect_project_fails unused_export_project \
          'public function `never_imported` exposes private type `Secret`' ;;
    32) expect_project_fails phantom_distinct \
          'declares return type Phantom[String] but its body is Phantom[Int]' ;;
    33)
      # ---- pub(pkg) (docs/package-visibility-design.md) -------------------------
      #
      # The Package audience: a pub(pkg) root answers to its package, a pub root may
      # not name a pub(pkg) identity, and `dawn doc` publishes pub alone. The
      # boundary itself is a project with a [deps] package, because a package is
      # where a module was loaded from and a single file is always the root package.
      expect_clean pkg_accepted ;;
    34) expect_diags pkg_reject_public_leak 1 \
          'public function `leak` exposes package-private type `Seam`' ;;
    35) expect_diags pkg_reject_private_leak 1 \
          'package-private function `bad` exposes private type `Secret`' ;;
    36) expect_diags pkg_reject_impl_assoc 1 \
          'observable impl `HasItem[Open]` exposes private type `Secret`' ;;
    37) expect_project_ok pkg_foreign/lib ;;
    38) expect_project_fails pkg_foreign '`seam` is package-private to package `surface_lib`' ;;
    39)
      got=$(doc_names "$dawn" "$cases/doc_pkg.dawn")
      [ "$got" = "$doc_pkg_want" ] || {
        printf '%s\n' "$got" >&2
        fail "doc_pkg: dawn doc published a pub(pkg) item, or lost a pub one"
      } ;;
    40) expect_std_ok "$root/std" ;;
    41) expect_std_ok "$internal_pub_std" ;;
    42) expect_std_refuses "$world_std" \
          'public function `surface_contract_world_array` exposes standard-library-internal type `Array`' ;;
    43) expect_std_refuses "$internal_std" \
          'exposes private type `SurfaceContractSecret`' ;;
    *) fail "unknown fixture case $1" ;;
  esac
}

fixture_ids=(
  1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22
  23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43
)
run_parallel_tasks run_fixture_case "$work/fixtures" "${fixture_ids[@]}"

echo "PASS  public surfaces name only what their audience can name"

# ---- mutants -------------------------------------------------------------

# The mutant must lose exactly the named diagnostic and keep everything else
# it had: a mutant that stops checking altogether is not evidence about a rule.
mutant_drops() {
  local mutation=$1 name=$2 message=$3 mutant got
  mutant=$(build_mutant "$mutation")
  got=$(diags_of "$mutant" "$cases/$name.dawn")
  refuse_std_break "$mutation" "$name" "$got"
  if grep -Fq "$message" <<<"$got"; then
    echo "$got" >&2
    fail "$mutation: $name still reports its owning diagnostic"
  fi
  echo "PASS  $mutation compiles, then turns $name red"
}

mutant_adds() {
  local mutation=$1 name=$2 message=$3 mutant got
  mutant=$(build_mutant "$mutation")
  got=$(diags_of "$mutant" "$cases/$name.dawn")
  refuse_std_break "$mutation" "$name" "$got"
  grep -Fq "$message" <<<"$got" || {
    echo "$got" >&2
    fail "$mutation: $name was still accepted"
  }
  echo "PASS  $mutation compiles, then turns $name red"
}

mutant_std_accepts() {
  local mutation=$1 stddir=$2 mutant got
  mutant=$(build_mutant "$mutation")
  got=$(check_with_std "$stddir" "$mutant")
  [ "$got" = ok ] || {
    printf '%s\n' "$got" >&2
    fail "$mutation: the std case is still refused"
  }
  echo "PASS  $mutation compiles, then turns the std audience case red"
}

mutant_std_refuses() {
  local mutation=$1 stddir=$2 message=$3 mutant got
  mutant=$(build_mutant "$mutation")
  got=$(check_with_std "$stddir" "$mutant")
  grep -Fq "$message" <<<"$got" || {
    printf '%s\n' "$got" >&2
    fail "$mutation: the std case was still accepted"
  }
  echo "PASS  $mutation compiles, then turns the std audience case red"
}

# A recursive public ADT is checked once, where it is its own root. A walker
# that also descended into fields at every *reference* does not terminate on
# `type Tree = | Node(left: Tree)` -- so the owning assertion is that the
# mutant cannot check the case at all, not that it says something different.
mutant_breaks_std() {
  local mutation=$1 message=$2 mutant out
  mutant=$(build_mutant "$mutation")
  out=$(mktemp "$task_tmp/breaks.XXXXXX")
  local jtmp="$task_tmp/jtmp"
  mkdir -p "$jtmp"
  if [ -n "$dawnc" ]; then
    if "$mutant" __check "$cases/accepted.dawn" > "$out" 2>&1; then
      cat "$out" >&2
      fail "$mutation: the bundled std still loads"
    fi
  elif "$java_cmd" "${mutant_jvm_opts[@]}" "-Djava.io.tmpdir=$jtmp" -jar "$mutant" __check "$cases/accepted.dawn" > "$out" 2>&1; then
    cat "$out" >&2
    fail "$mutation: the bundled std still loads"
  fi
  grep -Fq "$message" "$out" || {
    cat "$out" >&2
    fail "$mutation: std broke for another reason"
  }
  rm -f "$out"
  echo "PASS  $mutation compiles, then makes the bundled std unloadable"
}

mutant_diverges() {
  local mutation=$1 name=$2 mutant out
  mutant=$(build_mutant "$mutation")
  out=$(mktemp "$task_tmp/diverge.XXXXXX")
  local jtmp="$task_tmp/jtmp"
  mkdir -p "$jtmp"
  if [ -n "$dawnc" ]; then
    if ( ulimit -s 8192 2>/dev/null || true; exec timeout 120 "$mutant" __check "$cases/$name.dawn" ) > "$out" 2>&1; then
      cat "$out" >&2
      fail "$mutation: the recursive type still checks once"
    fi
  elif timeout 120 "$java_cmd" "${mutant_diverge_jvm_opts[@]}" "-Djava.io.tmpdir=$jtmp" -jar "$mutant" __check "$cases/$name.dawn" > "$out" 2>&1; then
    cat "$out" >&2
    fail "$mutation: the recursive type still checks once"
  fi
  rm -f "$out"
  echo "PASS  $mutation compiles, then turns $name red"
}

# design §7.2: the doc filter. The mutant is the consumer reading the whole
# impl table again, which is what `dawn doc` did before this rule existed.
mutant_doc_publishes() {
  local mutation=$1 want=$2 mutant got
  mutant=$(build_mutant "$mutation")
  got=$(doc_impls "$mutant" "$cases/doc_impls.dawn")
  [ "$got" = "$want" ] || {
    fail "$mutation: doc published [$got], wanted the unfiltered [$want]"
  }
  echo "PASS  $mutation compiles, then turns the doc filter red"
}

# design §7.1: the other consumer. `lsp-use-completion.py` computes what a
# `use` line should answer from the tree, including which std modules the
# checker will let this document name; the mutant offers the two it will not.
mutant_lsp_offers_internal_std() {
  local mutation=$1 mutant out
  mutant=$(build_mutant "$mutation")
  out=$(mktemp "$task_tmp/lsp-use.XXXXXX")
  local jtmp="$task_tmp/jtmp"
  mkdir -p "$jtmp"
  if [ -n "$dawnc" ]; then
    # Native `dawnc lsp` refuses selfhost/dawn.toml because it declares
    # [java-deps]; probe the exact same `use std/` completion surface against a
    # minimal pure-Dawn project with no [java-deps]. First verify the unmutated
    # native server offers normal std modules and hides internal-std modules
    # (`hamt`, `pvec`), then verify the mutant leaks them.
    if ! python3 - "$dawnc" "$mutant" "$task_tmp" > "$out" 2>&1 <<'PY'
import json
import os
import subprocess
import sys

base_bin, mut_bin, tmp_dir = sys.argv[1], sys.argv[2], sys.argv[3]
proj = os.path.join(tmp_dir, "lsp-audience-proj")
src_dir = os.path.join(proj, "src")
os.makedirs(src_dir, exist_ok=True)
with open(os.path.join(proj, "dawn.toml"), "w", encoding="utf-8") as fh:
    fh.write('name = "lsp_audience_probe"\nversion = "0.1.0"\n')

def complete_use_std(server_bin):
    uri = "file://" + os.path.join(src_dir, "probe.dawn")
    def frame(obj):
        body = json.dumps(obj).encode("utf-8")
        return f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body
    payload = b"".join([
        frame({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"rootUri": "file://" + proj}}),
        frame({"jsonrpc": "2.0", "method": "initialized", "params": {}}),
        frame({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {
            "textDocument": {"uri": uri, "languageId": "dawn", "version": 1, "text": "use std/"}
        }}),
        frame({"jsonrpc": "2.0", "id": 2, "method": "textDocument/completion", "params": {
            "textDocument": {"uri": uri}, "position": {"line": 0, "character": len("use std/")}
        }}),
        frame({"jsonrpc": "2.0", "id": 3, "method": "shutdown", "params": None}),
        frame({"jsonrpc": "2.0", "method": "exit", "params": None}),
    ])
    proc = subprocess.run(
        [server_bin, "lsp"],
        input=payload,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=proj,
        timeout=120,
    )
    if proc.returncode != 0:
        raise SystemExit(f"{server_bin} lsp exited {proc.returncode}: {proc.stderr.decode(errors='replace')}")
    data = proc.stdout
    i = 0
    while i < len(data):
        j = data.find(b"\r\n\r\n", i)
        if j < 0:
            break
        clen = None
        for line in data[i:j].decode("ascii", errors="replace").split("\r\n"):
            if line.lower().startswith("content-length:"):
                clen = int(line.split(":", 1)[1].strip())
        if clen is None:
            break
        msg = json.loads(data[j + 4:j + 4 + clen].decode("utf-8"))
        if msg.get("id") == 2:
            res = msg.get("result")
            if not isinstance(res, list):
                raise SystemExit(f"unexpected completion result: {res!r}")
            return sorted(item["label"] for item in res)
        i = j + 4 + clen
    raise SystemExit(f"no completion response from {server_bin} lsp")

base_labels = complete_use_std(base_bin)
if "io" not in base_labels or "str" not in base_labels:
    raise SystemExit(f"baseline native lsp completion missing normal std modules: {base_labels}")
base_leaked = [name for name in ("hamt", "pvec") if name in base_labels]
if base_leaked:
    raise SystemExit(f"baseline native lsp completion leaked internal std modules: {base_leaked}")

mut_labels = complete_use_std(mut_bin)
if "io" not in mut_labels or "str" not in mut_labels:
    raise SystemExit(f"mutant native lsp completion broke normal std modules: {mut_labels}")
mut_leaked = [name for name in ("hamt", "pvec") if name in mut_labels]
if not mut_leaked:
    raise SystemExit(f"mutant still hid internal std modules: {mut_labels}")
print(f"leaked internal std modules: {mut_leaked}")
PY
    then
      cat "$out" >&2
      fail "$mutation: native completion audience probe failed"
    fi
    rm -f "$out"
    echo "PASS  $mutation compiles, then turns the completion audience red"
    return
  elif python3 "$root/scripts/lsp-use-completion.py" "$java_cmd" "${mutant_jvm_opts[@]}" "-Djava.io.tmpdir=$jtmp" -jar "$mutant" lsp > "$out" 2>&1; then
    cat "$out" >&2
    fail "$mutation: the completion list still answers to the audience"
  fi
  grep -F 'an internal-std module is not offered outside std' "$out" | grep '^FAIL' >/dev/null || {
    cat "$out" >&2
    fail "$mutation: the use-completion oracle broke for another reason"
  }
  rm -f "$out"
  echo "PASS  $mutation compiles, then turns the completion audience red"
}

# design §八: the surface diagnostic must be *first*, so this mutant is caught
# by the order and not by the presence of either diagnostic
mutant_reorders() {
  local mutation=$1 mutant first
  mutant=$(build_mutant "$mutation")
  first=$(diags_of "$mutant" "$cases/order_before_body.dawn" | sed -n 1p)
  case "$first" in
    *'public function `leak` exposes private type `Secret`'*)
      fail "$mutation: the surface diagnostic still comes first" ;;
  esac
  echo "PASS  $mutation compiles, then turns the ordering contract red"
}

# design §7.1: the *exporter* refuses its own surface. This mutant moves the
# check to the importer, so it necessarily also stops rejecting the
# single-module fixtures -- a program with no importer has no use site to check
# at, which is the whole point. What identifies it is the pair below: the
# unimported export is accepted while the imported one is still refused.
mutant_moves_to_importer() {
  local mutation=$1 mutant out
  mutant=$(build_mutant "$mutation")
  out=$(mktemp "$task_tmp/importer.XXXXXX")
  if ! run_dawn "$mutant" check "$here/unused_export_project" > "$out" 2>&1; then
    cat "$out" >&2
    fail "$mutation: the unimported export is still refused"
  fi
  if run_dawn "$mutant" check "$here/consumer_leak" > "$out" 2>&1; then
    cat "$out" >&2
    fail "$mutation: the imported leak is not refused either -- the pass is simply gone"
  fi
  rm -f "$out"
  echo "PASS  $mutation compiles, then turns the exporter contract red"
}

mutants=(
  "recurse-opaque-representation"
  "skip-opaque-args"
  "opaque-args-existential"
  "skip-adt-args"
  "recurse-adt-fields"
  "skip-alias-target"
  "skip-assoc-trait"
  "reject-all-effects"
  "pass-all-effects"
  "skip-impl-constraints"
  "skip-impl-assoc"
  "impl-always-observable"
  "doc-keeps-private-impls"
  "lsp-ignores-audience"
  "surface-after-bodies"
  "check-imports-not-exports"
  "skip-list-element"
  "skip-map-key"
  "skip-map-value"
  "skip-set-element"
  "skip-array-element"
  "skip-tuple-element"
  "skip-fn-param"
  "skip-fn-return"
  "array-is-world"
  "stdonly-collapses-to-world"
  "pkg-always-visible"
  "doc-publishes-pkg"
  "pkg-root-is-world"
  "package-covers-world"
)

run_mutant() {
  case "$1" in
    recurse-opaque-representation)
      # the witness is in the tree: std/bytes declares `pub opaque type Buf =
      # BufRep`, a public opaque over a private record (until 2026-10 it was
      # `Array[Int]`, a standard-library-internal type, and this named
      # `Array`). Walking the representation makes the bundled std itself
      # unloadable.
      grep -q '^pub opaque type Buf = BufRep$' "$root/std/bytes.dawn" \
        || fail "$1: the witness moved; std/bytes no longer declares Buf over BufRep, retarget this mutant"
      mutant_breaks_std "$1" 'public function `buf` exposes private type `BufRep`' ;;
    skip-opaque-args)
      mutant_drops "$1" reject_opaque_arg 'public function `leak`' ;;
    opaque-args-existential)
      local mutant out
      mutant=$(build_mutant "$1")
      out=$(mktemp "$task_tmp/phantom.XXXXXX")
      if ! run_dawn "$mutant" check "$here/phantom_distinct" > "$out" 2>&1; then
        cat "$out" >&2
        fail "$1: the phantom instances are still distinct"
      fi
      rm -f "$out"
      echo "PASS  $1 compiles, then turns phantom_distinct red" ;;
    skip-adt-args)
      mutant_drops "$1" reject_adt_arg 'public function `leak`' ;;
    recurse-adt-fields)
      mutant_diverges "$1" accept_recursive_adt ;;
    skip-alias-target)
      mutant_drops "$1" reject_alias 'public alias `Published`' ;;
    skip-assoc-trait)
      mutant_drops "$1" reject_assoc_trait 'projection `Item` trait' ;;
    reject-all-effects)
      # the witness is in the tree since std declared its first effect: the
      # named effects in std/io.dawn sit on public operations, on the
      # `with_*_real` signatures and on every `pub fn ... !Fs` / `!Exit` row
      # of io, so a pass that leaks every effect makes the bundled std itself
      # unloadable, before `accepted.dawn` and its `pub effect Ask` are ever
      # reached. The row named here is the one the checker reaches first in
      # source order, and it is named so that the std breaking for some other
      # reason cannot pass as this mutant. That used to be `is_dir`, the
      # first public file function; `io.exit` moved onto `Exit` and sits
      # above it, so it is the first row now
      grep -q '^pub ctl effect Exit' "$root/std/io.dawn" \
        || fail "$1: the witness moved; std/io.dawn no longer declares Exit, retarget this mutant"
      grep -q '^pub fn exit(.*!Exit' "$root/std/io.dawn" \
        || fail "$1: the witness moved; io.exit no longer carries !Exit, retarget this mutant"
      mutant_breaks_std "$1" 'public function `exit` exposes private effect `Exit`' ;;
    pass-all-effects)
      mutant_drops "$1" reject_private_effect 'exposes private effect `Hidden`' ;;
    skip-impl-constraints)
      mutant_drops "$1" reject_impl_constraint 'observable impl' ;;
    skip-impl-assoc)
      mutant_drops "$1" reject_assoc_binding 'observable impl' ;;
    impl-always-observable)
      mutant_adds "$1" accept_private_impl 'exposes private type `Secret`'
      # ...and the doc filter, which asks the same question of the same
      # predicate, stays green. That is the retarget being checked rather than
      # asserted: aimed at `impl_is_observable` itself this mutant would redden
      # mutant 15 as well, and then neither assertion would own its rule.
      if [ -n "$dawnc" ]; then
        expect_doc_impls doc_impls 'Rank[Card]' "$work/$1/dawnc"
      else
        expect_doc_impls doc_impls 'Rank[Card]' "$work/$1/compiler.jar"
      fi ;;
    doc-keeps-private-impls)
      mutant_doc_publishes "$1" 'Rank[Card]
Rank[Draft]
Sketch[Card]' ;;
    lsp-ignores-audience)
      mutant_lsp_offers_internal_std "$1" ;;
    surface-after-bodies)
      mutant_reorders "$1" ;;
    check-imports-not-exports)
      mutant_moves_to_importer "$1" ;;
    skip-list-element)
      mutant_drops "$1" reject_list_element 'list element' ;;
    skip-map-key)
      mutant_drops "$1" reject_map_key 'map key' ;;
    skip-map-value)
      mutant_drops "$1" reject_map_value 'map value' ;;
    skip-set-element)
      mutant_drops "$1" reject_set_element 'set element' ;;
    skip-array-element)
      mutant_std_accepts "$1" "$internal_std" ;;
    skip-tuple-element)
      mutant_drops "$1" reject_tuple_element 'tuple element' ;;
    skip-fn-param)
      mutant_drops "$1" reject_fn_param 'function parameter #1' ;;
    skip-fn-return)
      mutant_drops "$1" reject_fn_return 'function return type' ;;
    array-is-world)
      mutant_std_accepts "$1" "$world_std" ;;
    stdonly-collapses-to-world)
      mutant_std_refuses "$1" "$internal_pub_std" \
        'public function `surface_contract_internal_pub_array` exposes standard-library-internal type `Array`' ;;
    pkg-always-visible)
      # the boundary is gone: the dependent project is accepted, and the
      # checker corpus's cross-package case no longer matches its golden
      local mutant out corpus
      mutant=$(build_mutant "$1")
      out=$(mktemp "$task_tmp/pkgvis.XXXXXX")
      if ! run_dawn "$mutant" check "$here/pkg_foreign" > "$out" 2>&1; then
        cat "$out" >&2
        fail "$1: the dependent project is still refused"
      fi
      rm -f "$out"
      corpus="$root/scripts/checker-corpus/cases/package_visibility"
      if diags_of "$mutant" "$corpus.d/entry.dawn" |
        sed 's|\t[^\t]*/\([^\t/]*\)\t|\t\1\t|' | cmp -s - "$corpus.expected"; then
        fail "$1: the checker corpus golden still matches"
      fi
      echo "PASS  $1 compiles, then turns pkg_foreign and the checker corpus red" ;;
    doc-publishes-pkg)
      local mutant got
      mutant=$(build_mutant "$1")
      got=$(doc_names "$mutant" "$cases/doc_pkg.dawn")
      grep -qx 'seam' <<<"$got" || {
        printf '%s\n' "$got" >&2
        fail "$1: doc still leaves the pub(pkg) function out"
      }
      echo "PASS  $1 compiles, then turns doc_pkg red" ;;
    pkg-root-is-world)
      mutant_adds "$1" pkg_accepted 'exposes package-private type `Seam`' ;;
    package-covers-world)
      mutant_drops "$1" pkg_reject_public_leak 'public function `leak`' ;;
    *) fail "no assertion for mutant $1" ;;
  esac
}

run_mutant_task() {
  run_mutant "$1"
  rm -rf "$work/$1"
}

n=0
selected_mutants=()
for sched_mutation in "${mutants[@]}"; do
  if [ -n "$only" ]; then
    if [ "$sched_mutation" = "$only" ]; then
      selected_mutants+=("$sched_mutation")
    fi
    n=$((n + 1))
    continue
  fi
  if [ $(( n % shard_n )) -eq $(( shard_i - 1 )) ]; then
    selected_mutants+=("$sched_mutation")
  fi
  n=$((n + 1))
done
ran=${#selected_mutants[@]}
if [ "$ran" -gt 0 ]; then
  local_dup=$(printf '%s\n' "${selected_mutants[@]}" | sort | uniq -d)
  [ -z "$local_dup" ] || fail "duplicate mutant name in schedule: $local_dup"
  run_parallel_tasks run_mutant_task "$work/mutants" "${selected_mutants[@]}"
fi

# Two of the design's mutants have no witness in today's language, and the
# walker keeps their branches anyway:
#   * a projection's *subject* is always a rigid type variable (reduction is
#     eager, assoc-types-design D3), so it can never be a private identity;
#   * a written function type may not name a declared effect at all
#     (effects-soundness-design §4.1), so a nested effect row is always empty.
# Both branches stay because the rule is about the type, not about what today's
# parser lets an author write.

echo "OK: ${ran} mutant(s) of ${#mutants[@]}, each red on its own contract"
