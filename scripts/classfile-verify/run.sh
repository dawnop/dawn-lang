#!/usr/bin/env bash
# Classfile gate (TEST-01, docs/codebase-audit.md §14): the bytes the JVM
# backend emits for the in-repo corpus must be legal, checked here and now
# rather than lazily at whatever moment a test first touches them. The audit's
# argument: the differential system proves the two backends agree, never that
# either one is legal, and the three JSON bugs it opens with all lived under a
# green differential.
#
#   ./scripts/classfile-verify/run.sh
#
# What "legal" means here, stated so the number below is not read for more
# than it says. Three checks over the eight corpora:
#
#   1. every class links -- Class.forName(initialize=true), so the bytecode
#      verifier walks every method body of every emitted class;
#   2. every symbolic reference resolves and is reachable from the class that
#      names it -- Fieldref/Methodref/InterfaceMethodref and CONSTANT_Class,
#      checked against the real access rules (AccessCheck.java);
#   3. no method-handle constant sits in any pool -- the constant-pool gate
#      (K-A5, docs/jvm-base-plan.md §2.1.1), run here because the corpus is
#      already on disk and emitting it again for one struct-module scan would
#      double the slowest part. The verifier cannot stand in for it: a
#      method-handle constant is legal at version 61, so the question is what
#      the pool names, not whether the class links.
#
# Check 2 exists because check 1 does not imply it, which cost a day: linking
# is not resolution, so a private member reached from another class is
# invisible until the instruction runs (#129, and K-A3's closure lowering
# before it). Measured on this branch: the old gate reported "1946 classes,
# 0 illegal" over a mutant that dies with IllegalAccessError on its first
# call.
#
# Two mutants ride along, and they answer different questions. selftest.sh
# (before anything is emitted) asks whether the checks can fail at all.
# The corpus mutant (after the loop) asks whether they are looking at the
# emitted directory -- its fixtures deliberately carry names the toolchain jar
# also holds, which is the only way to catch a return to parent-first
# delegation. Neither is optional: this gate has been vacuous twice, once per
# question.
#
# What it still does not cover, stated because a coverage claim that is only
# accurate about its strengths is the defect this gate keeps having:
#
#   * anything about the instruction that names a pool entry, since the entry
#     does not record it -- the IncompatibleClassChangeError family
#     (invokestatic on an instance method, putfield on a static) and the
#     receiver-type clause of protected access;
#   * a NoSuchMethodError from freight pruning that pruned too much: a missing
#     member of an emitted dawn/rt class is counted, not failed, because
#     reach.dawn drops those on purpose. scripts/table-freight owns it;
#   * wrong answers from legal bytes. The dedicated Java-tail fixture below is
#     executed for its side effects; the general corpus is only verified.
#
# Modes, for CI scheduling and nothing else (the 2026-08-20 job split):
#
#   run.sh                          # everything, the local default
#   run.sh --never-mutants-only     # the 14 compiling Never mutants + probes
#   run.sh --without-never-mutants  # selftest, corpus verify, corpus mutant,
#                                   # constant-pool scan
#
# The Never block is ~180s of compiling mutants and shares nothing with the
# corpus loop but the javac'd Verify classes (both modes compile those, ~2s),
# so it runs as its own gates.yml job. The two modes partition the full run:
# nothing is conditional on anything but which job carries it, and the local
# no-flag run still does the whole thing in one process.
set -euo pipefail

# JVM class emitter; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar
cd "$(dirname "$0")/../.."
root=$(pwd)

mode=all
case "${1:-}" in
  '') ;;
  --never-mutants-only) mode=never ;;
  --without-never-mutants) mode=verify ;;
  *)
    echo "usage: $0 [--never-mutants-only | --without-never-mutants]" >&2
    exit 2
    ;;
esac

./bin/dawn --version > /dev/null

java_bin="$(DAWN_LAUNCHER_PRINT_JAVA=1 ./bin/dawn)"
javap_bin="$(dirname "$java_bin")/javap"
if [ ! -x "$javap_bin" ]; then
  javap_bin="javap"
fi
export DAWN_CLASSFILE_VERIFY_JAVA="$java_bin"
export DAWN_CLASSFILE_VERIFY_JAVAP="$javap_bin"

# Compiler-only JVM flags: C1 + SerialGC measured fastest under 4-way
# concurrency while emitting byte-identical classfiles. Verify,
# ControlFreightCheck, and emitted-program executions keep their original flags.
compiler_jvm_opts=(-XX:-UsePerfData -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g)
run_dawn() {
  DAWN_STD="$root/std" "$java_bin" "${compiler_jvm_opts[@]}" -jar "$root/build/dawn-selfhost.jar" "$@"
}

detect_cpus() {
  if command -v nproc > /dev/null 2>&1; then
    nproc
  elif command -v getconf > /dev/null 2>&1; then
    getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4
  else
    echo 4
  fi
}

if [ -n "${DAWN_CLASSFILE_VERIFY_JOBS:-}" ]; then
  case "$DAWN_CLASSFILE_VERIFY_JOBS" in
    ''|*[!0-9]*|0)
      echo "FAIL: DAWN_CLASSFILE_VERIFY_JOBS must be a positive integer, got '$DAWN_CLASSFILE_VERIFY_JOBS'" >&2
      exit 2
      ;;
  esac
  verify_jobs="$DAWN_CLASSFILE_VERIFY_JOBS"
else
  verify_jobs="$(detect_cpus)"
  if [ "$verify_jobs" -gt 8 ]; then
    verify_jobs=8
  fi
  if [ "$verify_jobs" -lt 1 ]; then
    verify_jobs=1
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
  while [ "${#pool_pids[@]}" -ge "$verify_jobs" ]; do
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

# Run each task inside an inner strict subshell so `set -euo pipefail` stays
# active, while the outer subshell always records the exact exit status to
# `$dir/rc`. Callers drain and inspect every `.rc` in declaration order.
pool_spawn() {
  local dir=$1
  shift
  mkdir -p "$dir"
  pool_wait_one
  (
    set +e
    ( set -euo pipefail; "$@" ) > "$dir/out" 2> "$dir/err"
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

task_replay() {
  local dir=$1
  local label=$2
  local rc=""
  if [ -f "$dir/rc" ]; then
    rc="$(cat "$dir/rc")"
  fi
  if [ -s "$dir/out" ]; then
    cat "$dir/out"
  fi
  if [ -s "$dir/err" ]; then
    cat "$dir/err" >&2
  fi
  if [ "$rc" != 0 ]; then
    echo "FAIL: task $label exited with status ${rc:-missing}" >&2
    return 1
  fi
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

javac -d "$work" scripts/classfile-verify/Verify.java scripts/classfile-verify/AccessCheck.java \
  scripts/classfile-verify/ControlFreightCheck.java

# Every `java` below that loads emitted classes carries the export the runtime
# carries. Programs reaching a `ctl` handler or operation link
# dawn/rt/Ctl, CtlCont and CtlK (selfhost/src/jvm/rtclasses.dawn), and CtlCont
# extends jdk.internal.vm.Continuation, which java.base does not export to the
# unnamed module. A real run always has the export: `dawn run` puts this exact
# option on every JVM it spawns (selfhost/src/main.dawn, child_java_cmd) and
# every jar carries it as `Add-Exports` (selfhost/src/jvm/jarw.dawn,
# manifest_text). Without it here the harness dies of IllegalAccessError while
# reading CtlCont's fields -- it would be verifying under conditions no program
# ever runs under. Granting the export is the fix rather than skipping
# jdk.internal classes: the access check then passes because access is really
# granted, which is what the check is for.
add_exports=(--add-exports java.base/jdk.internal.vm=ALL-UNNAMED)


if [ "$mode" != never ]; then
  # Prove the gate can fail before believing that it did not.
  scripts/classfile-verify/selftest.sh "$work"
fi

never_probe=scripts/classfile-verify/never_probe.py

never_die() {
  echo "FAIL: $*" >&2
  exit 1
}

new_never_mutant() {
  never_mutant="$work/never-mutants/$1"
  mkdir -p "$never_mutant"
  cp -R "$root/selfhost" "$never_mutant/selfhost"
  cp -R "$root/compiler-plan" "$never_mutant/compiler-plan"
  ln -s "$root/packages" "$never_mutant/packages"
  # Every mutant compiler is one registered mutation of the same name. The
  # anchors live in mutate.py so mutation-anchor-preflight.py proves each one
  # matches exactly once before any build, not only when this contract runs.
  python3 scripts/classfile-verify/mutate.py "$1" "$never_mutant"
}

build_never_mutant() {
  if ! run_dawn build "$never_mutant/selfhost" -o "$never_mutant/compiler.jar" \
      > "$never_mutant/build.out" 2>&1; then
    cat "$never_mutant/build.out" >&2
    never_die "$1 mutant did not compile"
  fi
  if ! "$java_bin" -XX:-UsePerfData -jar "$never_mutant/compiler.jar" --version \
      > "$never_mutant/version.out" 2>&1; then
    cat "$never_mutant/version.out" >&2
    never_die "$1 mutant jar did not answer --version"
  fi
}

expect_never_marker() {
  local name=$1
  local marker=$2
  local mode=${3:---mutant}
  if python3 "$never_probe" "$never_mutant/compiler.jar" "$work" "$mode" \
      > "$never_mutant/probe.out" 2>&1; then
    never_die "$name mutant stayed green"
  fi
  grep '^ASSERT: ' "$never_mutant/probe.out" > "$never_mutant/assertions.out" || true
  printf 'ASSERT: %s\n' "$marker" > "$never_mutant/assertions.expected"
  if ! cmp -s "$never_mutant/assertions.expected" "$never_mutant/assertions.out"; then
    cat "$never_mutant/probe.out" >&2
    never_die "$name mutant missed its unique owning assertion"
  fi
  echo "PASS  $name compiles, then turns only $marker red"
}

run_statement_mutant_task() {
  new_never_mutant omit-statement-fallthrough
  build_never_mutant omit-statement-fallthrough
  if python3 scripts/classfile-verify/statement_probe.py "$never_mutant/compiler.jar" "$work" \
      > "$never_mutant/probe.out" 2>&1; then
    never_die "statement fallthrough mutant stayed green"
  fi
  if ! grep -qx 'ASSERT: NEVER_STATEMENT_FLOW' "$never_mutant/probe.out"; then
    cat "$never_mutant/probe.out" >&2
    never_die "statement fallthrough mutant missed its owning assertion"
  fi
  echo "PASS  statement fallthrough mutant compiles, then fails NEVER_STATEMENT_FLOW"
}

run_never_mutant_task() {
  local name=$1
  local marker=$2
  local probe_mode=${3:---mutant}
  new_never_mutant "$name"
  build_never_mutant "$name"
  expect_never_marker "$name" "$marker" "$probe_mode"
}

run_never_mutants() {
  local tasks_dir="$work/never-tasks"
  local ordered_tasks=()
  local specs=(
    "reject-wide-sam-bottom:NEVER_WIDE_SAM_ACCEPTANCE:--mutant"
    "use-pop-for-wide-bottom:NEVER_WIDE_SAM_ADAPTER_TERMINATION:--mutant"
    "omit-direct-bottom:NEVER_DIRECT_CALL_TERMINATION:--mutant"
    "omit-dynamic-bottom:NEVER_DYNAMIC_CALL_TERMINATION:--mutant"
    "omit-impl-bottom:NEVER_IMPL_CALL_TERMINATION:--mutant"
    "omit-default-bottom:NEVER_DEFAULT_CALL_TERMINATION:--mutant"
    "omit-trait-bottom:NEVER_TRAIT_CALL_TERMINATION:--mutant"
    "omit-dictionary-bottom:NEVER_DICTIONARY_TERMINATION:--mutant"
    "omit-closure-bottom:NEVER_CLOSURE_TERMINATION:--mutant"
    "omit-sam-bridge-bottom:NEVER_SAM_BRIDGE_TERMINATION:--mutant"
    "omit-sam-adapter-bottom:NEVER_SAM_ADAPTER_TERMINATION:--mutant"
    "return-from-object-sam-adapter:NEVER_SAM_ADAPTER_TERMINATION:--verified-mutant"
    "return-from-wide-sam-adapter:NEVER_WIDE_SAM_ADAPTER_TERMINATION:--verified-mutant"
  )

  # Launch longest tasks first (13 Never mutants, then statement mutant, then
  # clean probes) to minimize tail idle time; replay in declaration order.
  local spec name marker probe_mode
  for spec in "${specs[@]}"; do
    IFS=: read -r name marker probe_mode <<< "$spec"
    pool_spawn "$tasks_dir/$name" run_never_mutant_task "$name" "$marker" "$probe_mode"
  done
  pool_spawn "$tasks_dir/omit-statement-fallthrough" run_statement_mutant_task
  pool_spawn "$tasks_dir/clean-never" python3 "$never_probe" "$root/build/dawn-selfhost.jar" "$work"
  pool_spawn "$tasks_dir/clean-statement" python3 scripts/classfile-verify/statement_probe.py "$root/build/dawn-selfhost.jar" "$work"
  pool_drain

  ordered_tasks=(clean-never clean-statement omit-statement-fallthrough)
  for spec in "${specs[@]}"; do
    IFS=: read -r name _ _ <<< "$spec"
    ordered_tasks+=("$name")
  done

  local failed=0 t
  for t in "${ordered_tasks[@]}"; do
    if ! task_replay "$tasks_dir/$t" "$t"; then
      failed=1
    fi
  done
  if [ "$failed" != 0 ]; then
    exit 1
  fi
}

build_operand_mutant() {
  local operand_started
  operand_started=$(date +%s)
  build_never_mutant "$1"
  echo "TIME: $1 compiler build $(( $(date +%s) - operand_started ))s"
}

expect_operand_frame_failure() {
  local fixture="$1"
  local output="$never_mutant/$(basename "$fixture").out"
  if "$java_bin" "${compiler_jvm_opts[@]}" -jar "$never_mutant/compiler.jar" __emit \
      --std "$root/std" "$fixture" -o "$never_mutant/emit" > "$output" 2>&1; then
    never_die "LOOP_OPERAND_STACK: the unspilled emitter accepted $fixture"
  fi
  if ! grep -q 'java.lang.ArrayIndexOutOfBoundsException' "$output" || \
      ! grep -q 'org.objectweb.asm.Frame.merge' "$output"; then
    cat "$output" >&2
    never_die "LOOP_OPERAND_STACK: $fixture failed for a different reason"
  fi
}

run_corpus_entry_task() {
  local t="$1"
  local out="$work/emit/${t//\//_}"
  mkdir -p "$out"
  run_dawn __emit "$t" -o "$out" > /dev/null
  # the toolchain jar (and its lib/) sit on the parent class path: selfhost's
  # own classes reference the vendored ASM and coursier types
  "$java_bin" -XX:-UsePerfData "${add_exports[@]}" -cp "$work:$root/build/dawn-selfhost.jar" Verify "$out" \
    | sed "s|^|  $t: |"
}

run_operand_mutant_task() {
  local name="$1"
  local fixture="$2"
  new_never_mutant "$name"
  build_operand_mutant "$name"
  expect_operand_frame_failure "$fixture"
}

run_init_clean_task() {
  local init_fixture="$1"
  "$java_bin" "${compiler_jvm_opts[@]}" "${add_exports[@]}" \
    -cp "$root/build/dawn-selfhost.jar:$work/operand-probe.jar" main \
    __emit --std "$root/std" "$init_fixture" -o "$work/init-classes" > /dev/null
  "$java_bin" -XX:-UsePerfData "${add_exports[@]}" \
    -cp "$work:$root/build/dawn-selfhost.jar:$work/operand-probe.jar" \
    Verify "$work/init-classes"
  run_dawn run --cp "$work/operand-probe.jar" "$init_fixture" -- control > "$work/init-control.out"
  diff -u scripts/classfile-verify/constructor_init_control.expect "$work/init-control.out"
  run_dawn run --cp "$work/operand-probe.jar" "$init_fixture" > "$work/init-jumps.out"
  diff -u scripts/classfile-verify/constructor_init.expect "$work/init-jumps.out"
}

run_init_mutant_task() {
  local init_fixture="$1"
  new_never_mutant late-java-constructor-init
  build_operand_mutant late-java-constructor-init
  "$java_bin" "${compiler_jvm_opts[@]}" -jar "$never_mutant/compiler.jar" run \
    --cp "$work/operand-probe.jar" "$init_fixture" > "$work/init-mutant.out"
  if diff -q scripts/classfile-verify/constructor_init.expect "$work/init-mutant.out" > /dev/null; then
    never_die "JAVA_NEW_ORDER: the delayed NEW mutant preserved initialization order"
  fi
  if [ "$(head -n 1 "$work/init-mutant.out")" != 'argument -1' ]; then
    cat "$work/init-mutant.out" >&2
    never_die "JAVA_NEW_ORDER: the mutant failed for a different reason"
  fi
  echo "OK: JAVA_NEW_ORDER preserves initialization before escaping argument effects"
}

run_control_exec_task() {
  run_dawn run scripts/spike-native/ctl_resume.dawn > "$work/control.out"
  cmp scripts/spike-native/ctl_resume.expect "$work/control.out"
  run_dawn run scripts/classfile-verify/control_foreign.dawn > "$work/control-foreign.out"
  test "$(cat "$work/control-foreign.out")" = ok
}

run_loop_exec_task() {
  local loop_fixture="$1"
  local loop_java_fixture="$2"
  run_dawn run "$loop_fixture" > "$work/loop-operand.out"
  diff -u scripts/spike-native/loop_operand.expect "$work/loop-operand.out"
  run_dawn test "$loop_java_fixture"
}

run_corpus_checks() {
local tasks_dir="$work/verify-tasks"
fail=0
java_tail_fixture=scripts/classfile-verify/java_tail_unit.dawn
generic_fn_value_fixture=scripts/classfile-verify/generic_fn_value.dawn
loop_operand_fixture=scripts/spike-native/loop_operand.dawn
loop_operand_java_fixture=scripts/classfile-verify/loop_operand_java.dawn
init_fixture=scripts/classfile-verify/constructor_init.dawn

# NEW is an observable class-initialization boundary, not only a stack value.
# Compile the Java probe jar upfront so both the clean check and the delayed
# NEW mutant can run inside the same bounded worker pool.
javac --release 21 -d "$work/operand-probe" scripts/classfile-verify/InitOrder.java
jar cf "$work/operand-probe.jar" -C "$work/operand-probe" .

# examples/interop/interop.dawn is here for check 1, and it is the only corpus entry
# that exercises it in this direction: `Path.of` and `List.of` are static
# methods declared on JDK *interfaces*, so the call sites emit `invokestatic`
# against an `InterfaceMethodref`, which is illegal below class-file version 52
# and was therefore unreachable for the whole K-A4 era. This file emits five
# such instructions; selfhost, site and calc.dawn emit none (measured
# 2026-08-07 with `javap -c` over their emitted class files). The failure lands
# at class *load* rather than at type check, so a corpus entry that is only
# compiled would not see it -- which is why it is registered here and not only
# in the emit differential.
# effect_poly_evidence.dawn is here for the same reason interop.dawn is, on the
# other axis: rule 丁 gives every effect variable an *erased* hidden parameter,
# and `Object` accepts anything, so a caller and a callee that disagree about
# how many words cross link happily and read the slot next door. The arity is
# the one part of that a verifier does check, and this fixture puts it on every
# boundary at once -- a variable forwarded through two frames, the same slot on
# a dictionary interface, an exact label slot beside an erased one, and a
# function value crossing both directions of a widened row. The differential
# cannot stand in for it: a miscount is legal bytes with a wrong answer.
# generic_fn_value.dawn is the third of that family, on the erasure axis: a
# generic function used as a value gets a wrapper sized by the instantiation
# and calls a callee sized by the declaration, and a type parameter is an
# erased slot. Handing a long to a slot spelled `Ljava/lang/Object;` is a link
# failure and nothing a type check or a differential can see, since both
# backends emitted the same wrong shape.
# An array rather than a `for t in ...` word list so that the slash-free
# entries state an input the way scripts/gate-map/gatemap.py reads one (rule B,
# `+=(...)` context): `selfhost`, `site` and `playground` are three of the
# largest corpora this gate emits, and until they were written here the map
# reported that no file under selfhost/src was watched by this gate.
corpus=(selfhost site playground)
corpus+=(packages/json packages/web packages/web-jvm packages/sha2 packages/inflate)
corpus+=(examples/projects/calc.dawn examples/interop/interop.dawn)
corpus+=(examples/effects/handlers.dawn examples/text/chars.dawn)
corpus+=(examples/errors/barriers.dawn)
corpus+=(scripts/classfile-verify/effect_poly_evidence.dawn)
corpus+=(scripts/classfile-verify/control_unused.dawn scripts/spike-native/ctl_resume.dawn)
corpus+=(scripts/classfile-verify/control_foreign.dawn scripts/classfile-verify/control_adt.dawn)
corpus+=(scripts/classfile-verify/control_erased.dawn scripts/classfile-verify/control_trait.dawn)
corpus+=("$generic_fn_value_fixture" "$java_tail_fixture")
corpus+=("$loop_operand_fixture" "$loop_operand_java_fixture")

# Wave 1: schedule all independent selfhost mutant builds, corpus emits+Verify,
# and standalone fixture runs across the bounded pool (longest jobs first).
pool_spawn "$tasks_dir/sam-mutant-bytes" python3 scripts/classfile-verify/sam_values_probe.py \
  "$root/build/dawn-selfhost.jar" "$work" --mutant-only bytes
pool_spawn "$tasks_dir/sam-mutant-narrow" python3 scripts/classfile-verify/sam_values_probe.py \
  "$root/build/dawn-selfhost.jar" "$work" --mutant-only narrow
pool_spawn "$tasks_dir/mutant-unspilled-loop" run_operand_mutant_task \
  unspilled-loop-operands "$loop_operand_fixture"
pool_spawn "$tasks_dir/mutant-unspilled-java" run_operand_mutant_task \
  unspilled-java-operands "$loop_operand_java_fixture"
pool_spawn "$tasks_dir/mutant-late-init" run_init_mutant_task "$init_fixture"

for t in "${corpus[@]}"; do
  pool_spawn "$tasks_dir/corpus-${t//\//_}" run_corpus_entry_task "$t"
done

pool_spawn "$tasks_dir/sam-clean" python3 scripts/classfile-verify/sam_values_probe.py \
  "$root/build/dawn-selfhost.jar" "$work"
pool_spawn "$tasks_dir/control-exec" run_control_exec_task
pool_spawn "$tasks_dir/java-tail" run_dawn test "$java_tail_fixture"
pool_spawn "$tasks_dir/generic-fn-value" run_dawn test "$generic_fn_value_fixture"
pool_spawn "$tasks_dir/loop-exec" run_loop_exec_task "$loop_operand_fixture" "$loop_operand_java_fixture"
pool_spawn "$tasks_dir/init-clean" run_init_clean_task "$init_fixture"
pool_drain

task_replay "$tasks_dir/sam-clean" "sam-clean" || exit 1
task_replay "$tasks_dir/sam-mutant-bytes" "sam-mutant-bytes" || exit 1
task_replay "$tasks_dir/sam-mutant-narrow" "sam-mutant-narrow" || exit 1

for t in "${corpus[@]}"; do
  local cdir="$tasks_dir/corpus-${t//\//_}"
  if [ -s "$cdir/out" ]; then
    cat "$cdir/out"
  fi
  if [ -s "$cdir/err" ]; then
    cat "$cdir/err" >&2
  fi
  if [ ! -f "$cdir/rc" ] || [ "$(cat "$cdir/rc")" != 0 ]; then
    fail=1
  fi
done

if [ "$fail" != 0 ]; then
  echo "FAIL: illegal bytecode emitted (see VERIFY/ACCESS/RESOLVE FAIL lines above)" >&2
  exit 1
fi
echo "OK: every emitted class links, and every reference it names resolves and is reachable"

# The export above is needed by the corpora that reach the control runtime,
# not by merely importing a declaration from std. Both directions are held
# against emitted program references, independently of reach.Live's answer.
"$java_bin" -XX:-UsePerfData -cp "$work" ControlFreightCheck "$work"/emit/*
quiet="$work/emit/examples_text_chars.dawn"
unused="$work/emit/scripts_classfile-verify_control_unused.dawn"
suspends="$work/emit/scripts_spike-native_ctl_resume.dawn"
for name in 'std/io$ev$Exit' 'std/io$ev$Console'; do
  if [ -f "$quiet/$name.class" ]; then
    echo "CONTROL_EVIDENCE FAIL: chars retained unused $name" >&2
    exit 1
  fi
done
if [ -f "$unused/"'control_unused$ev$Unused.class' ]; then
  echo "CONTROL_EVIDENCE FAIL: an unused effect declaration retained its record" >&2
  exit 1
fi
for name in Ctl CtlCont CtlK; do
  test -f "$suspends/dawn/rt/$name.class"
  test ! -f "$quiet/dawn/rt/$name.class"
  test ! -f "$unused/dawn/rt/$name.class"
  test -f "$work/emit/scripts_classfile-verify_control_foreign.dawn/dawn/rt/$name.class"
  test -f "$work/emit/scripts_classfile-verify_control_adt.dawn/dawn/rt/$name.class"
  test ! -f "$work/emit/scripts_classfile-verify_control_erased.dawn/dawn/rt/$name.class"
done
test -f "$work/emit/scripts_classfile-verify_control_trait.dawn/"'control_trait$ev$Ask.class'
echo "CONTROL_EVIDENCE PASS: unused declarations add neither records nor runtime"

# Artifact mutants reproduce both mistakes in the emitted directory: turning
# pruning off, and removing the runtime a real suspension still calls. The
# same named assertion must reject both, rather than trusting source spelling.
extra_ctl="$work/control-extra"
missing_ctl="$work/control-missing"
cp -R "$quiet" "$extra_ctl"
cp -R "$suspends" "$missing_ctl"
for name in Ctl CtlCont CtlK; do
  cp "$suspends/dawn/rt/$name.class" "$extra_ctl/dawn/rt/$name.class"
  rm "$missing_ctl/dawn/rt/$name.class"
done
for mutant in "$extra_ctl" "$missing_ctl"; do
  if "$java_bin" -XX:-UsePerfData -cp "$work" ControlFreightCheck "$mutant" > "$mutant.log" 2>&1; then
    echo "FAIL: CONTROL_FREIGHT accepted artifact mutant $mutant" >&2
    exit 1
  fi
  grep -q '^CONTROL_FREIGHT FAIL:' "$mutant.log"
done
# Declaration descriptors have no obligatory CONSTANT_Class. Conversely an
# arbitrary string containing the same bytes is not a dependency. Check both
# against the oracle itself so neither a CP-only walk nor a UTF8 grep passes.
signature_ctl="$work/control-signature"
string_ctl="$work/control-string"
mkdir -p "$signature_ctl" "$string_ctl"
javac -cp "$suspends" -d "$signature_ctl" scripts/classfile-verify/ControlSignatureFixture.java
javac -d "$string_ctl" scripts/classfile-verify/ControlStringFixture.java
if "$java_bin" -XX:-UsePerfData -cp "$work" ControlFreightCheck "$signature_ctl" > "$signature_ctl.log" 2>&1; then
  echo "FAIL: CONTROL_FREIGHT ignored declaration-only runtime descriptors" >&2
  exit 1
fi
grep -q '^CONTROL_FREIGHT FAIL:' "$signature_ctl.log"
"$java_bin" -XX:-UsePerfData -cp "$work" ControlFreightCheck "$string_ctl"
mkdir -p "$signature_ctl/dawn/rt" "$string_ctl/dawn/rt"
for name in Ctl CtlCont CtlK; do
  cp "$suspends/dawn/rt/$name.class" "$signature_ctl/dawn/rt/$name.class"
  cp "$suspends/dawn/rt/$name.class" "$string_ctl/dawn/rt/$name.class"
done
"$java_bin" -XX:-UsePerfData -cp "$work" ControlFreightCheck "$signature_ctl"
if "$java_bin" -XX:-UsePerfData -cp "$work" ControlFreightCheck "$string_ctl" > "$string_ctl.log" 2>&1; then
  echo "FAIL: CONTROL_FREIGHT treated an ordinary string as a runtime reference" >&2
  exit 1
fi
grep -q '^CONTROL_FREIGHT FAIL:' "$string_ctl.log"
task_replay "$tasks_dir/control-exec" "control-exec" || exit 1
echo "OK: both control freight mutants rejected; live suspensions still run"

task_replay "$tasks_dir/java-tail" "java-tail" || exit 1
echo "OK: Java Unit-tail results are evaluated, discarded, and runnable"

# Executed as well as verified: the return crossing has an answer. A wrapper
# that verifies but unboxes the wrong slot is legal bytes, so the link check
# above is not the whole of what this fixture claims.
task_replay "$tasks_dir/generic-fn-value" "generic-fn-value" || exit 1
echo "OK: a generic function value crosses erasure with the right answers"

task_replay "$tasks_dir/loop-exec" "loop-exec" || exit 1
echo "OK: loop operands preserve pending values, conversions and evaluation order"

# The previous emitter must fail on the same programs, and specifically at
# ASM frame merging: an unrelated checker/build error is not this regression.
task_replay "$tasks_dir/mutant-unspilled-loop" "unspilled-loop-operands" || exit 1
# The Java path is a separate obligation: keep Core preparation enabled so
# the pure-call snapshot test cannot be what turns this mutant red.
task_replay "$tasks_dir/mutant-unspilled-java" "unspilled-java-operands" || exit 1
echo "OK: LOOP_OPERAND_STACK mutant reproduces the original ASM frame failure"

task_replay "$tasks_dir/init-clean" "constructor-init" || exit 1
task_replay "$tasks_dir/mutant-late-init" "late-java-constructor-init" || exit 1

# The second mutant, and the one selftest.sh cannot be. Its fixtures live in
# pkgA/pkgB, names the toolchain jar does not carry, so they would have stayed
# red right through this gate's actual bug -- parent-first delegation, under
# which the whole selfhost corpus resolved out of the jar and the directory
# under test was never opened. Only a mutant on a name the jar ALSO holds
# separates "found nothing" from "read nothing", so flip a method of the
# emitted dawn/rt/Strings and require a red. Costs one more pass over a corpus
# that is already on disk.
mut="$work/corpus-mutant"
cp -r "$work/emit/selfhost" "$mut"
scripts/classfile-verify/privatise.py "$mut/dawn/rt/Strings.class" join
if "$java_bin" -XX:-UsePerfData "${add_exports[@]}" -cp "$work:$root/build/dawn-selfhost.jar" Verify "$mut" \
    > /dev/null 2>&1; then
  echo "FAIL: the gate passed a corpus with a private dawn/rt/Strings.join in it," >&2
  echo "      so its verdict on the real corpora carries no information" >&2
  exit 1
fi
echo "OK: corpus mutant -- the gate reds on a private reference in the emitted selfhost corpus"

scripts/constpool-scan.py "$work/emit"

}

run_slot_accept_task() {
  local cases="$1"
  run_dawn run "$cases/accept.dawn" > "$cases/accept.out" 2> "$cases/accept.err" || {
    cat "$cases/accept.err" >&2
    echo "FAIL: a method at exactly 255 argument slots must still compile and run" >&2
    exit 1
  }
  if ! cmp -s "$cases/accept.out" "$cases/accept.expect"; then
    diff "$cases/accept.expect" "$cases/accept.out" >&2 || true
    echo "FAIL: the 255-slot programs printed something else" >&2
    exit 1
  fi
}

run_slot_refused_task() {
  local cases="$1" name="$2" line="$3"
  local src="$cases/refused/$name.dawn" jar="$cases/refused/$name.jar"
  if run_dawn build "$src" -o "$jar" > "$cases/$name.out" 2> "$cases/$name.err"; then
    echo "FAIL: slot case $name (256 slots) built a jar" >&2
    exit 1
  fi
  if [ -e "$jar" ]; then
    echo "FAIL: slot case $name was refused but left a jar behind" >&2
    exit 1
  fi
  if ! grep -q 'JVM argument slots, but a method can take at most 255' "$cases/$name.err" || \
      ! grep -Eq -- "--> .*$name\\.dawn:$line:" "$cases/$name.err"; then
    cat "$cases/$name.err" >&2
    echo "FAIL: slot case $name was not refused with a message at line $line" >&2
    exit 1
  fi
}

# A method that needs more than 255 argument slots is a class the JVM will not
# load, and `dawn build` used to print `wrote ...jar` for it. Each refused case
# is the 256-slot twin of an accepted 255-slot one (slot_cases.py), so the
# refusal is checked from both sides: it fires where it should, and nowhere
# near it. A refused build must fail, write no jar, and point at the line of the
# declaration it came from.
run_slot_limit() {
  local cases="$work/slot-cases"
  local tasks_dir="$work/slot-tasks"
  python3 scripts/classfile-verify/slot_cases.py "$cases"
  pool_spawn "$tasks_dir/accept" run_slot_accept_task "$cases"
  local names=() name line
  while read -r name line; do
    names+=("$name")
    pool_spawn "$tasks_dir/refused-$name" run_slot_refused_task "$cases" "$name" "$line"
  done < "$cases/refused.txt"
  pool_drain

  task_replay "$tasks_dir/accept" "slot-accept" || exit 1
  for name in "${names[@]}"; do
    task_replay "$tasks_dir/refused-$name" "slot-refused-$name" || exit 1
  done
  echo "OK: the JVM argument-slot limit -- 255 slots build and run, 256 are refused at their declaration"
}

if [ "$mode" != verify ]; then
  run_never_mutants
fi
if [ "$mode" != never ]; then
  run_corpus_checks
  run_slot_limit
fi
