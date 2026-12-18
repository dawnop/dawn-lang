#!/usr/bin/env bash
# The wasm32-wasi build variant, held to the native one byte for byte.
#
# `dawnc build --target wasm` compiles the same emitted C against the same
# runtime source with the wasi rows of dawn_rt.c's #ifdef __wasi__ block in
# place of the POSIX ones, plus the one C++ catch shim (dawn_rt_wasi_eh.cc).
# This script is what says those rows are load-bearing and honest: the
# corpus (hello, the RC-heavy stress leg, and the failure-runtime leg) is
# built for both targets from one driver, run under node's WASI, and stdout
# must match the native run exactly.
#
# The failure leg is the A1 shadow-stack landing (dawn_rt.c, "landing at a
# handler on wasm32-wasi"): catch/bracket/raise on wasm, same bytes as
# native, plus two oracles stdout cannot carry --
#
#   rc-balance   the runtime's own leak ledger (births minus deaths, wasi
#                only), printed to stderr under DAWN_RC_BALANCE. Zero after
#                every clean run is this target's LeakSanitizer: the raise
#                walk really ran the discarded frames' drops.
#   uncaught     an unhandled panic reports to stderr and exits 1 on both
#                targets, stdout up to that point identical.
#
# In CI on a pinned wasi-sdk (the wasm-target job in
# .github/workflows/gates.yml); by hand it takes whatever it is pointed at:
#
#   ./scripts/wasm-contract/run.sh
#   DAWN_WASM_CC=/path/to/wasi-sdk/bin/clang ./scripts/wasm-contract/run.sh
#   DAWNC_BIN=/path/to/dawnc ./scripts/wasm-contract/run.sh   # reuse a driver
#   DAWN_WASM_CONTRACT_JOBS=4 ./scripts/wasm-contract/run.sh # bounded parallelism
#
# Needs: clang 20 or newer with a wasm32 sysroot + lld + wasi-libc + the
# wasm32 compiler-rt (Debian/Ubuntu: apt install clang-20 lld wasi-libc
# libclang-rt-20-dev-wasm32; the C++ shim uses no C++ runtime, so nothing
# more), and node >= 20 for node:wasi. clang 18 is too old: its assembler
# crashes on the exception tag in runtime/c/dawn_rt_wasi_tag.c.
#
# The triple is not hardcoded. wasi-sdk 31 deprecated wasm32-wasi and 34
# removed it; apt's wasi-libc has only wasm32-wasi and no wasm32-wasip1. The
# preflight below asks the compiler which one it has a sysroot for, and the
# driver asks the same question the same way, so both ends of that range stay
# buildable from one script.
set -euo pipefail

DAWNC="${DAWNC_BIN:-}"
skip_math_jvm_diff=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] || { echo "error: --dawnc requires a path" >&2; exit 2; }
      DAWNC="$2"; shift 2 ;;
    --dawnc=*)
      DAWNC="${1#--dawnc=}"; shift ;;
    --skip-math-jvm-diff)
      skip_math_jvm_diff=1; shift ;;
    *)
      echo "usage: $(basename "$0") [--dawnc <path>] [--skip-math-jvm-diff]" >&2
      exit 2 ;;
  esac
done

# JVM C emitter fallback when no native driver is supplied.
if [ -z "$DAWNC" ]; then export DAWN_SEED_CHAIN=jar; fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$root/scripts/native_driver_contract.sh"
if [ -n "$DAWNC" ]; then
  DAWNC="$(dawn_resolve_native_driver "$root" "$DAWNC")"
fi
here="$root/scripts/wasm-contract"
work="$(mktemp -d)"
cleanup() {
  rm -rf "$work"
}
trap cleanup EXIT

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
fail=0

# ---- toolchain preflight: missing pieces are named, never silent ----------
wasm_cc="${DAWN_WASM_CC:-clang}"
if ! command -v "$wasm_cc" >/dev/null; then
  echo "MISSING: $wasm_cc is not on PATH." >&2
  echo "  Debian/Ubuntu: apt install clang-20 lld wasi-libc libclang-rt-20-dev-wasm32" >&2
  exit 1
fi
# Which triple this compiler has a sysroot for, the same question and the
# same answer `cc_build_for` asks in the driver: wasi-sdk 34 removed
# wasm32-wasi, apt's wasi-libc has only wasm32-wasi, and the builds below
# must use whichever the driver picked or they would test a different link.
wasm_target=wasm32-wasi
crt1="$("$wasm_cc" --target=wasm32-wasip1 -print-file-name=crt1.o 2>/dev/null || true)"
[ -f "$crt1" ] && wasm_target=wasm32-wasip1
echo 'int main(void){return 0;}' >"$work/probe.c"
if ! "$wasm_cc" --target="$wasm_target" -o "$work/probe.wasm" "$work/probe.c" 2>"$work/probe.err"; then
  echo "MISSING: $wasm_cc cannot link a trivial $wasm_target program." >&2
  sed 's/^/  | /' "$work/probe.err" >&2
  echo "  Debian/Ubuntu: apt install lld wasi-libc libclang-rt-20-dev-wasm32" >&2
  echo "  (or point DAWN_WASM_CC at a wasi-sdk clang)" >&2
  exit 1
fi
if ! command -v node >/dev/null; then
  echo "MISSING: node is not on PATH (node:wasi is the runner here)." >&2
  exit 1
fi

# ---- the driver under test ------------------------------------------------
if [ -z "$DAWNC" ]; then
  "$root/bin/dawn" --version >/dev/null
  echo "building the native driver from selfhost/src/nmain.dawn..."
  # the units compile in parallel (scripts/cc-units.sh, docs/c-tu-split-design.md)
  "$root/bin/dawn" __emitc "$root/selfhost/src/nmain.dawn" --split "$work/nmain"
  "$root/scripts/cc-units.sh" -o "$work/dawnc" "$work/nmain"
  DAWNC="$(dawn_resolve_native_driver "$root" "$work/dawnc")"
fi

# Bounded worker pool: each job runs in its own isolated temp directory and
# records its status file, so stdout is printed in exact original order.
pool_pids=()
pool_limit="$jobs"
pool_wait_one() {
  local pid="${pool_pids[0]}"
  wait "$pid" || true
  pool_pids=("${pool_pids[@]:1}")
}
pool_launch() {
  if [ "$pool_limit" -le 1 ]; then
    "$@" || true
    return
  fi
  while [ "${#pool_pids[@]}" -ge "$pool_limit" ]; do
    pool_wait_one
  done
  "$@" &
  pool_pids+=("$!")
}
pool_drain() {
  local pid
  for pid in "${pool_pids[@]}"; do
    wait "$pid" || true
  done
  pool_pids=()
}

# Start the read-only math-contract wasm leg alongside the corpus when >= 2
# cores are available so its independent 45s sequence overlaps the builds.
math_pid=""
if [ "$skip_math_jvm_diff" -eq 0 ] && [ "$jobs" -ge 2 ]; then
  mkdir -p "$work/math-tmp"
  (
    export TMPDIR="$work/math-tmp"
    python3 "$root/scripts/math-contract/run.py" --wasm --driver "$DAWNC"
  ) >"$work/math.log" 2>&1 &
  math_pid="$!"
  pool_limit=$((jobs - 1))
  [ "$pool_limit" -lt 1 ] && pool_limit=1
fi

# The manual builds below (negative controls) must be the same compile
# `dawnc build --target wasm` runs, or they would test a pipeline nobody
# ships. One spelling, used everywhere -- including the exception tag's own
# translation unit (runtime/c/dawn_rt_wasi_tag.c), which is a link input on
# both sides and whose absence here would red the mutants for the wrong
# reason on any wasi-sdk from 31 up.
wasm_shim_build() { # <src.cc> <out.o>
  "$wasm_cc" --target="$wasm_target" -x c++ -std=c++14 -O2 -fno-rtti \
    -fwasm-exceptions -c "$1" -o "$2"
}
wasm_tag_build() { # <src.c> <out.o>
  "$wasm_cc" --target="$wasm_target" -std=c11 -O2 -c "$1" -o "$2"
}
wasm_c_build() { # <out.wasm> <main.c> <dawn_rt.c> <shim.o> <include-dir> <tag.o>
  "$wasm_cc" --target="$wasm_target" -std=c11 -O2 -fwrapv -fwasm-exceptions \
    -fno-strict-aliasing -ffp-contract=off -Wno-parentheses-equality -I "$5" \
    -o "$1" "$2" "$3" "$4" "$6" -lm
}

# ---- Phase 1: independent corpus builds, uncaught leg, and prep -----------
run_native_prog() { # <prog> <src>
  local prog="$1" src="$2"
  local tdir="$work/t-nat-$prog"
  mkdir -p "$tdir"
  if TMPDIR="$tdir" "$DAWNC" build "$src" -o "$work/$prog.native" 2>"$work/$prog.cc-err"; then
    if "$work/$prog.native" >"$work/$prog.native.out"; then
      printf '0\n' >"$work/$prog.native.status"
    else
      printf 'run-fail\n' >"$work/$prog.native.status"
    fi
  else
    printf 'build-fail\n' >"$work/$prog.native.status"
  fi
}

run_wasm_prog() { # <prog> <src>
  local prog="$1" src="$2"
  local tdir="$work/t-wasm-$prog"
  mkdir -p "$tdir"
  if TMPDIR="$tdir" "$DAWNC" build --target wasm "$src" -o "$work/$prog.wasm" 2>"$work/$prog.wasm-err"; then
    if DAWN_RC_BALANCE=1 node --no-warnings "$here/runwasi.mjs" "$work/$prog.wasm" \
      >"$work/$prog.wasm.out" 2>"$work/$prog.wasm.err"; then
      printf '0\n' >"$work/$prog.wasm.status"
    else
      printf 'run-fail\n' >"$work/$prog.wasm.status"
    fi
  else
    printf 'build-fail\n' >"$work/$prog.wasm.status"
  fi
}

run_uncaught_native() {
  local prog=failure_uncaught rc=0
  local tdir="$work/t-nat-$prog"
  mkdir -p "$tdir"
  if ! TMPDIR="$tdir" "$DAWNC" build "$here/$prog.dawn" -o "$work/$prog.native" 2>"$work/$prog.cc-err"; then
    printf 'build-fail\n' >"$work/$prog.native.status"
    return
  fi
  set +e
  "$work/$prog.native" >"$work/$prog.native.out" 2>"$work/$prog.native.err"
  rc=$?
  set -e
  printf '%s\n' "$rc" >"$work/$prog.native.status"
}

run_uncaught_wasm() {
  local prog=failure_uncaught rc=0
  local tdir="$work/t-wasm-$prog"
  mkdir -p "$tdir"
  if ! TMPDIR="$tdir" "$DAWNC" build --target wasm "$here/$prog.dawn" -o "$work/$prog.wasm" 2>"$work/$prog.wasm-err"; then
    printf 'build-fail\n' >"$work/$prog.wasm.status"
    return
  fi
  set +e
  node --no-warnings "$here/runwasi.mjs" "$work/$prog.wasm" \
    >"$work/$prog.wasm.out" 2>"$work/$prog.wasm.err"
  rc=$?
  set -e
  printf '%s\n' "$rc" >"$work/$prog.wasm.status"
}

run_prep_emitc() { # <label> <src> <out>
  local label="$1" src="$2" out="$3"
  local tdir="$work/t-emit-$label"
  mkdir -p "$tdir"
  if TMPDIR="$tdir" "$DAWNC" emitc "$src" -o "$out" 2>"$work/emit-$label.err"; then
    printf '0\n' >"$work/emit-$label.status"
  else
    printf '1\n' >"$work/emit-$label.status"
  fi
}

run_prep_shim() {
  local tdir="$work/t-shim"
  mkdir -p "$tdir"
  if TMPDIR="$tdir" wasm_shim_build "$root/runtime/c/dawn_rt_wasi_eh.cc" "$work/eh.o" 2>"$work/eh.err"; then
    printf '0\n' >"$work/eh.status"
  else
    printf '1\n' >"$work/eh.status"
  fi
}

run_prep_tag() {
  local tdir="$work/t-tag"
  mkdir -p "$tdir"
  if TMPDIR="$tdir" wasm_tag_build "$root/runtime/c/dawn_rt_wasi_tag.c" "$work/tag.o" 2>"$work/tag.err"; then
    printf '0\n' >"$work/tag.status"
  else
    printf '1\n' >"$work/tag.status"
  fi
}

run_neg_missing_cc() {
  local tdir="$work/t-missing-cc" rc=0
  mkdir -p "$tdir"
  set +e
  TMPDIR="$tdir" DAWN_WASM_CC=/nonexistent/clang "$DAWNC" build --target wasm "$here/hello.dawn" \
    -o "$work/never.wasm" >"$work/diag.out" 2>"$work/diag.err"
  rc=$?
  set -e
  printf '%s\n' "$rc" >"$work/diag.status"
}

progs=(hello stress failure imm random std_math)
for prog in "${progs[@]}"; do
  src="$here/$prog.dawn"
  [ "$prog" != imm ] || src="$root/scripts/imm-contract/imm.dawn"
  [ "$prog" != std_math ] || src="$root/scripts/spike-native/std_math.dawn"
  pool_launch run_native_prog "$prog" "$src"
  pool_launch run_wasm_prog "$prog" "$src"
done
pool_launch run_uncaught_native
pool_launch run_uncaught_wasm
pool_launch run_prep_emitc failure "$here/failure.dawn" "$work/failure.c"
pool_launch run_prep_emitc imm "$root/scripts/imm-contract/imm.dawn" "$work/imm.c"
pool_launch run_prep_shim
pool_launch run_prep_tag
pool_launch run_neg_missing_cc
pool_drain

# ---- verify Phase 1 outputs in exact original order -----------------------
for prog in "${progs[@]}"; do
  nat_st="$(cat "$work/$prog.native.status")"
  if [ "$nat_st" = build-fail ]; then
    echo "FAIL: native build of $prog broke:" >&2
    cat "$work/$prog.cc-err" >&2
    exit 1
  elif [ "$nat_st" != 0 ]; then
    echo "FAIL: native run of $prog exited non-zero" >&2
    exit 1
  fi
  wasm_st="$(cat "$work/$prog.wasm.status")"
  if [ "$wasm_st" = build-fail ]; then
    echo "FAIL: wasm build of $prog broke:" >&2
    cat "$work/$prog.wasm-err" >&2
    exit 1
  elif [ "$wasm_st" != 0 ]; then
    echo "FAIL: wasm run of $prog exited non-zero:" >&2
    cat "$work/$prog.wasm.err" >&2
    exit 1
  fi

  if cmp -s "$work/$prog.native.out" "$work/$prog.wasm.out"; then
    echo "OK   $prog: wasm stdout == native stdout ($(wc -c <"$work/$prog.wasm.out") bytes)"
  else
    echo "FAIL: $prog stdout differs between native and wasm" >&2
    diff "$work/$prog.native.out" "$work/$prog.wasm.out" | sed -n '1,20p' >&2
    fail=1
  fi
  if [ "$prog" = std_math ]; then
    if cmp -s "$work/$prog.wasm.out" "$root/scripts/spike-native/std_math.expect"; then
      echo "OK   std_math: exact-operation witnesses match the frozen bits"
    else
      echo "FAIL: std_math exact-operation oracle differs" >&2
      diff -u "$root/scripts/spike-native/std_math.expect" "$work/$prog.wasm.out" >&2 || true
      fail=1
    fi
  fi
  if grep -q '^rc-balance: 0$' "$work/$prog.wasm.err"; then
    echo "OK   $prog: rc-balance 0 (every counted object released)"
  else
    echo "FAIL: $prog leaked on wasm: $(grep '^rc-balance:' "$work/$prog.wasm.err" || echo 'no ledger line at all')" >&2
    fail=1
  fi
done

# ---- the uncaught leg: report, exit 1, no landing machinery involved -------
prog=failure_uncaught
native_rc="$(cat "$work/$prog.native.status")"
if [ "$native_rc" = build-fail ]; then
  echo "FAIL: native build of $prog broke:" >&2
  cat "$work/$prog.cc-err" >&2
  exit 1
fi
wasm_rc="$(cat "$work/$prog.wasm.status")"
if [ "$wasm_rc" = build-fail ]; then
  echo "FAIL: wasm build of $prog broke:" >&2
  cat "$work/$prog.wasm-err" >&2
  exit 1
fi
if [ "$native_rc" = 1 ] && [ "$wasm_rc" = 1 ] &&
  cmp -s "$work/$prog.native.out" "$work/$prog.wasm.out" &&
  grep -q '^panic: UNCAUGHT-' "$work/$prog.native.err" &&
  grep -q '^panic: UNCAUGHT-' "$work/$prog.wasm.err"; then
  echo "OK   $prog: both targets report the panic and exit 1, same stdout"
else
  echo "FAIL: $prog diverged (native exit $native_rc, wasm exit $wasm_rc)" >&2
  fail=1
fi

for prep in emit-failure emit-imm eh tag; do
  if [ "$(cat "$work/$prep.status")" != 0 ]; then
    echo "FAIL: wasm prep step $prep failed:" >&2
    cat "$work/$prep.err" >&2
    exit 1
  fi
done

# ---- Phase 2: negative controls and production mutants in parallel ---------
# Prepare maimed runtime sources first and verify every anchor matched.
sed '/^void dawn_wasi_own_push(void \*frame) {$/,/^}$/d' \
  "$root/runtime/c/dawn_rt.c" >"$work/dawn_rt_maimed.c"
neg1_stale=0
if ! grep -q dawn_wasi_own_push "$root/runtime/c/dawn_rt.c"; then
  neg1_stale=1
fi

sed 's/if (fr\[i\] != NULL) dawn_drop(fr\[i\]);/(void)fr[i];/' \
  "$root/runtime/c/dawn_rt.c" >"$work/dawn_rt_noclean.c"
mut_a_stale=0
cmp -s "$root/runtime/c/dawn_rt.c" "$work/dawn_rt_noclean.c" && mut_a_stale=1

sed 's/dawn_unwind_target != \&h/1/' \
  "$root/runtime/c/dawn_rt.c" >"$work/dawn_rt_nomatch.c"
mut_b_stale=0
cmp -s "$root/runtime/c/dawn_rt.c" "$work/dawn_rt_nomatch.c" && mut_b_stale=1

cp "$root/scripts/imm-contract/imm.expect" "$work/imm.native.out"
sed 's/  if (dawn_rc_leak | (p == NULL) | dawn_is_imm(p)) {/  if (dawn_is_imm(p)) { DAWN_LEDGER_DEATH(); }\n  if (dawn_rc_leak | (p == NULL) | dawn_is_imm(p)) {/' \
  "$root/runtime/c/dawn_rt.c" >"$work/dawn_rt_immledger.c"
mut_c_stale=0
cmp -s "$root/runtime/c/dawn_rt.c" "$work/dawn_rt_immledger.c" && mut_c_stale=1

run_neg1() {
  local tdir="$work/t-neg1"
  mkdir -p "$tdir"
  if TMPDIR="$tdir" wasm_c_build "$work/maimed.wasm" "$work/failure.c" "$work/dawn_rt_maimed.c" \
    "$work/eh.o" "$root/runtime/c" "$work/tag.o" 2>/dev/null; then
    printf 'linked\n' >"$work/neg1.status"
  else
    printf 'ok\n' >"$work/neg1.status"
  fi
}

run_mutant_job() { # <name> <maimed dawn_rt.c> [program, default failure]
  local name="$1" rt="$2" prog="${3:-failure}" mrc=0
  local tdir="$work/t-mut-$name"
  mkdir -p "$tdir"
  if ! TMPDIR="$tdir" wasm_c_build "$work/$name.wasm" "$work/$prog.c" "$rt" \
    "$work/eh.o" "$root/runtime/c" "$work/tag.o" 2>"$work/$name.cc-err"; then
    printf 'compile-fail\n' >"$work/$name.status"
    return
  fi
  set +e
  DAWN_RC_BALANCE=1 node --no-warnings "$here/runwasi.mjs" "$work/$name.wasm" \
    >"$work/$name.out" 2>"$work/$name.err"
  mrc=$?
  set -e
  printf '%s\n' "$mrc" >"$work/$name.status"
}

[ "$neg1_stale" -eq 0 ] && pool_launch run_neg1
[ "$mut_a_stale" -eq 0 ] && pool_launch run_mutant_job noclean "$work/dawn_rt_noclean.c" failure
[ "$mut_b_stale" -eq 0 ] && pool_launch run_mutant_job nomatch "$work/dawn_rt_nomatch.c" failure
[ "$mut_c_stale" -eq 0 ] && pool_launch run_mutant_job immledger "$work/dawn_rt_immledger.c" imm
pool_drain

# ---- report negative controls and mutants in exact original order ----------
if [ "$neg1_stale" -ne 0 ]; then
  echo "FAIL: negative control is stale -- dawn_wasi_own_push is gone from dawn_rt.c" >&2
  fail=1
elif [ "$(cat "$work/neg1.status")" = linked ]; then
  echo "FAIL: a runtime missing the shadow-stack push still linked -- the contract is blind" >&2
  fail=1
else
  echo "OK   negative control: removing the shadow-stack push reds the wasm link"
fi

if [ "$(cat "$work/diag.status")" = 0 ]; then
  echo "FAIL: --target wasm with a nonexistent compiler exited 0" >&2
  fail=1
elif ! grep -q "wasi-sdk" "$work/diag.err"; then
  echo "FAIL: the missing-toolchain failure did not print the install hint:" >&2
  sed 's/^/  | /' "$work/diag.err" >&2
  fail=1
else
  echo "OK   negative control: a missing wasm toolchain names what to install"
fi

check_mutant_result() { # <name> <stale_flag> <stale_msg> [program]
  local name="$1" stale="$2" stale_msg="$3" prog="${4:-failure}" mrc
  if [ "$stale" -ne 0 ]; then
    echo "FAIL: $stale_msg" >&2
    fail=1
    return
  fi
  mrc="$(cat "$work/$name.status")"
  if [ "$mrc" = compile-fail ]; then
    echo "FAIL: mutant $name did not even compile:" >&2
    head -5 "$work/$name.cc-err" >&2
    fail=1
    return
  fi
  if [ "$mrc" = 0 ] && cmp -s "$work/$prog.native.out" "$work/$name.out" &&
    grep -q '^rc-balance: 0$' "$work/$name.err"; then
    echo "FAIL: mutant $name passed every check -- the failure contract is toothless" >&2
    fail=1
  else
    echo "OK   negative control: mutant $name goes red" \
      "(exit $mrc; $(grep '^rc-balance:' "$work/$name.err" || echo 'stdout/ledger diverged'))"
  fi
}

check_mutant_result noclean "$mut_a_stale" "mutant A is stale -- the raise walk's drop line moved" failure
check_mutant_result nomatch "$mut_b_stale" "mutant B is stale -- the landing identity test moved" failure
check_mutant_result immledger "$mut_c_stale" "mutant C is stale -- the drop's immediate guard moved" imm

cat >"$work/close_stdout_wasi.dawn" <<'EOF'
use std/io.{close_stdout_write}

pub fn main() -> Unit !io =
  match close_stdout_write() {
    Ok(_) -> panic("expected io.unsupported_backend on wasm32-wasi")
    Err(e) -> println("ok: " ++ e.kind)
  }
EOF
if ! TMPDIR="$work" "$DAWNC" build --target wasm "$work/close_stdout_wasi.dawn" -o "$work/close_stdout_wasi.wasm" \
  2>"$work/close_stdout_wasi.cc-err"; then
  echo "FAIL: close_stdout_wasi did not compile for wasm:" >&2
  cat "$work/close_stdout_wasi.cc-err" >&2
  fail=1
elif ! DAWN_RC_BALANCE=1 node --no-warnings "$here/runwasi.mjs" "$work/close_stdout_wasi.wasm" \
  >"$work/close_stdout_wasi.out" 2>"$work/close_stdout_wasi.err"; then
  echo "FAIL: close_stdout_wasi exited non-zero under wasi:" >&2
  cat "$work/close_stdout_wasi.err" >&2
  fail=1
elif [ "$(cat "$work/close_stdout_wasi.out")" != "ok: io.unsupported_backend" ] ||
  ! grep -q '^rc-balance: 0$' "$work/close_stdout_wasi.err"; then
  echo "FAIL: close_stdout_wasi unexpected output or rc leak:" >&2
  cat "$work/close_stdout_wasi.out" "$work/close_stdout_wasi.err" >&2
  fail=1
else
  echo "OK   close_stdout_wasi: wasm32-wasi returns Err(io.unsupported_backend) with rc-balance: 0"
fi

if [ "$fail" != 0 ]; then
  if [ -n "$math_pid" ]; then
    wait "$math_pid" || true
  fi
  exit 1
fi
echo "wasm contract ok (hello, stress, failure, imm, std_math, failure_uncaught, 5 negative controls)"

# K4 uses this gate's existing native driver and pinned SDK for both real
# compiler constant artifacts, including linked software fma on wasm.
if [ "$skip_math_jvm_diff" -eq 0 ]; then
  if [ -n "$math_pid" ]; then
    math_rc=0
    wait "$math_pid" || math_rc=$?
    cat "$work/math.log"
    [ "$math_rc" -eq 0 ] || exit "$math_rc"
  else
    python3 "$root/scripts/math-contract/run.py" --wasm --driver "$DAWNC"
  fi
fi
