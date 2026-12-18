#!/usr/bin/env bash
# Keep source-loop jump targets through the native-only RC pass, while retaining
# the match once-loop optimization. Every compiler runs the same assertion set.
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$root/scripts/source-loop-label-contract"
probe="$root/scripts/spike-native/source_loop_targets.dawn"
expect="$root/scripts/spike-native/source_loop_targets.expect"
dawn=${DAWN_BIN:-"$root/bin/dawn"}
cc_bin=${CC:-cc}
work=$(mktemp -d "${TMPDIR:-/tmp}/source-loop-label-contract.XXXXXX")
trap 'rm -rf "$work"' EXIT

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

jobs="${DAWN_SOURCE_LOOP_JOBS:-$(default_jobs)}"
case "$jobs" in
  ''|*[!0-9]*|0) fail "invalid DAWN_SOURCE_LOOP_JOBS: $jobs (must be a positive integer)" ;;
esac

mutation=drop-terminal-loop-jump-guard
owner_assertion=source_loop_target_is_retained
control_assertion=match_unloop_is_retained
python3 "$here/matrix_check.py" --self-test
python3 "$here/matrix_check.py" "$here/matrix.txt"

version_answers() { # output-file
  local output=$1 lines
  lines=$(wc -l < "$output" | tr -d ' ')
  [ "$lines" -eq 1 ] && grep -Eq '^dawn [^[:space:]].*$' "$output"
}
printf 'dawn self-test\n' > "$work/version-good"
: > "$work/version-empty"
printf 'compiler self-test\n' > "$work/version-wrong"
version_answers "$work/version-good" || fail "version output shape rejects dawn output"
if version_answers "$work/version-empty"; then
  fail "version output shape accepts empty output"
fi
if version_answers "$work/version-wrong"; then
  fail "version output shape accepts an unrelated line"
fi

cat > "$work/continue_only.dawn" <<'EOF'
# This function is compiled but never called: executing it would not terminate.
pub fn spin() -> Unit = {
  while true {
    continue
  }
}

pub fn main() -> Unit = ()
EOF

cat > "$work/match_unloop.dawn" <<'EOF'
fn classify(n: Int) -> Int = match n {
  0 -> 10
  _ -> 20
}

pub fn main() -> Unit = {
  let _a = classify(0)
  let _b = classify(1)
  ()
}
EOF

# Warm the selfhost JAR once and reuse the exact JDK resolved by the launcher
# with C1/SerialGC for short-lived compiler invocations unless DAWN_BIN was
# explicitly overridden.
"$dawn" --version > /dev/null
java_bin="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn" --version 2>/dev/null || true)"
compiler_cli="$dawn"
if [ -z "${DAWN_BIN:-}" ] && [ -n "$java_bin" ] && [ -x "$java_bin" ] && [ -f "$root/build/dawn-selfhost.jar" ]; then
  compiler_cli="$work/compiler-cli"
  cat > "$compiler_cli" <<EOF
#!/bin/sh
exec "$java_bin" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$root/build/dawn-selfhost.jar" "\$@"
EOF
  chmod +x "$compiler_cli"
elif [ -z "$java_bin" ] || [ ! -x "$java_bin" ]; then
  java_bin="java"
fi

# Precompile untouched runtime/c/dawn_rt.c once with exact -O2 probe flags.
cc_o2_flags=(-std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread
  -Wall -Wextra -Werror -Wno-unused-variable -Wno-unused-but-set-variable
  -Wno-unused-parameter -Wno-unused-label -Wno-parentheses-equality)
"$cc_bin" "${cc_o2_flags[@]}" -I "$root/runtime/c" \
  -c -o "$work/dawn_rt_o2.o" "$root/runtime/c/dawn_rt.c"

compile_c() { # compiler source output-c output-bin
  local compiler=$1 source=$2 c_out=$3 bin_out=$4
  "$compiler" __emitc --std "$root/std" "$source" -o "$c_out" > "$c_out.emit" 2>&1 &&
    "$cc_bin" "${cc_o2_flags[@]}" -I "$root/runtime/c" \
      -o "$bin_out" "$c_out" "$work/dawn_rt_o2.o" -lm \
      > "$c_out.cc" 2>&1
}

run_assess_subtasks() { # compiler tag
  local compiler=$1 tag=$2
  local dir="$work/assess-$tag"
  mkdir -p "$dir/core" "$dir/tasks"
  local running=0
  launch_sub() { # id cmd...
    local id=$1; shift
    while [ "$running" -ge "$jobs" ]; do
      wait -n || true
      running=$((running - 1))
    done
    (
      (
        set -euo pipefail
        "$@"
      ) > "$dir/tasks/$id.out" 2> "$dir/tasks/$id.err"
      printf '%d\n' "$?" > "$dir/tasks/$id.rc"
    ) &
    running=$((running + 1))
  }

  sub_jvm() {
    "$compiler" run --std "$root/std" "$probe" > "$dir/jvm.out" 2> "$dir/jvm.err"
    cmp -s "$expect" "$dir/jvm.out"
  }
  sub_probe_native() {
    compile_c "$compiler" "$probe" "$dir/probe.c" "$dir/probe.bin"
    "$dir/probe.bin" > "$dir/native.out" 2> "$dir/native.err"
    cmp -s "$expect" "$dir/native.out"
  }
  sub_continue_native() {
    compile_c "$compiler" "$work/continue_only.dawn" "$dir/continue.c" "$dir/continue.bin"
  }
  sub_match_lower() {
    "$compiler" __lower --std "$root/std" --dump "$dir/core" \
      "$work/match_unloop.dawn" > "$dir/lower.out" 2> "$dir/lower.err"
    local core="$dir/core/match_unloop.core"
    [ -f "$core" ] && grep -q 'sif' "$core" && ! grep -q 'loop L' "$core"
  }
  sub_match_native() {
    compile_c "$compiler" "$work/match_unloop.dawn" "$dir/match.c" "$dir/match.bin"
    "$dir/match.bin" > "$dir/match.out" 2> "$dir/match.err"
  }

  launch_sub probe_native sub_probe_native
  launch_sub continue_native sub_continue_native
  launch_sub match_native sub_match_native
  launch_sub jvm sub_jvm
  launch_sub match_lower sub_match_lower
  while [ "$running" -gt 0 ]; do
    wait -n || true
    running=$((running - 1))
  done
}

format_assess() { # tag
  local dir="$work/assess-$1" ok=1
  if [ "$(cat "$dir/tasks/jvm.rc" 2>/dev/null || echo 1)" -ne 0 ] ||
     [ "$(cat "$dir/tasks/probe_native.rc" 2>/dev/null || echo 1)" -ne 0 ] ||
     ! cmp -s "$dir/jvm.err" "$dir/native.err" ||
     [ "$(cat "$dir/tasks/continue_native.rc" 2>/dev/null || echo 1)" -ne 0 ]; then
    ok=0
  fi
  if [ "$ok" -eq 1 ]; then
    echo "source_loop_target_is_retained PASS"
  else
    echo "source_loop_target_is_retained FAIL"
  fi

  ok=1
  if [ "$(cat "$dir/tasks/match_lower.rc" 2>/dev/null || echo 1)" -ne 0 ] ||
     [ "$(cat "$dir/tasks/match_native.rc" 2>/dev/null || echo 1)" -ne 0 ]; then
    ok=0
  fi
  if [ "$ok" -eq 1 ]; then
    echo "match_unloop_is_retained PASS"
  else
    echo "match_unloop_is_retained FAIL"
  fi
}

assess() { # compiler tag
  run_assess_subtasks "$1" "$2"
  format_assess "$2"
}

reds_of() { # compiler mutation
  local name state
  assess "$1" "$2" | while read -r name state; do
    if [ "$state" = FAIL ]; then printf 'red\t%s\t%s\n' "$2" "$name"; fi
  done
}

mutant="$work/$mutation"
mkdir -p "$mutant"
cp -R "$root/selfhost" "$mutant/selfhost"
ln -s "$root/packages" "$mutant/packages"
ln -s "$root/compiler-plan" "$mutant/compiler-plan"
python3 "$here/mutate.py" "$mutation" "$mutant"

# Overlap the mutant compiler build with the baseline assessment when jobs > 1,
# respecting the total worker cap.
if [ "$jobs" -gt 1 ]; then
  (
    "$compiler_cli" build "$mutant/selfhost" -o "$mutant/compiler.jar" \
      > "$mutant/build.out" 2>&1
    printf '%d\n' "$?" > "$mutant/build.rc"
  ) &
  build_pid=$!
  orig_jobs="$jobs"
  jobs=$((jobs - 1))
  baseline=$(assess "$compiler_cli" baseline)
  jobs="$orig_jobs"
  wait "$build_pid" || true
  build_rc="$(cat "$mutant/build.rc" 2>/dev/null || echo 1)"
else
  baseline=$(assess "$compiler_cli" baseline)
  build_rc=0
  "$compiler_cli" build "$mutant/selfhost" -o "$mutant/compiler.jar" \
    > "$mutant/build.out" 2>&1 || build_rc=$?
fi

printf '%s\n' "$baseline" | while read -r name state; do
  [ "$state" = PASS ] || fail "$name: the real compiler does not satisfy the contract"
done
printf '%s\n' "$baseline" | sed 's/ PASS$//;s/^/OK   /'

if [ "$build_rc" -ne 0 ]; then
  cat "$mutant/build.out" >&2
  fail "$mutation mutant did not compile"
fi
if ! "$java_bin" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$mutant/compiler.jar" --version \
    > "$mutant/version.out" 2>&1; then
  cat "$mutant/version.out" >&2
  fail "$mutation mutant compiled but --version exited nonzero"
fi
if ! version_answers "$mutant/version.out"; then
  cat "$mutant/version.out" >&2
  fail "$mutation mutant --version did not print one dawn version line"
fi
cat > "$mutant/dawn" <<EOF
#!/bin/sh
exec "$java_bin" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$mutant/compiler.jar" "\$@"
EOF
chmod +x "$mutant/dawn"

observed="$work/observed.txt"
reds_of "$mutant/dawn" "$mutation" > "$observed"
expected="$work/expected.txt"
awk -F '\t' '$1 == "red" { print }' "$here/matrix.txt" > "$expected"
if ! diff -u "$expected" "$observed"; then
  fail "$mutation red set differs from matrix.txt"
fi
owner=$(awk -F '\t' '$1 == "owner" { print $3 }' "$here/matrix.txt")
[ "$owner" = "$owner_assertion" ] || fail "the mutant owner changed"
needle=$'red\t'"$mutation"$'\t'"$owner"
[ "$(grep -Fxc "$needle" "$observed")" -eq 1 ] ||
  fail "the owning assertion is not uniquely red"
control=$(awk -F '\t' '$1 == "control" { print $2 }' "$here/matrix.txt")
[ "$control" = "$control_assertion" ] || fail "the match-unloop control changed"
if grep -Fq $'\t'"$control" "$observed"; then
  fail "the counted mutant reddened the match-unloop control"
fi

echo "PASS  $mutation builds, answers --version, and turns only $owner red"
echo "source loop label contract ok"
