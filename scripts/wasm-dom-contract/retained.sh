#!/usr/bin/env bash
# Guest-retained init state, at both execution boundaries.
#
# One JVM process consumes all thirteen lines. One wasm module instance
# consumes them through thirteen independent `dawn_turn` calls. The first nine
# cover an event before init, a successful install, an event reading it, a
# panicking init attempt followed by an event that still reads the old state,
# a new init replacing it, and a decoder refusal that likewise leaves it
# untouched.
#
# The last four are about the other thing the session keeps: the tree each
# successful turn left the host holding, which the next event routes through
# instead of rendering the old model a second time (#361). The fixture's
# button hears `dblclick` from 100 up and `click` below, and the host hands
# back models the guest did not render -- 100 after 10, then 99 after 110 --
# so a kept tree that answered for them would route a click that the host's
# model does not listen for, and diff against a document the host is not
# holding. The `stale-tree` production mutant is exactly that kept tree, and
# it has to leave the first nine lines alone and move a later one.
#
# A source-seam gate holds the retained-root intrinsics to std/reactor, the
# compiler/runtime implementations, this contract's direct C ownership
# probe and the registry its production mutants are declared in. A copy-only count mutant adds one allowed-file occurrence; an
# independent source mutant adds a call to an unrelated std module. Each must
# make its own half of the seam gate fail. Two production mutants then
# independently drop the installed root and commit a provisional root before a
# turn succeeds. They must compile, run and go red on both backends; a compile
# failure is not credited.
set -euo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/wasm-dom-contract"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

record=0
skip_jvm=0
jvm_only=0
dawnc="${DAWNC_BIN:-}"
explicit_dawnc=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --record)
      record=1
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
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: $0 [--record] [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2; exit 2; }
      dawnc="$2"
      explicit_dawnc=1
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: $0 [--record] [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2; exit 2; }
      explicit_dawnc=1
      shift
      ;;
    *)
      echo "usage: $0 [--record] [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2
      exit 2
      ;;
  esac
done

if [ "$skip_jvm" -eq 1 ] && [ "$jvm_only" -eq 1 ]; then
  echo "error: --skip-jvm and --jvm-only are mutually exclusive" >&2
  exit 2
fi
if [ "$record" -eq 1 ] && { [ "$skip_jvm" -eq 1 ] || [ "$jvm_only" -eq 1 ]; }; then
  echo "error: --record cannot be combined with --skip-jvm or --jvm-only" >&2
  exit 2
fi
if [ "$jvm_only" -eq 1 ] && [ -n "$dawnc" ]; then
  echo "error: --jvm-only cannot be combined with --dawnc / DAWNC_BIN" >&2
  exit 2
fi

run_jvm=1
run_wasm=1
if [ "$skip_jvm" -eq 1 ]; then
  run_jvm=0
fi
if [ "$jvm_only" -eq 1 ]; then
  run_wasm=0
fi

dawn="${DAWN_BIN:-$root/bin/dawn}"
if [ "$run_jvm" -eq 1 ]; then
  if [ ! -x "$dawn" ]; then
    echo "MISSING: $dawn is not executable (the JVM leg needs bin/dawn)." >&2
    exit 1
  fi
fi
if [ "$run_wasm" -eq 1 ]; then
  if [ "$skip_jvm" -eq 1 ] || [ "$explicit_dawnc" -eq 1 ]; then
    if [ -z "$dawnc" ]; then
      echo "error: --skip-jvm requires --dawnc or DAWNC_BIN" >&2
      exit 2
    fi
    dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
    if [ "$skip_jvm" -eq 1 ]; then
      unset DAWN_SEED_CHAIN DAWN_SEED
    fi
  elif [ -z "$dawnc" ] || [ ! -x "$dawnc" ]; then
    echo "MISSING: DAWNC_BIN must name the executable native driver." >&2
    exit 1
  fi
  if ! command -v node >/dev/null; then
    echo "MISSING: node is not on PATH (it hosts the wasm reactor)." >&2
    exit 1
  fi
fi
if ! command -v python3 >/dev/null; then
  echo "MISSING: python3 is not on PATH (it applies exact production mutants)." >&2
  exit 1
fi

cc_bin="${CC:-cc}"
if [ "$run_wasm" -eq 1 ]; then
  if ! command -v "$cc_bin" >/dev/null; then
    echo "MISSING: $cc_bin is not on PATH (the retained-root RC probe is C)." >&2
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

dawn_cmd=("$dawn")
if [ "$run_jvm" -eq 1 ] && [ "$dawn" = "$root/bin/dawn" ]; then
  if [ -n "${DAWN_WASM_DOM_JAVA:-}" ] && [ -n "${DAWN_WASM_DOM_SJAR:-}" ] && [ -f "$DAWN_WASM_DOM_SJAR" ]; then
    java_bin="$DAWN_WASM_DOM_JAVA"
    sjar="$DAWN_WASM_DOM_SJAR"
  else
    "$dawn" --version >/dev/null || exit 1
    java_bin="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$dawn")" || exit 1
    sjar="$root/build/dawn-selfhost.jar"
  fi
  if [ -n "$java_bin" ] && [ -f "$sjar" ]; then
    dawn_cmd=("$java_bin" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g -XX:+UseSerialGC -jar "$sjar")
  fi
fi

input="$here/retained-input.txt"
expected="$here/retained-expected.txt"
project="$here/retained"

# Keep this list literal: adding a new call site is a review event, not an
# automatically accepted consequence of adding a file. Embedded std/runtime
# sources and backend tables are compiler implementations of the same seam;
# mutate.py quotes the seam because its production mutants rewrite it.
seam_expected() {
  cat <<'EOF'
./runtime/c/dawn_rt.c
./runtime/c/dawn_rt.h
./scripts/wasm-dom-contract/mutate.py
./scripts/wasm-dom-contract/retained-rc.c
./selfhost/builtins.dawn
./selfhost/src/check/checker.dawn
./selfhost/src/check/types.dawn
./selfhost/src/embed/rtsrc.dawn
./selfhost/src/embed/stdsrc.dawn
./selfhost/src/ir/interp.dawn
./selfhost/src/jvm/rtclasses.dawn
./std/reactor.dawn
EOF
}

seam_files() { # <tree-root>
  (
    cd "$1"
    grep -RIl --fixed-strings 'reactor_state_' . \
      --exclude=retained.sh \
      --exclude-dir=.dawn --exclude-dir=.git --exclude-dir=build \
      --exclude-dir=target 2>/dev/null | LC_ALL=C sort || true
  )
}

check_seam() { # <tree-root>
  local tree="$1"
  local wanted="$work/seam-wanted.txt"
  local actual="$work/seam-actual.txt"
  seam_expected >"$wanted"
  seam_files "$tree" >"$actual"
  if ! diff -u "$wanted" "$actual"; then
    echo "retained-root seam changed: only the pinned production implementations and probe may name it" >&2
    return 1
  fi

  local reactor="$tree/std/reactor.dawn"
  local has_count get_count set_count guard_count
  has_count="$(grep -Foc 'reactor_state_has()' "$reactor" || true)"
  get_count="$(grep -Foc 'reactor_state_get()' "$reactor" || true)"
  set_count="$(grep -Foc 'reactor_state_set(' "$reactor" || true)"
  guard_count="$(grep -Fxc '        if reactor_state_has() { Some(reactor_state_get()) } else { None }' "$reactor" || true)"
  if [ "$has_count" -ne 1 ] || [ "$get_count" -ne 1 ] || \
     [ "$set_count" -ne 1 ] || [ "$guard_count" -ne 1 ]; then
    echo "retained-root seam changed: std/reactor counts are has=$has_count get=$get_count set=$set_count guard=$guard_count; expected 1 each" >&2
    return 1
  fi
}

copy_seam_files() { # <destination-tree>
  local destination="$1"
  while IFS= read -r rel; do
    local file="${rel#./}"
    mkdir -p "$destination/$(dirname "$file")"
    cp "$root/$file" "$destination/$file"
  done < <(seam_expected)
}

if [ "$run_wasm" -eq 1 ]; then
  if ! check_seam "$root" >"$work/seam-base.log" 2>&1; then
    echo "FAIL: retained-root source seam moved:" >&2
    cat "$work/seam-base.log" >&2
    exit 1
  fi
  echo "OK   retained source seam: one guarded std/reactor read, one write"

  # This mutant leaves seam_files byte-for-byte equal to seam_expected: it adds
  # one real intrinsic call to the already-allowed std/reactor source, so only
  # the exact count assertion can kill it. The mutation lives entirely in the
  # private copy and is discarded with $work.
  count_mutant="$work/seam-count-mutant"
  copy_seam_files "$count_mutant"
  cat >>"$count_mutant/std/reactor.dawn" <<'EOF'

fn retained_seam_count_mutant() -> Bool !io = reactor_state_has()
EOF
  if check_seam "$count_mutant" >"$work/seam-count-mutant.log" 2>&1; then
    echo "FAIL: retained-root seam-count mutant survived" >&2
    exit 1
  fi
  count_mismatch="std/reactor counts are has=2 get=1 set=1 guard=1; expected 1 each"
  if ! grep -Fq "$count_mismatch" "$work/seam-count-mutant.log"; then
    echo "FAIL: seam-count mutant failed for an unrelated reason:" >&2
    cat "$work/seam-count-mutant.log" >&2
    exit 1
  fi
  echo "OK   mutant seam-count goes red ($count_mismatch)"

  # This is a real source mutation, not a synthetic grep fixture: begin with the
  # exact allowed files, then add an intrinsic call to an unrelated std module.
  seam_mutant="$work/seam-mutant"
  copy_seam_files "$seam_mutant"
  cp "$root/std/str.dawn" "$seam_mutant/std/str.dawn"
  cat >>"$seam_mutant/std/str.dawn" <<'EOF'

fn retained_seam_mutant[T]() -> T !io = reactor_state_get()
EOF
  if check_seam "$seam_mutant" >"$work/seam-mutant.log" 2>&1; then
    echo "FAIL: retained-root source-seam mutant survived" >&2
    exit 1
  fi
  if ! grep -Fq './std/str.dawn' "$work/seam-mutant.log"; then
    echo "FAIL: source-seam mutant failed for an unrelated reason:" >&2
    cat "$work/seam-mutant.log" >&2
    exit 1
  fi
  echo "OK   mutant source-seam-call goes red"

  # The root's native ownership is tested at the ABI itself: set takes its own
  # reference, get answers an owned reference, replace drops the old root once,
  # alias replacement is safe, and atexit clears the last root before observers.
  "$cc_bin" -std=c11 -O1 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    -Wall -Wextra -Werror -I "$root/runtime/c" \
    -o "$work/retained-rc" "$here/retained-rc.c" "$root/runtime/c/dawn_rt.c" -lm
  if ! "$work/retained-rc" >"$work/retained-rc.txt"; then
    echo "FAIL: retained-root C ownership probe failed" >&2
    exit 1
  fi
  if [ "$(cat "$work/retained-rc.txt")" != $'retained_rc_replace PASS\nretained_rc_exit PASS' ]; then
    echo "FAIL: retained-root C ownership probe changed:" >&2
    cat "$work/retained-rc.txt" >&2
    exit 1
  fi
  echo "OK   retained C root: get/set/replace/exit ownership"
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

run_jvm_job() { # <label> <tree-root> <output>
  local label="$1" tree="$2" out="$3"
  local tdir="$work/t-jvm-$label"
  mkdir -p "$tdir"
  if TMPDIR="$tdir" "${dawn_cmd[@]}" run --std "$tree/std" "$tree/scripts/wasm-dom-contract/retained" \
    <"$input" >"$out" 2>"$work/$label-jvm.err"; then
    printf '0\n' >"$work/$label-jvm.status"
  else
    printf '1\n' >"$work/$label-jvm.status"
  fi
}

run_wasm_job() { # <label> <tree-root> <wasm> <output>
  local label="$1" tree="$2" wasm_bin="$3" out="$4"
  local tdir="$work/t-wasm-$label"
  mkdir -p "$tdir"
  if ! TMPDIR="$tdir" "$dawnc" build --std "$tree/std" --target wasm --reactor \
    "$tree/scripts/wasm-dom-contract/retained" -o "$wasm_bin" 2>"$work/$label-wasm-build.err"; then
    printf 'build-fail\n' >"$work/$label-wasm.status"
    return
  fi
  if node --no-warnings "$tree/scripts/wasm-dom-contract/retained.mjs" \
    "$wasm_bin" "$input" >"$out" 2>"$work/$label-wasm.err"; then
    printf '0\n' >"$work/$label-wasm.status"
  else
    printf 'run-fail\n' >"$work/$label-wasm.status"
  fi
}

# Copy only what this project and its compiler-visible std/tea-dom read.
prepare_mutant() { # <name>
  local mtree="$work/mutant-$1" p base
  mkdir -p "$mtree/scripts/wasm-dom-contract" "$mtree/packages"
  cp -r "$root/std" "$mtree/"
  for p in "$root/packages"/*; do
    base="$(basename "$p")"
    if [ "$base" = tea-dom ]; then
      cp -r "$p" "$mtree/packages/tea-dom"
    else
      ln -s "$p" "$mtree/packages/$base"
    fi
  done
  cp -r "$project" "$mtree/scripts/wasm-dom-contract/retained"
  cp "$here/retained.mjs" "$mtree/scripts/wasm-dom-contract/retained.mjs"
  python3 "$here/mutate.py" "$1" "$mtree"
}

if [ "$record" -eq 1 ]; then
  pool_launch run_jvm_job base "$root" "$work/jvm.txt"
  pool_launch run_wasm_job base "$root" "$work/base.wasm" "$work/wasm.txt"
  pool_drain
else
  prepare_mutant drop-retained-state
  prepare_mutant commit-before-success
  prepare_mutant stale-tree

  # Schedule active wasm reactor builds and JVM runs across the worker pool.
  if [ "$run_wasm" -eq 1 ]; then
    pool_launch run_wasm_job base "$root" "$work/base.wasm" "$work/wasm.txt"
    pool_launch run_wasm_job drop-retained-state "$work/mutant-drop-retained-state" "$work/drop-retained-state.wasm" "$work/drop-retained-state-wasm.txt"
    pool_launch run_wasm_job commit-before-success "$work/mutant-commit-before-success" "$work/commit-before-success.wasm" "$work/commit-before-success-wasm.txt"
    pool_launch run_wasm_job stale-tree "$work/mutant-stale-tree" "$work/stale-tree.wasm" "$work/stale-tree-wasm.txt"
  fi
  if [ "$run_jvm" -eq 1 ]; then
    pool_launch run_jvm_job base "$root" "$work/jvm.txt"
    pool_launch run_jvm_job drop-retained-state "$work/mutant-drop-retained-state" "$work/drop-retained-state-jvm.txt"
    pool_launch run_jvm_job commit-before-success "$work/mutant-commit-before-success" "$work/commit-before-success-jvm.txt"
    pool_launch run_jvm_job stale-tree "$work/mutant-stale-tree" "$work/stale-tree-jvm.txt"
  fi
  pool_drain
fi

if [ "$run_jvm" -eq 1 ]; then
  if [ "$(cat "$work/base-jvm.status")" != 0 ]; then
    echo "FAIL: retained JVM session did not run:" >&2
    cat "$work/base-jvm.err" >&2
    exit 1
  fi
  if [ "$record" -eq 0 ]; then
    if ! cmp -s "$expected" "$work/jvm.txt"; then
      echo "FAIL: retained JVM session changed:" >&2
      diff -u "$expected" "$work/jvm.txt" | sed -n '1,40p' >&2
      exit 1
    fi
    echo "OK   retained JVM: 13 lines in one process, byte for byte"
  fi
fi

if [ "$run_wasm" -eq 1 ]; then
  base_wasm_st="$(cat "$work/base-wasm.status")"
  if [ "$base_wasm_st" = build-fail ]; then
    echo "FAIL: retained wasm fixture did not build:" >&2
    cat "$work/base-wasm-build.err" >&2
    exit 1
  elif [ "$base_wasm_st" != 0 ]; then
    echo "FAIL: retained wasm session did not run:" >&2
    cat "$work/base-wasm.err" >&2
    exit 1
  fi
  if [ "$run_jvm" -eq 1 ]; then
    if ! cmp -s "$work/jvm.txt" "$work/wasm.txt"; then
      echo "FAIL: retained JVM and wasm sessions disagree:" >&2
      diff -u "$work/jvm.txt" "$work/wasm.txt" | sed -n '1,40p' >&2
      exit 1
    fi
  fi
fi

if [ "$record" -eq 1 ]; then
  cp "$work/jvm.txt" "$expected"
  echo "recorded $(wc -l <"$expected" | tr -d ' ') retained lines in $expected"
  exit 0
fi

if [ "$run_wasm" -eq 1 ]; then
  if ! cmp -s "$expected" "$work/wasm.txt"; then
    echo "FAIL: retained wasm session changed:" >&2
    diff -u "$expected" "$work/wasm.txt" | sed -n '1,40p' >&2
    exit 1
  fi
  echo "OK   retained wasm: 13 separate dawn_turn calls, byte for byte"
fi

verify_mutant() { # <name> <oracle: any|line-five|after-nine>
  local name="$1" oracle="$2"
  local jvm_out="$work/$name-jvm.txt"
  local wasm_out="$work/$name-wasm.txt"
  local active_out wasm_st

  if [ "$run_jvm" -eq 1 ]; then
    if [ "$(cat "$work/$name-jvm.status")" != 0 ]; then
      echo "FAIL: $name mutant did not run on the JVM:" >&2
      cat "$work/$name-jvm.err" >&2
      exit 1
    fi
    active_out="$jvm_out"
  fi
  if [ "$run_wasm" -eq 1 ]; then
    wasm_st="$(cat "$work/$name-wasm.status")"
    if [ "$wasm_st" = build-fail ]; then
      echo "FAIL: $name mutant did not build for wasm:" >&2
      cat "$work/$name-wasm-build.err" >&2
      exit 1
    elif [ "$wasm_st" != 0 ]; then
      echo "FAIL: $name mutant did not run on wasm:" >&2
      cat "$work/$name-wasm.err" >&2
      exit 1
    fi
    active_out="$wasm_out"
  fi
  if [ "$run_jvm" -eq 1 ] && [ "$run_wasm" -eq 1 ]; then
    if ! cmp -s "$jvm_out" "$wasm_out"; then
      echo "FAIL: $name mutant disagrees between JVM and wasm:" >&2
      diff -u "$jvm_out" "$wasm_out" | sed -n '1,40p' >&2
      exit 1
    fi
    active_out="$jvm_out"
  fi

  case "$oracle" in
    any)
      if cmp -s "$expected" "$active_out"; then
        echo "FAIL: $name mutant survived retained session" >&2
        exit 1
      fi
      ;;
    line-five)
      awk 'NR != 5' "$expected" >"$work/$name-expected-rest.txt"
      awk 'NR != 5' "$active_out" >"$work/$name-actual-rest.txt"
      if ! cmp -s "$work/$name-expected-rest.txt" "$work/$name-actual-rest.txt"; then
        echo "FAIL: $name mutant changed lines other than the post-panic event:" >&2
        diff -u "$expected" "$active_out" | sed -n '1,40p' >&2
        exit 1
      fi
      if [ "$(sed -n '5p' "$expected")" = "$(sed -n '5p' "$active_out")" ]; then
        echo "FAIL: $name mutant preserved the old root after a panicking init" >&2
        exit 1
      fi
      ;;
    after-nine)
      head -n 9 "$expected" >"$work/$name-expected-head.txt"
      head -n 9 "$active_out" >"$work/$name-actual-head.txt"
      if ! cmp -s "$work/$name-expected-head.txt" "$work/$name-actual-head.txt"; then
        echo "FAIL: $name mutant changed the init-state lines, not only the kept-tree ones:" >&2
        diff -u "$expected" "$active_out" | sed -n '1,40p' >&2
        exit 1
      fi
      if cmp -s "$expected" "$active_out"; then
        echo "FAIL: $name mutant survived: a kept tree answered for a model it was not rendered from" >&2
        exit 1
      fi
      ;;
    *) echo "FAIL: unknown mutant oracle: $oracle" >&2; exit 1 ;;
  esac
  if [ "$run_jvm" -eq 1 ] && [ "$run_wasm" -eq 1 ]; then
    echo "OK   mutant $name goes red on JVM and wasm"
  elif [ "$run_wasm" -eq 1 ]; then
    echo "OK   mutant $name goes red on wasm"
  else
    echo "OK   mutant $name goes red on JVM"
  fi
}

verify_mutant drop-retained-state any
verify_mutant commit-before-success line-five
verify_mutant stale-tree after-nine

if [ "$jvm_only" -eq 1 ]; then
  echo "retained state ok (--jvm-only: JVM process + 3/3 production mutants killed)"
elif [ "$skip_jvm" -eq 1 ]; then
  echo "retained state ok (--skip-jvm: wasm instance, 2 seam mutants + 3/3 production mutants killed)"
else
  echo "retained state ok (JVM process + wasm instance, 2 seam mutants + 3/3 production mutants killed)"
fi
