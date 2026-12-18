#!/usr/bin/env bash
# The atomic-manifest-write contract: what `io.atomic_write_file` promises, the
# host failure at every step it has to survive, and a live mutant per promise.
#
#   ./scripts/atomic-write-contract/run.sh
#   ./scripts/atomic-write-contract/run.sh --dawnc <native dawnc>
#
# `expected.txt` and `callsites-expected.txt` are hand-written and there is no
# `--record`: they say what the promises are, which is a thing a run cannot be
# asked. Change the probes and edit both files to match.
#
# Three kinds of check live here, and they answer different questions:
#
#   contract    -- the probe's output on both backends against one golden file.
#                  Also the JVM/native agreement check: the two are compared to
#                  each other, so a backend that drifts fails here and not in
#                  whoever notices later.
#   injection   -- a failure forced at one step (create, write, close, read-back,
#                  permission, replace) with the same two assertions every time:
#                  the destination still holds what it held, and no staging file
#                  is left behind. Two of the six are real host failures rather
#                  than injected ones (an unwritable directory, and a directory
#                  where the destination should be), which is better evidence
#                  and is used wherever the host can be made to produce it.
#   mutant      -- one promise removed from std/io.dawn. Each must compile and
#                  run, and each must turn *one named* assertion red. A mutant
#                  that stays green means the assertion above it is decoration,
#                  which is the failure mode this whole directory exists for.
#
# The permission assertion deliberately does not come from the probe. It is read
# with `stat` after the fact, so the thing under test is not also the witness.
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/atomic-write-contract"
cc_bin="${CC:-cc}"

dawnc="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      shift
      ;;
    *)
      echo "usage: run.sh [--dawnc <native dawnc>]" >&2
      exit 2
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
fi

work="$(mktemp -d)"
# The fixtures include directories with the write bit off; put it back before
# the recursive delete, or the trap fails and takes the exit status with it.
trap 'chmod -R u+rwX "$work" 2>/dev/null || true; rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

default_jobs() {
  python3 - <<'PY'
import os
try:
    n = len(os.sched_getaffinity(0))
except AttributeError:
    n = os.cpu_count() or 1
print(max(1, min(4, n)))
PY
}

jobs="${DAWN_ATOMIC_WRITE_JOBS:-$(default_jobs)}"
case "$jobs" in
  ''|*[!0-9]*|0) fail "invalid DAWN_ATOMIC_WRITE_JOBS: $jobs (must be a positive integer)" ;;
esac

# Root ignores the permission bits two of the checks are built on, and a check
# that cannot fail is worse than no check. Say so rather than skipping quietly.
if [ "$(id -u)" = 0 ]; then
  fail "this contract must not run as root: the unwritable-directory cases cannot fail for root"
fi

# Bounded parallel pool: launches each task function in a subshell, caps live
# workers to `$jobs`, and replays stdout/stderr in original submission order.
pool_pids=()
pool_ids=()
pool_running=0

pool_reset() {
  pool_pids=()
  pool_ids=()
  pool_running=0
}

pool_submit() { # id, cmd...
  local id="$1"
  shift
  pool_ids+=("$id")
  if [ "$jobs" -le 1 ]; then
    set +e
    "$@" > "$work/pool-$id.out" 2> "$work/pool-$id.err"
    echo "$?" > "$work/pool-$id.rc"
    set -e
    return 0
  fi
  (
    set +e
    "$@" > "$work/pool-$id.out" 2> "$work/pool-$id.err"
    echo "$?" > "$work/pool-$id.rc"
  ) &
  pool_pids+=($!)
  pool_running=$((pool_running + 1))
  if [ "$pool_running" -ge "$jobs" ]; then
    wait -n || true
    pool_running=$((pool_running - 1))
  fi
}

pool_wait_all() {
  local pid
  for pid in "${pool_pids[@]}"; do
    wait "$pid" || true
  done
  pool_pids=()
  pool_running=0
}

pool_replay() { # id...
  local id rc
  for id in "$@"; do
    rc="$(cat "$work/pool-$id.rc" 2>/dev/null || echo 1)"
    if [ "$rc" -ne 0 ]; then
      cat "$work/pool-$id.err" >&2 || true
      exit "$rc"
    fi
    cat "$work/pool-$id.out"
  done
}

# ---------------------------------------------------------------- fixtures

prepare() { # dir -- the full fixture probe.dawn expects
  local d="$1"
  rm -rf "$d"
  mkdir -p "$d"/a "$d"/b "$d"/c "$d"/d/target.toml "$d"/e/.dawn-atomic.tmp "$d"/f "$d"/g
  printf 'old\n' > "$d/a/target.toml"
  chmod 640 "$d/a/target.toml"
  printf 'secret\n' > "$d/b/secret.txt"
  ln -s secret.txt "$d/b/link.toml"
  printf 'old\n' > "$d/c/hard.toml"
  ln "$d/c/hard.toml" "$d/c/hard.other"
  printf 'old\n' > "$d/e/target.toml"
  # f: the one shape where staging fails and a plain overwrite would not --
  # the directory refuses new entries while the file itself is writable.
  printf 'old\n' > "$d/f/target.toml"
  chmod 666 "$d/f/target.toml"
  chmod 500 "$d/f"
}

prepare_inject() { # dir -- one replaceable file and nothing else
  local d="$1"
  rm -rf "$d"
  mkdir -p "$d"
  printf 'old\n' > "$d/target.toml"
}

prepare_inject_dir_target() { # dir -- the destination is a directory
  local d="$1"
  rm -rf "$d"
  mkdir -p "$d/target.toml"
}

prepare_inject_readonly() { # dir -- unwritable directory, writable file
  local d="$1"
  rm -rf "$d"
  mkdir -p "$d"
  printf 'old\n' > "$d/target.toml"
  chmod 666 "$d/target.toml"
  chmod 500 "$d"
}

# ---------------------------------------------------------------- toolchain

# A copy of std the caller may edit. Every mutant and every injection is one of
# these: the primitive under test is std source, so a mutant is a source edit
# and `--std` is how a compile is pointed at it.
fork_std() { # dst
  rm -rf "$1"
  mkdir -p "$(dirname "$1")"
  cp -r "$root/std" "$1"
}

# Apply one registered mutation to a private tree (its std at <tree>/std), or
# fail. An anchor that no longer matches is the way a mutant quietly stops
# mutating, so it is an error and not a no-op (scripts/intrinsic-parity.py's
# note says the same thing about greps). The anchors live in mutate.py, where
# mutation-anchor-preflight.py proves each one matches exactly once before any
# build, not only when this contract runs.
mutate() { # mutation, tree-root
  python3 "$here/mutate.py" "$1" "$2"
}

append_std() { # stddir, text
  printf '\n%s\n' "$2" >> "$1/io.dawn"
}

run_dawn_c1() {
  if [ "$use_direct_jar" -eq 1 ]; then
    "$JAVA_BIN" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 \
      -jar "$root/build/dawn-selfhost.jar" "$@"
  else
    "$root/bin/dawn" "$@"
  fi
}

run_jvm() { # stddir, cwd, probe, out
  if [ -n "$dawnc" ]; then
    ( cd "$2" && "$dawnc" run -O0 --std "$1" "$3" ) > "$4" 2> "$4.err"
  else
    ( cd "$2" && run_dawn_c1 run --std "$1" "$3" ) > "$4" 2> "$4.err"
  fi
}

build_native() { # stddir, rtdir, probe, outbin
  local stddir="$1" rtdir="$2" probe="$3" outbin="$4"
  if [ -n "$dawnc" ]; then
    "$dawnc" emitc --std "$stddir" "$probe" -o "$outbin.c" > "$outbin.emit" 2>&1 ||
      { cat "$outbin.emit" >&2; fail "native emit failed for $probe"; }
  else
    run_dawn_c1 __emitc --std "$stddir" "$probe" -o "$outbin.c" > "$outbin.emit" 2>&1 ||
      { cat "$outbin.emit" >&2; fail "native emit failed for $probe"; }
  fi
  local rt_input="$rtdir/dawn_rt.c"
  if [ "$rtdir" = "$root/runtime/c" ] && [ -f "$work/dawn_rt.o" ]; then
    rt_input="$work/dawn_rt.o"
  fi
  "$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    -Wall -Wextra -Werror -Wno-unused-variable -Wno-unused-but-set-variable \
    -Wno-unused-parameter -Wno-unused-label -Wno-parentheses-equality -I "$rtdir" \
    -o "$outbin" "$outbin.c" "$rt_input" -lm > "$outbin.cc" 2>&1 ||
    { cat "$outbin.cc" >&2; fail "native compile failed for $probe"; }
}

# ---------------------------------------------------------------- contract

JAVA_BIN=""
use_direct_jar=0
if [ -n "$dawnc" ]; then
  "$dawnc" --version > /dev/null
  "$cc_bin" -std=c11 -Wno-parentheses-equality -O0 -fwrapv -fexceptions \
    -fno-strict-aliasing -ffp-contract=off -pthread -I "$root/runtime/c" \
    -c -o "$work/dawn_rt_o0.o" "$root/runtime/c/dawn_rt.c" > "$work/dawn_rt_o0.cc" 2>&1 ||
    { cat "$work/dawn_rt_o0.cc" >&2; fail "native runtime -O0 precompile failed"; }
else
  "$root/bin/dawn" --version > /dev/null
  if [ -f "$root/build/dawn-selfhost.jar" ]; then
    JAVA_BIN="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn" --version 2>/dev/null || true)"
    if [ -n "$JAVA_BIN" ] && [ -x "$JAVA_BIN" ]; then
      use_direct_jar=1
    fi
  fi
  if [ -z "$JAVA_BIN" ]; then
    JAVA_BIN="${JAVA_HOME:+$JAVA_HOME/bin/}java"
    command -v "$JAVA_BIN" > /dev/null || JAVA_BIN=java
  fi
fi

# Precompile the untouched C runtime once with the exact flags used by
# build_native; mutated runtime cases (close injection) compile their own copy.
"$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
  -Wall -Wextra -Werror -Wno-unused-variable -Wno-unused-but-set-variable \
  -Wno-unused-parameter -Wno-unused-label -Wno-parentheses-equality -I "$root/runtime/c" \
  -c -o "$work/dawn_rt.o" "$root/runtime/c/dawn_rt.c" > "$work/dawn_rt.cc" 2>&1 ||
  { cat "$work/dawn_rt.cc" >&2; fail "native runtime precompile failed"; }

task_contract_jvm() {
  prepare "$work/jvm-cwd"
  run_jvm "$root/std" "$work/jvm-cwd" "$here/probe.dawn" "$work/jvm.out" ||
    { cat "$work/jvm.out.err" >&2; fail "JVM probe did not compile and run"; }
  cmp -s "$here/expected.txt" "$work/jvm.out" || {
    diff -u "$here/expected.txt" "$work/jvm.out" >&2 || true
    fail "JVM behaviour differs from the contract"
  }
  echo "PASS  JVM contract"
}

task_contract_native() {
  build_native "$root/std" "$root/runtime/c" "$here/probe.dawn" "$work/probe"
  prepare "$work/native-cwd"
  ( cd "$work/native-cwd" && "$work/probe" ) > "$work/native.out" 2> "$work/native.err" ||
    { cat "$work/native.err" >&2; fail "native probe did not run"; }
  cmp -s "$here/expected.txt" "$work/native.out" || {
    diff -u "$here/expected.txt" "$work/native.out" >&2 || true
    fail "native behaviour differs from the contract"
  }
  echo "PASS  native contract"
}

task_build_race() {
  build_native "$root/std" "$root/runtime/c" "$here/inject_probe.dawn" "$work/probe-race"
}

# ---------------------------------------------------------------- injections

# Every injection asserts the same two things about the destination, whatever
# the step that failed and whatever it was called.
# The fifth argument is whether this step's message names the staging file --
# the randomly named one the caller never created. It is pinned per step rather
# than asserted uniformly, because the two steps that still do differ from the
# one that was fixed: `create` used to report *nothing but* the staging name,
# while `replace` reports it alongside the destination and the reason. Only the
# first was rewritten (io.atomic_write_staging_failed). Pinning the rest as
# `yes` keeps the gap in the gate's face instead of exempting it: whoever fixes
# `replace` gets a red here and updates the line, and nobody can quietly
# reintroduce the leak in a step that reads `no`.
expect_inject() { # label, expected-result, expected-content, out, names-staging
  local label="$1" want="$2" content="$3" out="$4" staging="${5:-no}"
  grep -qx "result = $want" "$out" || { cat "$out" >&2; fail "$label: result was not '$want'"; }
  grep -qx "content = $content" "$out" ||
    { cat "$out" >&2; fail "$label: the destination did not survive unchanged"; }
  grep -qx 'entries = \["target.toml"\]' "$out" ||
    { cat "$out" >&2; fail "$label: a staging file was left behind"; }
  grep -qx "message-names-staging = $staging" "$out" ||
    { cat "$out" >&2; fail "$label: expected message-names-staging = $staging"; }
  echo "PASS  injection: $label"
}

inject_helper='## Injected by scripts/atomic-write-contract.
fn inject_fault(step: String) -> Result[Unit, ForeignError] !Fs =
  Err(ForeignError { kind = "inject." ++ step, message = "injected", cause = None })

fn inject_bytes_fault(step: String) -> Result[Bytes, ForeignError] !Fs =
  Err(ForeignError { kind = "inject." ++ step, message = "injected", cause = None })'

# 1. create -- a real host failure: the directory takes no new entries. Nothing
#    is injected, and an unguarded implementation would still succeed here by
#    writing the destination directly, which is what mutant 1 does.
task_inj_create() {
  prepare_inject_readonly "$work/inj-create"
  run_jvm "$root/std" "$work/inj-create" "$here/inject_probe.dawn" "$work/inj-create.out" ||
    { cat "$work/inj-create.out.err" >&2; fail "create injection did not run"; }
  expect_inject "create (unwritable directory)" io.atomic_write_staging_failed old \
    "$work/inj-create.out"
}

# 2. write
task_inj_write() {
  fork_std "$work/tree-inj-write/std"
  mutate inject-write "$work/tree-inj-write"
  append_std "$work/tree-inj-write/std" "$inject_helper"
  prepare_inject "$work/inj-write"
  run_jvm "$work/tree-inj-write/std" "$work/inj-write" "$here/inject_probe.dawn" "$work/inj-write.out" ||
    { cat "$work/inj-write.out.err" >&2; fail "write injection did not compile and run"; }
  expect_inject write inject.write old "$work/inj-write.out"
}

# 3. close -- the one step with no seam in Dawn: `write_file` is open, write and
#    close in a single host call, so the failure is injected in the C runtime,
#    after the bytes are already on disk. Native only, and that is the honest
#    coverage: on the JVM the same failure comes back from `Files.write` as the
#    IOException the write injection above already stands for.
task_inj_close() {
  mkdir -p "$work/tree-inj-close/runtime/c"
  cp "$root/runtime/c/dawn_rt.c" "$root/runtime/c/dawn_rt.h" "$work/tree-inj-close/runtime/c/"
  mutate inject-close "$work/tree-inj-close"
  build_native "$root/std" "$work/tree-inj-close/runtime/c" "$here/inject_probe.dawn" "$work/inj-close-bin"
  prepare_inject "$work/inj-close"
  ( cd "$work/inj-close" && "$work/inj-close-bin" ) > "$work/inj-close.out" 2>&1 ||
    { cat "$work/inj-close.out" >&2; fail "close injection did not run"; }
  expect_inject "close (native runtime)" err old "$work/inj-close.out"
}

# 4. read-back, both halves: the read itself failing, and the read succeeding
#    with bytes that are not the ones asked for.
task_inj_readback() {
  fork_std "$work/tree-inj-readback/std"
  mutate inject-readback "$work/tree-inj-readback"
  append_std "$work/tree-inj-readback/std" "$inject_helper"
  prepare_inject "$work/inj-readback"
  run_jvm "$work/tree-inj-readback/std" "$work/inj-readback" "$here/inject_probe.dawn" \
    "$work/inj-readback.out" ||
    { cat "$work/inj-readback.out.err" >&2; fail "readback injection did not compile and run"; }
  expect_inject read-back inject.readback old "$work/inj-readback.out"
}

# The corrupting writer. This is the only injection whose expected result is a
# kind std mints rather than one it was handed: the write reported success and
# the check is what caught it. Mutant 3 is this same std with the check removed.
task_inj_corrupt() {
  fork_std "$work/tree-inj-corrupt/std"
  mutate inject-corrupt-write "$work/tree-inj-corrupt"
  prepare_inject "$work/inj-corrupt"
  run_jvm "$work/tree-inj-corrupt/std" "$work/inj-corrupt" "$here/inject_probe.dawn" \
    "$work/inj-corrupt.out" ||
    { cat "$work/inj-corrupt.out.err" >&2; fail "corrupt-write injection did not compile and run"; }
  expect_inject "read-back validate (corrupting writer)" io.atomic_write_verify_failed old \
    "$work/inj-corrupt.out"
}

# 5. permission
task_inj_perm() {
  fork_std "$work/tree-inj-perm/std"
  mutate inject-permission "$work/tree-inj-perm"
  append_std "$work/tree-inj-perm/std" "$inject_helper"
  prepare_inject "$work/inj-perm"
  run_jvm "$work/tree-inj-perm/std" "$work/inj-perm" "$here/inject_probe.dawn" "$work/inj-perm.out" ||
    { cat "$work/inj-perm.out.err" >&2; fail "permission injection did not compile and run"; }
  expect_inject permission inject.permission old "$work/inj-perm.out"
}

# 6. replace -- a real host failure again: a rename onto a directory is refused.
#    The destination is a directory here, so `content` reads as unreadable; what
#    is being asserted is that it is still a directory afterwards.
task_inj_replace() {
  prepare_inject_dir_target "$work/inj-replace"
  run_jvm "$root/std" "$work/inj-replace" "$here/inject_probe.dawn" "$work/inj-replace.out" ||
    { cat "$work/inj-replace.out.err" >&2; fail "replace injection did not run"; }
  # JVM `Files.move` formats `FileSystemException` with both source (staging)
  # and destination paths, so JVM mode pins `yes`; native `rename(2)` reports
  # only `strerror(errno)` and never leaks the staging path, so native mode
  # pins `no` (preventing any regression into leaking staging filenames).
  local replace_names_staging=yes
  if [ -n "$dawnc" ]; then
    replace_names_staging=no
  fi
  expect_inject "replace (destination is a directory)" err "<unreadable>" \
    "$work/inj-replace.out" "$replace_names_staging"
  [ -d "$work/inj-replace/target.toml" ] || fail "replace injection: the destination stopped being a directory"
}

# ---------------------------------------------------------------- mutants

# Each mutant names the single assertion it must turn red. `expect_red` insists
# on both halves: the run has to happen (a mutant that fails to compile proves
# nothing), and the named line has to have moved.
expect_red() { # label, out, assertion-line
  if cmp -s "$here/expected.txt" "$2"; then
    fail "$1 mutant stayed green"
  fi
  if grep -qx "$3" "$2"; then
    diff -u "$here/expected.txt" "$2" >&2 || true
    fail "$1 mutant did not move its owning assertion: $3"
  fi
  local moved
  moved="$(diff "$here/expected.txt" "$2" | grep -c '^>' || true)"
  echo "PASS  mutant: $1 (owning assertion '$3' turned red; $moved line(s) moved)"
}

mutant_run() { # name, stddir
  local name="$1" stddir="$2"
  prepare "$work/cwd-$name"
  run_jvm "$stddir" "$work/cwd-$name" "$here/probe.dawn" "$work/mutant-$name.out" ||
    { cat "$work/mutant-$name.out.err" >&2; fail "$name mutant did not compile and run"; }
}

# 1. the rejected option B: fall back to writing the destination directly when
#    staging fails. Only visible where staging can fail and a direct write
#    cannot, which is the unwritable directory holding a writable file.
task_m1() {
  fork_std "$work/tree-m1/std"
  mutate direct-fallback "$work/tree-m1"
  mutant_run m1 "$work/tree-m1/std"
  expect_red "direct-write fallback" "$work/mutant-m1.out" 'readonly dir content = old'
}

# 2. a staging name spelled here instead of claimed from the host. Visible
#    because something is already sitting on that name.
task_m2() {
  fork_std "$work/tree-m2/std"
  mutate fixed-temp-name "$work/tree-m2"
  append_std "$work/tree-m2/std" '## Injected by scripts/atomic-write-contract.
fn fixed_temp(dir: String) -> Result[String, ForeignError] !Fs = Ok(dir ++ "/.dawn-atomic.tmp")'
  mutant_run m2 "$work/tree-m2/std"
  expect_red "fixed staging name" "$work/mutant-m2.out" 'squat content = new'
}

# 3. the read-back check removed. Layered on the corrupting writer, because a
#    check for something that never happens is invisible either way -- which is
#    itself the reason the injection above exists.
task_m3() {
  fork_std "$work/tree-m3/std"
  mutate skip-verify "$work/tree-m3"
  prepare_inject "$work/cwd-m3"
  run_jvm "$work/tree-m3/std" "$work/cwd-m3" "$here/inject_probe.dawn" "$work/mutant-m3.out" ||
    { cat "$work/mutant-m3.out.err" >&2; fail "skip-verify mutant did not compile and run"; }
  if grep -qx 'result = io.atomic_write_verify_failed' "$work/mutant-m3.out"; then
    fail "skip-verify mutant stayed green"
  fi
  if grep -qx 'content = old' "$work/mutant-m3.out"; then
    cat "$work/mutant-m3.out" >&2
    fail "skip-verify mutant did not publish the corrupted bytes"
  fi
  echo "PASS  mutant: skipped read-back (owning assertion 'result = io.atomic_write_verify_failed' turned red)"
}

# 4. delete the destination before renaming over it. The window is only
#    observable when the rename that follows fails, so the destination here is a
#    directory: refused by rename, but removable by delete.
task_m4() {
  fork_std "$work/tree-m4/std"
  mutate delete-before-rename "$work/tree-m4"
  append_std "$work/tree-m4/std" '## Injected by scripts/atomic-write-contract.
fn rename_after_delete(tmp: String, path: String) -> Result[Unit, ForeignError] !Fs = {
  let _ = delete(path)
  rename(tmp, path)
}'
  mutant_run m4 "$work/tree-m4/std"
  expect_red "delete before rename" "$work/mutant-m4.out" 'dir target is dir = true'
}

# 5. follow the symlink instead of refusing it.
task_m5() {
  fork_std "$work/tree-m5/std"
  mutate follow-symlink "$work/tree-m5"
  mutant_run m5 "$work/tree-m5/std"
  expect_red "followed symlink" "$work/mutant-m5.out" 'symlink still link = true'
}

# 6. leave the staging file behind on failure.
task_m6() {
  fork_std "$work/tree-m6/std"
  mutate no-cleanup "$work/tree-m6"
  mutant_run m6 "$work/tree-m6/std"
  expect_red "staging file not cleaned up" "$work/mutant-m6.out" 'dir target entries = \["target.toml"\]'
}

# 7. do not carry the destination's permissions over. The probe cannot see this
#    at all -- the witness is `stat`, from outside.
task_m7() {
  fork_std "$work/tree-m7/std"
  mutate no-permission-copy "$work/tree-m7"
  mutant_run m7 "$work/tree-m7/std"
  cmp -s "$here/expected.txt" "$work/mutant-m7.out" ||
    fail "no-permission-copy mutant changed the probe's output, so the stat witness is not what caught it"
  local after
  after="$(stat -c '%a' "$work/cwd-m7/a/target.toml")"
  if [ "$after" = 640 ]; then
    fail "no-permission-copy mutant stayed green: mode is still 640"
  fi
  echo "PASS  mutant: permissions not carried over (owning assertion 'stat a/target.toml = 640' turned red, saw $after)"
}

# 8. the staging failure passed through as the host worded it -- which is what
#    this function did until the message was re-attributed to the directory.
#    Its witness is the message and not the kind: a mutant that renamed the kind
#    but still leaked the staging path would be caught by the line above it, and
#    an assertion two mutants can redden is owned by neither.
task_m8() {
  fork_std "$work/tree-m8/std"
  mutate staging-message-passthrough "$work/tree-m8"
  mutant_run m8 "$work/tree-m8/std"
  expect_red "staging message passed through" "$work/mutant-m8.out" \
    'readonly dir names staging = no'
}

# ---------------------------------------------------------------- call sites
#
# Everything above tests the primitive. None of it can tell whether anything
# calls it: every mutant so far edits std/io.dawn, and a `dawn add` that still
# wrote its manifest with `io.write_file` would leave all seven green. The two
# writers TOOL-13 was raised for are compiler source, so the mutants here are
# private selfhost JARs -- the same harness the target-classpath contract uses,
# ~5s a build.
#
# The fixture is mutant 1's shape for mutant 1's reason: a directory that
# refuses new entries while the file inside it stays writable is the one place
# where staging fails and a plain overwrite would have succeeded. So "the
# command failed and the old bytes are still there" is precisely what a call
# site that regressed to `io.write_file` cannot produce -- and the writable
# half of each pair is there so that a mutant which merely broke the command
# cannot be mistaken for one that lost atomicity.
#
# Maven resolution is real but offline: a fixture repository under file:// with
# one empty jar, since `dawn lock` reaches its write only after a fetch and the
# fetch's contents are nothing this contract is about.

cs="$work/callsites"
mkdir -p "$cs/repo/fixture/dep/1"
python3 - "$cs/repo/fixture/dep/1/dep-1.jar" <<'PY'
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("META-INF/MANIFEST.MF", "Manifest-Version: 1.0\n")
PY
cat > "$cs/repo/fixture/dep/1/dep-1.pom" <<'EOF'
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <groupId>fixture</groupId>
  <artifactId>dep</artifactId>
  <version>1</version>
</project>
EOF

# The lock is seeded with a hash that is deliberately not the jar's, so that a
# successful rewrite is visible as a change. `dawn lock` without --check does
# not read it first, so this is stale rather than invalid.
cs_project() { # dir, dir-mode
  local d="$1" mode="$2"
  rm -rf "$d"
  mkdir -p "$d/src"
  cat > "$d/dawn.toml" <<'EOF'
schema = 1
name = "fixture_app"

[java-deps]
dep = "fixture:dep:1"
EOF
  printf 'pub fn main() -> Unit !io = ()\n' > "$d/src/main.dawn"
  printf 'schema 1\ncoord fixture:dep:1\nartifact %064d  dep-1.jar\n' 0 > "$d/dawn.lock"
  chmod 666 "$d/dawn.toml" "$d/dawn.lock"
  chmod "$mode" "$d"
}

cs_state() { # file, reference
  if cmp -s "$1" "$2"; then echo old; else echo new; fi
}

cs_entries() { # dir
  ( cd "$1" && find . -mindepth 1 -maxdepth 1 -printf '%f\n' | sort |
      sed 's/^/"/; s/$/"/' | paste -sd, - | sed 's/,/, /g; s/^/[/; s/$/]/' )
}

cs_run() { # pdir, jar-or-bin, args...
  local pdir="$1" jar="$2"
  shift 2
  if [ -n "$dawnc" ]; then
    if env "DAWN_PKG_CACHE=$pdir/pkg" "$jar" "$@" > "$pdir/last.out" 2> "$pdir/last.err"; then
      echo ok
    else
      echo err
    fi
  elif env "DAWN_MAVEN_MIRROR=file://$cs/repo" "COURSIER_CACHE=$pdir/coursier" \
      "DAWN_PKG_CACHE=$pdir/pkg" "DAWN_SELFHOST_CP=" \
      "$JAVA_BIN" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 \
      -jar "$jar" "$@" > "$pdir/last.out" 2> "$pdir/last.err"; then
    echo ok
  else
    echo err
  fi
}

# One probe, four scenarios (or the two dawn add scenarios under --dawnc),
# run against whichever compiler it is handed.
cs_probe() { # jar-or-bin, out, pdir
  local jar="$1" out="$2" pdir="$3" r
  mkdir -p "$pdir"
  : > "$out"

  cs_project "$pdir/add-ro" 500
  r="$(cs_run "$pdir" "$jar" add org.example:thing:1.2.3 --dir "$pdir/add-ro")"
  chmod 700 "$pdir/add-ro"
  {
    echo "add readonly result = $r"
    echo "add readonly manifest = $(cs_state "$pdir/add-ro/dawn.toml" "$cs/manifest.ref")"
    echo "add readonly entries = $(cs_entries "$pdir/add-ro")"
  } >> "$out"

  cs_project "$pdir/add-rw" 700
  r="$(cs_run "$pdir" "$jar" add org.example:thing:1.2.3 --dir "$pdir/add-rw")"
  {
    echo "add writable result = $r"
    echo "add writable manifest = $(cs_state "$pdir/add-rw/dawn.toml" "$cs/manifest.ref")"
    echo "add writable manifest has thing = $(
      grep -Fq 'org.example:thing:1.2.3' "$pdir/add-rw/dawn.toml" && echo true || echo false)"
  } >> "$out"

  if [ -n "$dawnc" ]; then
    return 0
  fi

  cs_project "$pdir/lock-ro" 500
  r="$(cs_run "$pdir" "$jar" lock "$pdir/lock-ro")"
  chmod 700 "$pdir/lock-ro"
  {
    echo "lock readonly result = $r"
    echo "lock readonly lockfile = $(cs_state "$pdir/lock-ro/dawn.lock" "$cs/lock.ref")"
    echo "lock readonly entries = $(cs_entries "$pdir/lock-ro")"
  } >> "$out"

  cs_project "$pdir/lock-rw" 700
  r="$(cs_run "$pdir" "$jar" lock "$pdir/lock-rw")"
  {
    echo "lock writable result = $r"
    echo "lock writable lockfile = $(cs_state "$pdir/lock-rw/dawn.lock" "$cs/lock.ref")"
    echo "lock writable lockfile has coord = $(
      grep -Fq 'coord fixture:dep:1' "$pdir/lock-rw/dawn.lock" && echo true || echo false)"
  } >> "$out"
}

# The reference copies the probe compares against: what a project holds before
# any command has touched it.
cs_project "$cs/ref" 700
cp "$cs/ref/dawn.toml" "$cs/manifest.ref"
cp "$cs/ref/dawn.lock" "$cs/lock.ref"

# A private compiler built from a copy of selfhost, optionally with one call
# site put back the way it was. The baseline is built the same way as the
# mutants so that the only difference between the two runs is the mutation.
cs_build() { # name: baseline, or a registered call-site mutation
  local name="$1"
  local dir="$cs/build-$name"
  rm -rf "$dir"
  mkdir -p "$dir"
  cp -R "$root/selfhost" "$dir/selfhost"
  cp -R "$root/compiler-plan" "$dir/compiler-plan"
  ln -s "$root/packages" "$dir/packages"
  [ "$name" = baseline ] || mutate "$name" "$dir"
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
        > "$dir/build.out" 2> "$dir/build.err"; then
      cat "$dir/build.out" "$dir/build.err" >&2
      fail "$name private native driver did not emit C"
    fi
    if ! python3 - "$c_dir" "$root/runtime/c" "$work/dawn_rt_o0.o" "$dir/dawnc" \
        >> "$dir/build.out" 2>> "$dir/build.err" <<'PY'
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

with tempfile.TemporaryDirectory(prefix="dawn-atomic-cc-") as objdir:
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
      cat "$dir/build.out" "$dir/build.err" >&2
      fail "$name private native driver did not compile"
    fi
    rm -rf "$c_dir"
    CS_JAR="$dir/dawnc"
    return
  fi
  if ! DAWN_SELFHOST_CP="" run_dawn_c1 build "$dir/selfhost" -o "$dir/compiler.jar" \
      --std "$root/std" --vendor org/objectweb/asm --vendor coursierapi \
      > "$dir/build.out" 2> "$dir/build.err"; then
    cat "$dir/build.out" "$dir/build.err" >&2
    fail "$name private selfhost did not compile"
  fi
  CS_JAR="$dir/compiler.jar"
}

# Each call-site mutant owns one line, and must leave the other call site's
# lines alone -- an owning assertion that also moves for the other mutation is
# not owned by either.
cs_expect_red() { # label, out, assertion, untouched-prefix
  if cmp -s "$here/callsites-expected.txt" "$2"; then
    fail "$1 mutant stayed green"
  fi
  if grep -qx "$3" "$2"; then
    diff -u "$here/callsites-expected.txt" "$2" >&2 || true
    fail "$1 mutant did not move its owning assertion: $3"
  fi
  if ! diff <(grep "^$4" "$here/callsites-expected.txt") <(grep "^$4" "$2") > /dev/null; then
    diff -u "$here/callsites-expected.txt" "$2" >&2 || true
    fail "$1 mutant also moved the '$4' lines, so the assertion above is not owned"
  fi
  local moved
  moved="$(diff "$here/callsites-expected.txt" "$2" | grep -c '^>' || true)"
  echo "PASS  mutant: $1 (owning assertion '$3' turned red; $moved line(s) moved)"
}

# ---------------------------------------------------------- dawn fmt call site
#
# TOOL-13 covered `dawn add` and `dawn lock`; #758 was the third writer. `dawn
# fmt` used to hand the formatted text to `io.write_file`, which truncates the
# file before writing, so a write that failed partway left the source cut off
# mid-declaration. The failure is forced the way a full disk or a quota would
# force it, with a file size limit on the child process alone (RLIMIT_FSIZE,
# and SIGXFSZ ignored so the write returns EFBIG rather than killing the
# process; an ignored signal survives exec, which is how the native binary
# gets the same treatment). The fixture is bigger than the limit, so the
# staging write fails; a plain overwrite would have run into the same limit
# and left 1024 bytes of the original behind.
#
# The same probe runs on both drivers, because they share the helper but not
# the argument handling, and "both sides wrong the same way" is the case a
# differential between them cannot see. Mutants are built on the JVM driver
# only: the helper is one source file, and a native build of the compiler is
# the slow part of this section.

fmt_dir="$work/fmt"
mkdir -p "$fmt_dir"

fmt_fixture() { # dir -- an unformatted file bigger than the 1024-byte limit
  local d="$1"
  rm -rf "$d"
  mkdir -p "$d"
  python3 - "$d/target.dawn" <<'PY'
import sys

with open(sys.argv[1], "w") as f:
    for i in range(200):
        f.write("fn   t%d()   ->   Int   =   %d\n" % (i, i))
PY
  chmod 640 "$d/target.dawn"
  cp "$d/target.dawn" "$d.ref"
}

# Run a command with a file size limit and SIGXFSZ ignored, in the child only.
fmt_limited() { # limit-bytes, command...
  local limit="$1"
  shift
  python3 -I - "$limit" "$@" <<'PY'
import os
import resource
import signal
import sys

limit = int(sys.argv[1])
cmd = sys.argv[2:]
signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))
os.execvp(cmd[0], cmd)
PY
}

fmt_entries() { # dir
  ( cd "$1" && find . -mindepth 1 -maxdepth 1 -printf '%f\n' | sort | paste -sd, - )
}

# fmt_probe <out> <pdir> <command...>: the driver is whatever follows, "fmt" is added.
fmt_probe() {
  local out="$1" pdir="$2"
  shift 2
  mkdir -p "$pdir"
  local d r
  : > "$out"

  d="$pdir/fail"
  fmt_fixture "$d"
  if ( cd "$d" && fmt_limited 1024 "$@" fmt target.dawn ) > "$pdir/last.out" 2> "$pdir/last.err"; then
    r=ok
  else
    r=err
  fi
  {
    echo "failed write result = $r"
    echo "failed write bytes = $(cmp -s "$d/target.dawn" "$d.ref" && echo unchanged || echo changed)"
    echo "failed write mode = $(stat -c '%a' "$d/target.dawn")"
    echo "failed write entries = $(fmt_entries "$d")"
  } >> "$out"

  d="$pdir/ok"
  fmt_fixture "$d"
  if ( cd "$d" && "$@" fmt target.dawn ) > "$pdir/last.out" 2> "$pdir/last.err"; then
    r=ok
  else
    r=err
  fi
  {
    echo "formatted write result = $r"
    echo "formatted write bytes = $(cmp -s "$d/target.dawn" "$d.ref" && echo unchanged || echo changed)"
    echo "formatted write mode = $(stat -c '%a' "$d/target.dawn")"
    echo "formatted write entries = $(fmt_entries "$d")"
    echo "formatted write is formatted = $(
      ( cd "$d" && "$@" fmt --check target.dawn > /dev/null 2>&1 ) && echo true || echo false)"
  } >> "$out"

  # A link is written through: the target changes, the link stays a link.
  d="$pdir/link"
  fmt_fixture "$d"
  mkdir "$d/sub"
  mv "$d/target.dawn" "$d/sub/real.dawn"
  ln -s sub/real.dawn "$d/link.dawn"
  if ( cd "$d" && "$@" fmt link.dawn ) > "$pdir/last.out" 2> "$pdir/last.err"; then
    r=ok
  else
    r=err
  fi
  {
    echo "symlink result = $r"
    echo "symlink still link = $([ -L "$d/link.dawn" ] && echo true || echo false)"
    echo "symlink target is formatted = $(
      ( cd "$d" && "$@" fmt --check sub/real.dawn > /dev/null 2>&1 ) && echo true || echo false)"
    echo "symlink target mode = $(stat -c '%a' "$d/sub/real.dawn")"
    echo "symlink entries = $(fmt_entries "$d") / $(fmt_entries "$d/sub")"
  } >> "$out"
}

fmt_emit_native() { # outbin -- emit split C units for the native driver
  local out="$1"
  run_dawn_c1 __emitc "$root/selfhost/src/nmain.dawn" --split "$out.units" \
    > "$out.emit" 2>&1 || { cat "$out.emit" >&2; fail "native driver emit failed"; }
}

fmt_jvm_driver() { # jar-or-bin -- the command line prefix for a private compiler
  if [ -n "$dawnc" ]; then
    FMT_DRIVER=("$1")
  else
    FMT_DRIVER=(env "DAWN_SELFHOST_CP=" "$JAVA_BIN" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$1")
  fi
}

fmt_expect_baseline() { # label, out
  cmp -s "$here/fmt-callsites-expected.txt" "$2" || {
    diff -u "$here/fmt-callsites-expected.txt" "$2" >&2 || true
    fail "$1: dawn fmt does not behave as the contract says"
  }
  echo "PASS  call site: dawn fmt ($1) fails without touching the file, writes through links"
}

# Each fmt mutant owns the lines named, and leaves the others alone.
fmt_expect_red() { # label, out, owned-prefix, untouched-prefix
  if cmp -s "$here/fmt-callsites-expected.txt" "$2"; then
    fail "$1 mutant stayed green"
  fi
  if ! diff <(grep "^$3" "$here/fmt-callsites-expected.txt") <(grep "^$3" "$2") > /dev/null; then
    :
  else
    diff -u "$here/fmt-callsites-expected.txt" "$2" >&2 || true
    fail "$1 mutant did not move its owning '$3' lines"
  fi
  if ! diff <(grep "^$4" "$here/fmt-callsites-expected.txt") <(grep "^$4" "$2") > /dev/null; then
    diff -u "$here/fmt-callsites-expected.txt" "$2" >&2 || true
    fail "$1 mutant also moved the '$4' lines, so the assertion above is not owned"
  fi
  echo "PASS  mutant: $1 (the '$3' lines turned red; the '$4' lines did not move)"
}

task_cs_baseline() {
  if [ -n "$dawnc" ]; then
    cs_probe "$dawnc" "$work/callsites.out" "$cs/probe-baseline"
    grep '^add ' "$here/callsites-expected.txt" > "$work/callsites-add-expected.txt"
    cmp -s "$work/callsites-add-expected.txt" "$work/callsites.out" || {
      diff -u "$work/callsites-add-expected.txt" "$work/callsites.out" >&2 || true
      fail "the native dawn add call site does not behave as the contract says"
    }
    echo "PASS  call site: dawn add (native) publishes rather than overwrites"
    return
  fi
  cs_build baseline
  cs_probe "$CS_JAR" "$work/callsites.out" "$cs/probe-baseline"
  cmp -s "$here/callsites-expected.txt" "$work/callsites.out" || {
    diff -u "$here/callsites-expected.txt" "$work/callsites.out" >&2 || true
    fail "the call sites do not behave as the contract says"
  }
  echo "PASS  call sites: dawn add and dawn lock publish rather than overwrite"
  fmt_jvm_driver "$CS_JAR"
  fmt_probe "$work/fmt-jvm.out" "$fmt_dir/probe-jvm" "${FMT_DRIVER[@]}"
  fmt_expect_baseline "JVM driver" "$work/fmt-jvm.out" > "$work/pool-fmt-jvm.pass"
}

task_cs_add() {
  cs_build add-plain-write
  cs_probe "$CS_JAR" "$work/callsites-m-add.out" "$cs/probe-add"
  if [ -n "$dawnc" ]; then
    grep '^add ' "$here/callsites-expected.txt" > "$work/callsites-add-expected-m.txt"
    if cmp -s "$work/callsites-add-expected-m.txt" "$work/callsites-m-add.out"; then
      fail "dawn add back to io.write_file mutant stayed green"
    fi
    if grep -qx 'add readonly manifest = old' "$work/callsites-m-add.out"; then
      diff -u "$work/callsites-add-expected-m.txt" "$work/callsites-m-add.out" >&2 || true
      fail "dawn add back to io.write_file mutant did not move its owning assertion"
    fi
    local moved
    moved="$(diff "$work/callsites-add-expected-m.txt" "$work/callsites-m-add.out" | grep -c '^>' || true)"
    echo "PASS  mutant: dawn add back to io.write_file (owning assertion 'add readonly manifest = old' turned red; $moved line(s) moved)"
    return
  fi
  cs_expect_red "dawn add back to io.write_file" "$work/callsites-m-add.out" \
    'add readonly manifest = old' 'lock '
}

task_cs_lock() {
  cs_build lock-plain-write
  cs_probe "$CS_JAR" "$work/callsites-m-lock.out" "$cs/probe-lock"
  cs_expect_red "dawn lock back to io.write_file" "$work/callsites-m-lock.out" \
    'lock readonly lockfile = old' 'add '
}

task_fmt_plain() {
  cs_build fmt-plain-write
  fmt_jvm_driver "$CS_JAR"
  fmt_probe "$work/fmt-m-plain.out" "$fmt_dir/probe-plain" "${FMT_DRIVER[@]}"
  fmt_expect_red "dawn fmt back to io.write_file" "$work/fmt-m-plain.out" 'failed write ' 'formatted write '
}

task_fmt_link() {
  cs_build fmt-no-link-resolve
  fmt_jvm_driver "$CS_JAR"
  fmt_probe "$work/fmt-m-link.out" "$fmt_dir/probe-link" "${FMT_DRIVER[@]}"
  fmt_expect_red "dawn fmt hands a link to the atomic writer" "$work/fmt-m-link.out" 'symlink ' 'failed write '
}

task_fmt_native() {
  if [ -n "$dawnc" ]; then
    fmt_probe "$work/fmt-native.out" "$fmt_dir/probe-native" "$dawnc"
    fmt_expect_baseline "native driver" "$work/fmt-native.out"
    return
  fi
  fmt_emit_native "$work/dawnc-fmt"
  local cc_jobs=1
  if [ "$jobs" -le 1 ]; then
    cc_jobs=1
  elif [ "$jobs" -ge 2 ]; then
    cc_jobs=2
  fi
  CC_JOBS="$cc_jobs" "$root/scripts/cc-units.sh" -o "$work/dawnc-fmt" "$work/dawnc-fmt.units" \
    > "$work/dawnc-fmt.cc" 2>&1 ||
    { cat "$work/dawnc-fmt.cc" >&2; fail "native driver compile failed"; }
  fmt_probe "$work/fmt-native.out" "$fmt_dir/probe-native" "$work/dawnc-fmt"
  fmt_expect_baseline "native driver" "$work/fmt-native.out"
}

# One unified LPT pool across all 24 independent tasks: the 6 heaviest compiler
# builds start first, and the 18 short contract/injection/mutant tasks backfill
# every free slot via `wait -n` so all workers remain saturated with zero phase
# barriers. Output and verification are replayed in exact original order below.
pool_reset
pool_submit cs-baseline task_cs_baseline
pool_submit cs-add task_cs_add
if [ -z "$dawnc" ]; then
  pool_submit cs-lock task_cs_lock
fi
pool_submit fmt-plain task_fmt_plain
pool_submit fmt-link task_fmt_link
pool_submit fmt-native task_fmt_native
if [ -z "$dawnc" ]; then
  pool_submit contract-jvm task_contract_jvm
fi
pool_submit contract-native task_contract_native
pool_submit build-race task_build_race
pool_submit inj-create task_inj_create
pool_submit inj-write task_inj_write
pool_submit inj-close task_inj_close
pool_submit inj-readback task_inj_readback
pool_submit inj-corrupt task_inj_corrupt
pool_submit inj-perm task_inj_perm
pool_submit inj-replace task_inj_replace
pool_submit m1 task_m1
pool_submit m2 task_m2
pool_submit m3 task_m3
pool_submit m4 task_m4
pool_submit m5 task_m5
pool_submit m6 task_m6
pool_submit m7 task_m7
if [ -z "$dawnc" ]; then
  # m8 (staging-message-passthrough) tests that std/io rewrites Java's
  # AccessDeniedException message (which otherwise names the staging path);
  # POSIX open(2) / strerror(EACCES) never includes the staging filename.
  pool_submit m8 task_m8
fi
pool_wait_all

# Replay section 1: contract + agreement + permission witness
if [ -n "$dawnc" ]; then
  pool_replay contract-native build-race
  perm_cwds=("$work/native-cwd")
else
  pool_replay contract-jvm contract-native build-race
  cmp -s "$work/jvm.out" "$work/native.out" || fail "JVM and native answers differ"
  echo "PASS  JVM and native agree"
  perm_cwds=("$work/jvm-cwd" "$work/native-cwd")
fi

# The permission witness, read from outside: an existing destination keeps its
# mode, and one that did not exist gets the creating call's own (0600 from
# mkstemp / createTempFile, not the umask's 0644 -- staging is private until it
# is published, and a destination that was never there has no mode to restore).
for cwd in "${perm_cwds[@]}"; do
  kept="$(stat -c '%a' "$cwd/a/target.toml")"
  [ "$kept" = 640 ] || fail "replaced file lost its mode: $kept (expected 640) in $cwd"
  made="$(stat -c '%a' "$cwd/a/created.toml")"
  [ "$made" = 600 ] || fail "new file has mode $made (expected 600) in $cwd"
done
echo "PASS  mode preserved on replace, secure mode on create"

# Replay section 2: six injections
pool_replay inj-create inj-write inj-close inj-readback inj-corrupt inj-perm inj-replace

# Section 3: concurrency (eight writers in one directory, isolated from build pool)
prepare_inject "$work/race"
race_pids=()
for i in 1 2 3 4 5 6 7 8; do
  ( cd "$work/race" && "$work/probe-race" ) > "$work/race.$i.out" 2>&1 &
  race_pids+=($!)
done
race_bad=0
for pid in "${race_pids[@]}"; do wait "$pid" || race_bad=1; done
if [ "$race_bad" != 0 ]; then
  fail "concurrent writers did not all run"
fi
for i in 1 2 3 4 5 6 7 8; do
  grep -qx 'result = ok' "$work/race.$i.out" ||
    { cat "$work/race.$i.out" >&2; fail "concurrent writer $i did not succeed"; }
done
left="$(cd "$work/race" && find . -mindepth 1 -maxdepth 1 | sort | tr '\n' ' ')"
[ "$left" = "./target.toml " ] || fail "concurrent writers left something behind: $left"
echo "PASS  eight concurrent writers, no name collision and no residue"

# Replay section 4: primitive mutants
if [ -n "$dawnc" ]; then
  pool_replay m1 m2 m3 m4 m5 m6 m7
  echo "SKIP  mutant: staging message passed through (JVM AccessDeniedException path wording only; skipped under --dawnc)"
else
  pool_replay m1 m2 m3 m4 m5 m6 m7 m8
fi

# Replay section 5: call sites + fmt call sites
if [ -n "$dawnc" ]; then
  pool_replay cs-baseline cs-add fmt-native fmt-plain fmt-link
  echo "OK: atomic-write contract (--dawnc: native contract, 6 injections, 8 writers, 7 native primitive mutants, dawn add + dawn fmt call sites and 3 native call-site mutants; JVM contract, m8 JVM exception wording, and dawn lock leg skipped)"
else
  pool_replay cs-baseline cs-add cs-lock
  cat "$work/pool-fmt-jvm.pass"
  pool_replay fmt-native fmt-plain fmt-link
  echo "OK: atomic-write contract, six injections, eight primitive mutants, two call-site mutants and the dawn fmt call site (both drivers, two mutants)"
fi
