#!/usr/bin/env bash
# Mutant harness for the Perceus parameter-mode contract (core.CMode).
#
#   ./scripts/rc-mode-contract/run.sh
#
# The mode contract has two readers that must agree per function: the callee
# reads `CParam.mode`, every call site reads the program-wide table keyed
# `(owner, name)`. The borrowed-inference knife (docs/perceus-design.md 6)
# will one day stamp both from one fixpoint, and the whole risk of that knife
# is a disagreement: a table that says borrowed while the callee still drops
# is a double free, a callee that stops dropping while callers still hand
# over is a leak. Neither is visible in printed output until the allocator
# feels like showing it, so before the inference exists, this harness proves
# the net underneath it catches each half-flip -- "the green of a gate that
# has never seen a red is not evidence".
#
# `DAWN_RC_MODE_FLIPS` (parsed in c/cdriver.dawn) is the injection channel:
# `owner:name:arity:index=callee|callsite|both` turns one parameter of one
# function `CBorrowed` on one or both sides. roster.txt names the sites; for
# each, three flips:
#
#   callsite  the table row alone -- a mutant. Caught at compile time by the
#             mode-contract assertion in `rc_module` (`rc: mode contract
#             disagrees`): the two halves are compared before any rewrite,
#             so a disagreement never reaches a binary. Behind it stand the
#             runtime judges this harness measured before the assertion
#             existed (heap-use-after-free on every table-jurisdiction
#             site); any machine red counts, and a flip that sails through
#             everything is the failure this harness exists to make loud.
#   callee    `CParam.mode` alone -- the mirror mutant. Same assertion, other
#             direction (measured behind it: an LSan direct leak, the callee
#             no longer releasing what callers still hand over).
#   both      the coherent flip, knife 2's semantics in miniature. This one
#             must be GREEN all the way -- same bytes, clean sanitizers --
#             and the sites where it is not are the harness's findings,
#             listed in known-red.txt with their reasons. That file is a
#             ratchet, spike-native's rules: an unlisted red is fatal, and a
#             listed entry that starts passing is fatal too (delete it and
#             upgrade the expectation).
#
# Two controls guard the harness itself:
#
#   clean     each corpus program, no flips: output matches .expect, both
#             sanitizers clean.
#   identity  a flip naming a function that does not exist must produce
#             byte-identical C -- the channel engaged (it parsed) and
#             changed nothing, which is also the shape of every real compile
#             (no env var, empty flip list, same bytes; pinned against the
#             pre-channel compiler when the channel landed).
#
# And one parse guard: a malformed spec must fail the compile loudly. The
# only writer of this env var is this harness; a flip that silently did not
# happen would turn a red mutant into a green lie.
#
# A mutant that emits C must also produce *different* C from the clean emit
# (checked with cmp). Without that, a renamed env var or a broken parser
# would leave every mutant testing the unmutated compiler, and the matrix
# would be green forever -- the exact disease this directory treats.
set -euo pipefail

DAWNC="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] || { echo "error: --dawnc requires a path" >&2; exit 2; }
      DAWNC="$2"; shift 2 ;;
    --dawnc=*)
      DAWNC="${1#--dawnc=}"; shift ;;
    *)
      echo "usage: $(basename "$0") [--dawnc <path>]" >&2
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
here="$root/scripts/rc-mode-contract"
cc_bin="${CC:-cc}"
known="$here/known-red.txt"

# an inherited flip spec would poison every baseline below
unset DAWN_RC_MODE_FLIPS

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail=0
known_hit=0

is_known() {
  [ -f "$known" ] || return 1
  # exact-token match; the ids carry `/` and `:` so no regex
  awk -v id="$1" '!/^[[:space:]]*#/ && $1 == id { found = 1 } END { exit !found }' "$known"
}

# verdict <id> <ok|bad> [detail...]
verdict() {
  local id="$1" state="$2"
  shift 2
  if [ "$state" = ok ]; then
    if is_known "$id"; then
      printf '  %-34s FIXED -- delete it from known-red.txt\n' "$id"
      fail=1
    else
      printf '  %-34s ok\n' "$id"
    fi
    return
  fi
  if is_known "$id"; then
    printf '  %-34s known-red\n' "$id"
    known_hit=$((known_hit + 1))
  else
    printf '  %-34s FAIL\n' "$id"
    if [ "$#" -gt 0 ]; then printf '%s\n' "$@" | sed -n '1,20p'; fi
    fail=1
  fi
}

# The sanitizer is the oracle here; a machine without it cannot render the
# verdicts this harness is for, and skipping them quietly would be a green
# that means nothing.
probe="$work/asan_probe"
printf 'int main(void){return 0;}\n' > "$probe.c"
if ! "$cc_bin" -fsanitize=address -o "$probe" "$probe.c" 2>/dev/null; then
  echo "error: $cc_bin cannot build with AddressSanitizer; this harness has no oracle without it" >&2
  exit 1
fi

java_bin=""
rc_use_embedded=0
compiler_jvm_opts=(-XX:-UsePerfData -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g)
if [ -z "$DAWNC" ]; then
  # Warm once and reuse the built JAR directly across worker processes so each
  # flip does not repeat launcher SHA-256 stamping and C2/G1 warmup.
  "$root/bin/dawn" --version > /dev/null
  java_bin="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn")"
  if python3 -B - "$root" <<'PY'
import importlib.util
from pathlib import Path
import sys

root = Path(sys.argv[1])
std_dir = root / "std"
embed_path = root / "selfhost" / "src" / "embed" / "stdsrc.dawn"
gen_path = root / "scripts" / "gen-stdsrc.py"
if not (std_dir / "modules.txt").is_file() or not embed_path.is_file() or not gen_path.is_file():
    sys.exit(1)
spec = importlib.util.spec_from_file_location("_rc_mode_gen_stdsrc", gen_path)
gen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gen)
gen.STD = std_dir
idx_text = (std_dir / "modules.txt").read_text(encoding="utf-8")
names = gen.index_names(idx_text)
files = ["modules.txt"] + [n + ".dawn" for n in names]
embed_text = embed_path.read_text(encoding="utf-8")
for fname in files:
    fpath = std_dir / fname
    if not fpath.is_file():
        sys.exit(1)
    snippet = f'name == "{fname}" {{\n    Some("{gen.esc(fpath.read_text(encoding="utf-8"))}")'
    if len(embed_text.split(snippet, 1)) != 2:
        sys.exit(1)
if len(embed_text.split(f'"{gen.esc(gen.moved_rows(names))}"', 1)) != 2:
    sys.exit(1)
PY
  then
    rc_use_embedded=1
  fi
fi

detect_cpus() {
  if command -v nproc > /dev/null 2>&1; then
    nproc
  elif command -v getconf > /dev/null 2>&1; then
    getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4
  else
    echo 4
  fi
}

if [ -n "${DAWN_RC_MODE_JOBS:-}" ]; then
  case "$DAWN_RC_MODE_JOBS" in
    ''|*[!0-9]*|0)
      echo "error: DAWN_RC_MODE_JOBS must be a positive integer, got '$DAWN_RC_MODE_JOBS'" >&2
      exit 2
      ;;
  esac
  rc_jobs="$DAWN_RC_MODE_JOBS"
else
  rc_jobs="$(detect_cpus)"
  if [ "$rc_jobs" -gt 8 ]; then
    rc_jobs=8
  fi
  if [ "$rc_jobs" -lt 1 ]; then
    rc_jobs=1
  fi
fi

if [ "${BASH_VERSINFO[0]:-0}" -gt 4 ] || \
    { [ "${BASH_VERSINFO[0]:-0}" -eq 4 ] && [ "${BASH_VERSINFO[1]:-0}" -ge 3 ]; }; then
  has_wait_n=1
else
  has_wait_n=0
fi

pool_pids=()

pool_wait_one() {
  while [ "${#pool_pids[@]}" -ge "$rc_jobs" ]; do
    if [ "$has_wait_n" = 1 ]; then
      wait -n 2>/dev/null || true
    else
      sleep 0.1
    fi
    local alive=() pid
    for pid in "${pool_pids[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then
        alive+=("$pid")
      fi
    done
    pool_pids=("${alive[@]}")
  done
}

pool_spawn() {
  local dir=$1
  shift
  mkdir -p "$dir"
  pool_wait_one
  (
    set +e
    ( set -euo pipefail; "$@" "$dir" )
    printf '%s\n' "$?" > "$dir/rc"
  ) &
  pool_pids+=("$!")
}

pool_drain() {
  local pid
  for pid in "${pool_pids[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  pool_pids=()
}

record_task_result() {
  local dir="$1" state="$2"
  shift 2
  printf '%s\n' "$state" > "$dir/state"
  : > "$dir/detail"
  if [ "$#" -gt 0 ]; then
    printf '%s\n' "$@" > "$dir/detail"
  fi
}

replay_verdict() {
  local dir="$1" id="$2"
  if [ ! -f "$dir/rc" ] || [ "$(cat "$dir/rc")" != 0 ] || [ ! -f "$dir/state" ]; then
    verdict "$id" bad "parallel worker crashed (rc=$(cat "$dir/rc" 2>/dev/null || echo missing))"
    return
  fi
  local state
  state="$(cat "$dir/state")"
  if [ "$state" = ok ]; then
    verdict "$id" ok
  elif [ -s "$dir/detail" ]; then
    verdict "$id" bad "$(cat "$dir/detail")"
  else
    verdict "$id" bad
  fi
}

# Precompile the shared ASan runtime object once with the exact same compiler
# flags so every program and coherent mutant links it without rebuilding
# dawn_rt.c on every cell.
rt_obj="$work/dawn_rt.o"
"$cc_bin" -std=c11 -g -O0 -fno-omit-frame-pointer -fwrapv -fexceptions \
  -fno-strict-aliasing -ffp-contract=off -fsanitize=address -pthread \
  -I "$root/runtime/c" -c "$root/runtime/c/dawn_rt.c" -o "$rt_obj"

# emit <out.c> [spec] <source.dawn> -> 0/rc, stderr in <out.c>.err
emit() {
  local out="$1" spec="${2:-}" src="$3"
  local rc=0
  if [ -n "$DAWNC" ]; then
    if [ -n "$spec" ]; then
      (
        export DAWN_RC_MODE_FLIPS="$spec"
        dawn_emitc "$root" "$DAWNC" "$src" -o "$out"
      ) >"$out.err" 2>&1 || rc=$?
    else
      dawn_emitc "$root" "$DAWNC" "$src" -o "$out" >"$out.err" 2>&1 || rc=$?
    fi
  elif [ "$rc_use_embedded" = 1 ]; then
    if [ -n "$spec" ]; then
      (
        unset DAWN_STD
        export DAWN_RC_MODE_FLIPS="$spec"
        "$java_bin" "${compiler_jvm_opts[@]}" \
          -jar "$root/build/dawn-selfhost.jar" __emitc "$src" -o "$out"
      ) >"$out.err" 2>&1 || rc=$?
    else
      (
        unset DAWN_STD
        "$java_bin" "${compiler_jvm_opts[@]}" \
          -jar "$root/build/dawn-selfhost.jar" __emitc "$src" -o "$out"
      ) >"$out.err" 2>&1 || rc=$?
    fi
  else
    if [ -n "$spec" ]; then
      (
        export DAWN_RC_MODE_FLIPS="$spec"
        DAWN_STD="$root/std" "$java_bin" "${compiler_jvm_opts[@]}" \
          -jar "$root/build/dawn-selfhost.jar" __emitc "$src" -o "$out"
      ) >"$out.err" 2>&1 || rc=$?
    else
      DAWN_STD="$root/std" "$java_bin" "${compiler_jvm_opts[@]}" \
        -jar "$root/build/dawn-selfhost.jar" __emitc "$src" -o "$out" >"$out.err" 2>&1 || rc=$?
    fi
  fi
  return "$rc"
}

# build_asan <c-file> <bin> -- flags are spike-native's asan leg: -O0 so a
# report names the Dawn function, the -f flags because they are correctness
# flags for this code generator, not tuning.
build_asan() {
  "$cc_bin" -std=c11 -g -O0 -fno-omit-frame-pointer -fwrapv -fexceptions \
    -fno-strict-aliasing -ffp-contract=off -fsanitize=address -pthread \
    -I "$root/runtime/c" \
    -o "$2" "$1" "$rt_obj" -lm >"$2.cc" 2>&1
}

# run_asan <bin> <stdout-file> <err-file>; echoes the exit code
run_asan() {
  local rc=0
  ASAN_OPTIONS=detect_leaks=1 "$1" >"$2" 2>"$3" </dev/null || rc=$?
  echo "$rc"
}

san_red() { grep -Eq 'ERROR: (Address|Leak)Sanitizer' "$1"; }

# ---------------------------------------------------------------- roster
# `<owner:name:arity:index> <program>` per line. Ratcheted both ways: a
# roster program must exist with its .expect, and every corpus .dawn must be
# on the roster -- a corpus that shrank must not look like one that never
# had the case (the effect-evidence lesson).
declare -A prog_of=()
sites=()
while read -r spec prog; do
  case "$spec" in ''|'#'*) continue ;; esac
  sites+=("$spec")
  prog_of["$spec"]="$prog"
  if [ ! -f "$here/$prog.dawn" ] || [ ! -f "$here/$prog.expect" ]; then
    echo "roster names $prog but $prog.dawn/.expect is not here" >&2
    exit 1
  fi
done < "$here/roster.txt"

for f in "$here"/*.dawn; do
  name="$(basename "$f" .dawn)"
  used=0
  for spec in "${sites[@]}"; do
    [ "${prog_of[$spec]}" = "$name" ] && used=1
  done
  if [ "$used" -eq 0 ]; then
    echo "corpus file $name.dawn is on nobody's roster line" >&2
    exit 1
  fi
done

# ---------------------------------------------------------------- clean
# every program once, no flips: the baseline C every mutant is compared
# against, and the positive control that the corpus itself is green
progs=()
for spec in "${sites[@]}"; do
  p="${prog_of[$spec]}"
  seen=0
  for q in "${progs[@]:-}"; do [ "$q" = "$p" ] && seen=1; done
  [ "$seen" -eq 0 ] && progs+=("$p")
done

run_clean_task() {
  local p="$1" dir="$2"
  if ! emit "$work/$p.c" "" "$here/$p.dawn"; then
    record_task_result "$dir" bad "$(cat "$work/$p.c.err")"
    return
  fi
  if ! build_asan "$work/$p.c" "$work/$p.clean"; then
    record_task_result "$dir" bad "$(cat "$work/$p.clean.cc")"
    return
  fi
  local rc
  rc="$(run_asan "$work/$p.clean" "$work/$p.clean.out" "$work/$p.clean.err2")"
  if [ "$rc" -ne 0 ] || san_red "$work/$p.clean.err2" ||
    ! diff -q "$here/$p.expect" "$work/$p.clean.out" >/dev/null; then
    record_task_result "$dir" bad "exit $rc" "$(head -15 "$work/$p.clean.err2")" \
      "$(diff -u "$here/$p.expect" "$work/$p.clean.out" 2>/dev/null | sed -n '1,10p')"
  else
    record_task_result "$dir" ok
  fi
}

run_identity_task() {
  local idp="$1" dir="$2"
  if emit "$work/identity.c" "zz/nowhere:absent:1:0=both" "$here/$idp.dawn" &&
    cmp -s "$work/$idp.c" "$work/identity.c"; then
    record_task_result "$dir" ok
  else
    record_task_result "$dir" bad "an unmatched flip changed the emitted C (or failed to emit)" \
      "$(head -5 "$work/identity.c.err" 2>/dev/null)"
  fi
}

run_parse_guard_task() {
  local idp="$1" dir="$2"
  if emit "$work/guard.c" "std/str:len:1:0=bogus" "$here/$idp.dawn"; then
    record_task_result "$dir" bad "a malformed spec was accepted"
  elif grep -q "DAWN_RC_MODE_FLIPS" "$work/guard.c.err"; then
    record_task_result "$dir" ok
  else
    record_task_result "$dir" bad "the compile failed, but not on the spec:" \
      "$(head -5 "$work/guard.c.err")"
  fi
}

run_half_flip_task() {
  local spec="$1" shape="$2" p="$3" dir="$4"
  local id="$spec=$shape"
  local tag
  tag="$(echo "$id" | tr '/:=' '___')"
  if ! emit "$work/$tag.c" "$id" "$here/$p.dawn"; then
    # a compile-time red counts only when it is the contract assertion or
    # the balance oracle speaking, not some unrelated crash
    if grep -Eq "rc: (mode contract disagrees|unbalanced)" "$work/$tag.c.err"; then
      record_task_result "$dir" ok
    else
      record_task_result "$dir" bad "emit failed, but not on the rc balance check:" \
        "$(head -5 "$work/$tag.c.err")"
    fi
    return
  fi
  if cmp -s "$work/$p.c" "$work/$tag.c"; then
    record_task_result "$dir" bad "the flip produced byte-identical C: the mutation never engaged"
    return
  fi
  if ! build_asan "$work/$tag.c" "$work/$tag.bin"; then
    # a mutant that breaks the C build is caught, if noisily
    record_task_result "$dir" ok
    return
  fi
  local rc
  rc="$(run_asan "$work/$tag.bin" "$work/$tag.out" "$work/$tag.err2")"
  if san_red "$work/$tag.err2" || [ "$rc" -ne 0 ] ||
    ! diff -q "$here/$p.expect" "$work/$tag.out" >/dev/null; then
    record_task_result "$dir" ok
  else
    record_task_result "$dir" bad "the mutant SURVIVED: no oracle went red"
  fi
}

run_both_flip_task() {
  local spec="$1" p="$2" dir="$3"
  local id="$spec=both"
  local tag
  tag="$(echo "$id" | tr '/:=' '___')"
  if ! emit "$work/$tag.c" "$id" "$here/$p.dawn"; then
    record_task_result "$dir" bad "$(head -3 "$work/$tag.c.err")"
    return
  fi
  if cmp -s "$work/$p.c" "$work/$tag.c"; then
    record_task_result "$dir" bad "the coherent flip produced byte-identical C: it never engaged"
    return
  fi
  if ! build_asan "$work/$tag.c" "$work/$tag.bin"; then
    record_task_result "$dir" bad "$(cat "$work/$tag.bin.cc")"
    return
  fi
  local rc
  rc="$(run_asan "$work/$tag.bin" "$work/$tag.out" "$work/$tag.err2")"
  if [ "$rc" -eq 0 ] && ! san_red "$work/$tag.err2" &&
    diff -q "$here/$p.expect" "$work/$tag.out" >/dev/null; then
    record_task_result "$dir" ok
  else
    record_task_result "$dir" bad "exit $rc" "$(head -15 "$work/$tag.err2")" \
      "$(diff -u "$here/$p.expect" "$work/$tag.out" 2>/dev/null | sed -n '1,10p')"
  fi
}

tasks_dir="$work/tasks"
idp="${progs[0]}"

# Wave 1: all clean baseline programs (producing $work/$p.c) + parse-guard.
for p in "${progs[@]}"; do
  pool_spawn "$tasks_dir/clean-$p" run_clean_task "$p"
done
pool_spawn "$tasks_dir/parse-guard" run_parse_guard_task "$idp"
pool_drain

for p in "${progs[@]}"; do
  replay_verdict "$tasks_dir/clean-$p" "$p:clean"
done

# Wave 2: identity + all matrix cells (schedule coherent `both` flips first as
# they compile and execute ASan binaries; replay every verdict in roster order).
for spec in "${sites[@]}"; do
  p="${prog_of[$spec]}"
  tag="$(echo "$spec=both" | tr '/:=' '___')"
  pool_spawn "$tasks_dir/cell-$tag" run_both_flip_task "$spec" "$p"
done
pool_spawn "$tasks_dir/identity" run_identity_task "$idp"
for spec in "${sites[@]}"; do
  p="${prog_of[$spec]}"
  for shape in callsite callee; do
    tag="$(echo "$spec=$shape" | tr '/:=' '___')"
    pool_spawn "$tasks_dir/cell-$tag" run_half_flip_task "$spec" "$shape" "$p"
  done
done
pool_drain

replay_verdict "$tasks_dir/identity" "identity"
replay_verdict "$tasks_dir/parse-guard" "parse-guard"

for spec in "${sites[@]}"; do
  for shape in callsite callee both; do
    id="$spec=$shape"
    tag="$(echo "$id" | tr '/:=' '___')"
    replay_verdict "$tasks_dir/cell-$tag" "$id"
  done
done

# a known-red entry that matched nothing this run names a check that no
# longer exists; that is the other jaw of the ratchet
if [ -f "$known" ]; then
  while read -r id _; do
    case "$id" in ''|'#'*) continue ;; esac
    found=0
    for spec in "${sites[@]}"; do
      [ "$id" = "$spec=both" ] && found=1
    done
    if [ "$found" -eq 0 ]; then
      echo "known-red.txt names $id, which is not a check this harness runs" >&2
      fail=1
    fi
  done < "$known"
fi

echo
if [ "$fail" -ne 0 ]; then
  echo "rc-mode-contract: FAIL"
  exit 1
fi
echo "rc-mode-contract: ok ($known_hit known-red)"
