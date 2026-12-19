#!/usr/bin/env bash
# Parser ownership, checker-owned builtin alias hints, and the nominal
# singleton/nullary boundary, each held by a compiling production mutant.
#
#   ./scripts/syntax-small-contract/run.sh                      # everything
#   ./scripts/syntax-small-contract/run.sh --dawnc <native dawnc>
#   ./scripts/syntax-small-contract/run.sh --shard 2/3          # fixtures + a third
#   ./scripts/syntax-small-contract/run.sh --only <mutant>      # one mutant, no children
#
# This runner also drives the pattern-or and for-pattern matrices, forwarding
# its own --shard so one CI job carries one slice of the whole syntax family.
# Every shard runs every fixture assertion of all three harnesses (seconds
# each), so no shard is a partial verdict about what the contracts assert;
# only the compiling mutants -- one whole compiler build each -- are divided
# round-robin. Each shard records what it ran, and
# scripts/mutant-coverage/check.py holds the union to the matrices.
set -euo pipefail

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
cc_bin="${CC:-cc}"

dawnc="${DAWNC_BIN:-}"
passthrough_args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "syntax-small-contract: --dawnc requires a path" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "syntax-small-contract: --dawnc requires a path" >&2; exit 2; }
      shift
      ;;
    *)
      passthrough_args+=("$1")
      shift
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
  dawn="$dawnc"
else
  dawn=${DAWN_BIN:-"$root/bin/dawn"}
fi
fixture="$root/scripts/grammar-corpus/reject/declaration_recovery_opaque.dawn"
return_fixture="$root/scripts/grammar-corpus/accept/bare_return_delimiters.dawn"
builtin_hint_fixture="$root/scripts/checker-corpus/cases/builtin_alias_hint.dawn"
builtin_hint_expected="$root/scripts/checker-corpus/cases/builtin_alias_hint.expected"
builtin_boundary_fixture="$root/scripts/checker-corpus/cases/builtin_alias_boundary.dawn"
builtin_boundary_expected="$root/scripts/checker-corpus/cases/builtin_alias_boundary.expected"
matrix="$root/scripts/syntax-small-contract/matrix.txt"
work=$(mktemp -d "${TMPDIR:-/tmp}/syntax-small-contract.XXXXXX")
trap 'rm -rf "$work"' EXIT

# shellcheck source=scripts/mutant-coverage/shard.sh
source "$root/scripts/mutant-coverage/shard.sh"
# shellcheck source=scripts/syntax-pool/phase.sh
source "$root/scripts/syntax-pool/phase.sh"
shard_parse "${passthrough_args[@]}"
syntax_phase_parse "${shard_rest[@]}"
shard_rest=("${syntax_phase_rest[@]}")
only=
if [ "${#shard_rest[@]}" -gt 0 ]; then
  case "${shard_rest[0]}" in
    --only)
      [ "${#shard_rest[@]}" -eq 2 ] || { echo "--only needs a mutant name" >&2; exit 2; }
      only=${shard_rest[1]}
      ;;
    *)
      echo "syntax-small-contract: unknown argument(s): ${shard_rest[*]}" >&2
      exit 2
      ;;
  esac
fi
if [ "$syntax_phase" = case ]; then only=$syntax_case_name; fi

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# The executable mutant list, in run order. matrix.txt is the persistent
# record the coverage checker reads; the two are held equal in both
# directions below, so a mutant added to one place cannot go missing from
# the other.
mutants=(
  drop-opaque-anchor
  drop-rbracket-return-boundary
  restore-parser-builtin-branch
  narrow-checker-builtin-hint
  drop-builtin-alias-boundary
)

printf '%s\n' "${mutants[@]}" > "$work/matrix.executable"
grep -v '^#' "$matrix" | grep -v '^$' > "$work/matrix.recorded" || true
cmp -s "$work/matrix.executable" "$work/matrix.recorded" || {
  diff -u "$work/matrix.recorded" "$work/matrix.executable" >&2 || true
  fail "matrix.txt and the runner's executable mutant list disagree"
}

java_bin="${DAWN_SYNTAX_POOL_JAVA:-java}"
compiler_jvm_opts=(-XX:-UsePerfData -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g)
use_direct_jar=0
if [ -z "$dawnc" ] && [ -z "${DAWN_BIN:-}" ]; then
  if [ -z "${DAWN_SYNTAX_POOL_JAVA:-}" ]; then
    "$dawn" --version > /dev/null
    java_bin="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$dawn")"
  fi
  if [ -f "$root/build/dawn-selfhost.jar" ]; then
    use_direct_jar=1
  fi
fi

run_dawn() {
  if [ -n "$dawnc" ]; then
    if [ "${DAWN_SYNTAX_POOL_STD_EMBEDDED:-0}" = 1 ]; then
      (
        unset DAWN_STD
        "$dawnc" "$@"
      )
    else
      DAWN_STD="$root/std" "$dawnc" "$@"
    fi
  elif [ "$use_direct_jar" = 1 ]; then
    if [ "${DAWN_SYNTAX_POOL_STD_EMBEDDED:-0}" = 1 ]; then
      (
        unset DAWN_STD
        "$java_bin" "${compiler_jvm_opts[@]}" -jar "$root/build/dawn-selfhost.jar" "$@"
      )
    else
      DAWN_STD="$root/std" "$java_bin" "${compiler_jvm_opts[@]}" -jar "$root/build/dawn-selfhost.jar" "$@"
    fi
  else
    "$dawn" "$@"
  fi
}

run_dawn_with_std() {
  if [ -n "$dawnc" ]; then
    DAWN_STD="$root/std" "$dawnc" "$@"
  elif [ "$use_direct_jar" = 1 ]; then
    DAWN_STD="$root/std" "$java_bin" "${compiler_jvm_opts[@]}" -jar "$root/build/dawn-selfhost.jar" "$@"
  else
    "$dawn" "$@"
  fi
}

capture_checker_cli() {
  local fixture_path=$1
  local output_path=$2
  run_dawn __check "$fixture_path" | grep '^D' |
    sed 's|\t[^\t]*/\([^\t/]*\)\t|\t\1\t|' > "$output_path"
}

capture_checker_jar() {
  local jar_path=$1
  local fixture_path=$2
  local output_path=$3
  if [ -n "$dawnc" ]; then
    DAWN_STD="$root/std" "$jar_path" __check "$fixture_path" | grep '^D' |
      sed 's|\t[^\t]*/\([^\t/]*\)\t|\t\1\t|' > "$output_path"
  else
    "$java_bin" "${compiler_jvm_opts[@]}" -jar "$jar_path" __check "$fixture_path" | grep '^D' |
      sed 's|\t[^\t]*/\([^\t/]*\)\t|\t\1\t|' > "$output_path"
  fi
}

assert_parser_neutral() {
  local output_path=$1
  if grep -q '^!' "$output_path"; then
    echo 'ASSERT: bare TYPEIDENT builtin aliases must stay parser-neutral' >&2
    return 1
  fi
}

assert_checker_exact() {
  local actual_path=$1
  local expected_path=$2
  local message=$3
  if ! cmp -s "$expected_path" "$actual_path"; then
    echo "ASSERT: $message" >&2
    return 1
  fi
}

assertion_failed_exactly() {
  local actual_path=$1
  local message=$2
  local expected_path=$3
  printf 'ASSERT: %s\n' "$message" > "$expected_path"
  cmp -s "$expected_path" "$actual_path"
}

if [ "$syntax_phase" != case ]; then
if [ "$use_direct_jar" = 0 ]; then
  "$dawn" --version > /dev/null
fi
run_dawn __parse "$fixture" > "$work/fixture.out"
diagnostic_count=$(grep -c '^!' "$work/fixture.out" || true)
if [ "$diagnostic_count" -ne 1 ]; then
  cat "$work/fixture.out" >&2
  fail "opaque recovery fixture reported $diagnostic_count diagnostics instead of one"
fi
diagnostic=$(grep '^!' "$work/fixture.out" || true)
case "$diagnostic" in
  *'expected a parameter name, found `=`'*) ;;
  *)
    cat "$work/fixture.out" >&2
    fail "opaque recovery lost the original declaration diagnostic"
    ;;
esac
grep -Fq 'Type UserId tparams=_ record=false alias=true opaque=true' "$work/fixture.out" || {
  cat "$work/fixture.out" >&2
  fail "opaque recovery did not retain UserId as an opaque declaration"
}
echo "PASS  contextual opaque recovery retains one diagnostic and one declaration"

run_dawn __parse "$return_fixture" > "$work/return-fixture.out"
if grep -q '^!' "$work/return-fixture.out"; then
  cat "$work/return-fixture.out" >&2
  fail "bare return delimiter fixture did not parse"
fi
return_count=$(grep -c 'Return has=false' "$work/return-fixture.out" || true)
if [ "$return_count" -ne 5 ]; then
  cat "$work/return-fixture.out" >&2
  fail "bare return delimiter fixture retained $return_count bare returns instead of five"
fi

printf '%s\n' 'fn wrong() -> Int = [return]' > "$work/return_type.dawn"
if run_dawn check "$work/return_type.dawn" > "$work/return-type.out" 2>&1; then
  fail "bare return escaped the function return-type check"
fi
grep -Fq '`return` type mismatch: this function returns Int, got Unit' \
  "$work/return-type.out" || {
    cat "$work/return-type.out" >&2
    fail "bare return failed outside its checker-owned return-type rule"
  }
echo "PASS  bare return delimiters parse and remain checker-constrained"

run_dawn __parse "$builtin_hint_fixture" > "$work/builtin-parser.out"
assert_parser_neutral "$work/builtin-parser.out" || {
  cat "$work/builtin-parser.out" >&2
  fail "builtin alias fixture escaped parser ownership"
}
capture_checker_cli "$builtin_hint_fixture" "$work/builtin-hint.out"
assert_checker_exact "$work/builtin-hint.out" "$builtin_hint_expected" \
  "all compiler-owned nongeneric aliases must share the checker hint" || {
    diff -u "$builtin_hint_expected" "$work/builtin-hint.out" >&2 || true
    fail "builtin alias hint fixture changed"
  }
capture_checker_cli "$builtin_boundary_fixture" "$work/builtin-boundary.out"
assert_checker_exact "$work/builtin-boundary.out" "$builtin_boundary_expected" \
  "only singleton nullary builtin constructors get the alias hint" || {
    diff -u "$builtin_boundary_expected" "$work/builtin-boundary.out" >&2 || true
    fail "builtin alias boundary fixture changed"
  }
echo "PASS  builtin alias ownership, uniform hints, and nominal boundaries"

fi
if [ "$syntax_phase" = fixtures ]; then exit 0; fi

if [ -n "$dawnc" ]; then
  mutant_cc_cache="${DAWN_MUTANT_CC_CACHE:-$work/mutant-o0-cache}"
  mutant_rt_obj="${DAWN_MUTANT_RT_OBJ:-$work/dawn_rt_o0.o}"
  mkdir -p "$mutant_cc_cache"
  if [ ! -f "$mutant_rt_obj" ]; then
    CC="$cc_bin" python3 -B "$root/scripts/cc-mutant-units.py" \
      --opt O0 --runtime "$root/runtime/c" \
      --compile-rt-obj "$mutant_rt_obj"
  fi
fi

detect_jobs() {
  local raw="${DAWN_SYNTAX_SMALL_JOBS:-}"
  if [ -n "$raw" ]; then
    case "$raw" in
      ''|*[!0-9]*|0) fail "DAWN_SYNTAX_SMALL_JOBS must be a positive integer: $raw" ;;
    esac
    printf '%s\n' "$raw"
    return
  fi
  python3 -c 'import os
c = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
print(max(1, min(c, 4)))'
}

new_syntax_mutant() {
  mdir="$work/$1"
  mkdir -p "$mdir"
  cp -R "$root/selfhost" "$mdir/selfhost"
  cp -R "$root/compiler-plan" "$mdir/compiler-plan"
  ln -s "$root/packages" "$mdir/packages"
  if [ -n "$dawnc" ]; then
    python3 - "$mdir/selfhost/dawn.toml" <<'PY'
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
  fi
}

build_syntax_mutant() {
  local cc_jobs="${2:-1}"
  if [ -n "$dawnc" ]; then
    local c_dir="$mdir/units"
    local mself="$mdir/selfhost"
    rm -rf "$c_dir"
    if ! "$dawnc" emitc "$mself/src/nmain.dawn" --split "$c_dir" --std "$root/std" \
        > "$mdir/build.out" 2>&1; then
      cat "$mdir/build.out" >&2
      fail "$1 mutant did not emit C"
    fi
    if ! CC="$cc_bin" python3 -B "$root/scripts/cc-mutant-units.py" \
        --opt O0 --cache-dir "$mutant_cc_cache" \
        --rt-obj "$mutant_rt_obj" --jobs "$cc_jobs" \
        --runtime "$root/runtime/c" -o "$mdir/dawnc" "$c_dir" \
        >> "$mdir/build.out" 2>&1; then
      cat "$mdir/build.out" >&2
      fail "$1 mutant did not compile"
    fi
    rm -rf "$c_dir"
    return
  fi
  if ! run_dawn_with_std build "$mdir/selfhost" -o "$mdir/compiler.jar" \
      > "$mdir/build.out" 2>&1; then
    cat "$mdir/build.out" >&2
    fail "$1 mutant did not compile"
  fi
}

expect_owning_test_red() {
  local name=$1 owning_test=$2
  local mself="$mdir/selfhost"
  if [ -n "$dawnc" ]; then
    if run_dawn_with_std test -O0 "$mself/src/front/parser_test.dawn" > "$mdir/test.out" 2>&1; then
      fail "$name mutant stayed green"
    fi
  elif run_dawn_with_std test "$mself" > "$mdir/test.out" 2>&1; then
    fail "$name mutant stayed green"
  fi
  if ! grep -Fxq "$owning_test" "$mdir/test.out"; then
    cat "$mdir/test.out" >&2
    fail "$name mutant missed its owning test"
  fi
}

run_syntax_mutant() {
  local cc_jobs="${2:-1}"
  new_syntax_mutant "$1"
  # The anchors live in mutate.py, one registered mutation per mutant name, so
  # mutation-anchor-preflight.py proves each one matches exactly once before
  # any build, not only when a shard of this contract builds that mutant.
  python3 "$root/scripts/syntax-small-contract/mutate.py" "$1" "$mdir"
  case "$1" in
    drop-opaque-anchor)
      build_syntax_mutant "$1" "$cc_jobs"
      expect_owning_test_red "$1" \
        'FAIL  front/parser_test :: declaration recovery anchors at contextual opaque type'
      echo "PASS  drop-opaque-anchor compiles, then turns the owning recovery test red"
      ;;

    drop-rbracket-return-boundary)
      build_syntax_mutant "$1" "$cc_jobs"
      expect_owning_test_red "$1" \
        'FAIL  front/parser_test :: bare return stops at every delimiter boundary'
      echo "PASS  drop-rbracket-return-boundary compiles, then turns its owning parser test red"
      ;;

    restore-parser-builtin-branch)
      build_syntax_mutant "$1" "$cc_jobs"
      local mutant_bin="$mdir/compiler.jar"
      if [ -n "$dawnc" ]; then
        mutant_bin="$mdir/dawnc"
        DAWN_STD="$root/std" "$mutant_bin" __parse "$builtin_hint_fixture" \
          > "$mdir/parser.out"
      else
        "$java_bin" "${compiler_jvm_opts[@]}" -jar "$mutant_bin" __parse "$builtin_hint_fixture" \
          > "$mdir/parser.out"
      fi
      if assert_parser_neutral "$mdir/parser.out" \
          > "$mdir/assert.out" 2>&1; then
        fail "restore-parser-builtin-branch mutant stayed green"
      fi
      if ! assertion_failed_exactly "$mdir/assert.out" \
          "bare TYPEIDENT builtin aliases must stay parser-neutral" \
          "$mdir/assert.expected"; then
        cat "$mdir/assert.out" >&2
        fail "restore-parser-builtin-branch mutant missed its owning assertion"
      fi
      capture_checker_jar "$mutant_bin" "$builtin_boundary_fixture" \
        "$mdir/boundary.out"
      assert_checker_exact "$mdir/boundary.out" "$builtin_boundary_expected" \
        "only singleton nullary builtin constructors get the alias hint" ||
        fail "restore-parser-builtin-branch mutant crossed the checker boundary assertion"
      echo "PASS  restore-parser-builtin-branch compiles, then turns only parser ownership red"
      ;;

    narrow-checker-builtin-hint)
      build_syntax_mutant "$1" "$cc_jobs"
      local mutant_bin="$mdir/compiler.jar"
      if [ -n "$dawnc" ]; then mutant_bin="$mdir/dawnc"; fi
      capture_checker_jar "$mutant_bin" "$builtin_boundary_fixture" \
        "$mdir/boundary.out"
      assert_checker_exact "$mdir/boundary.out" "$builtin_boundary_expected" \
        "only singleton nullary builtin constructors get the alias hint" ||
        fail "narrow-checker-builtin-hint mutant crossed the boundary assertion"
      capture_checker_jar "$mutant_bin" "$builtin_hint_fixture" \
        "$mdir/hint.out"
      if assert_checker_exact "$mdir/hint.out" "$builtin_hint_expected" \
          "all compiler-owned nongeneric aliases must share the checker hint" \
          > "$mdir/assert.out" 2>&1; then
        fail "narrow-checker-builtin-hint mutant stayed green"
      fi
      if ! assertion_failed_exactly "$mdir/assert.out" \
          "all compiler-owned nongeneric aliases must share the checker hint" \
          "$mdir/assert.expected"; then
        cat "$mdir/assert.out" >&2
        fail "narrow-checker-builtin-hint mutant missed its owning assertion"
      fi
      echo "PASS  narrow-checker-builtin-hint compiles, then turns only uniform hints red"
      ;;

    drop-builtin-alias-boundary)
      build_syntax_mutant "$1" "$cc_jobs"
      local mutant_bin="$mdir/compiler.jar"
      if [ -n "$dawnc" ]; then mutant_bin="$mdir/dawnc"; fi
      capture_checker_jar "$mutant_bin" "$builtin_hint_fixture" \
        "$mdir/hint.out"
      assert_checker_exact "$mdir/hint.out" "$builtin_hint_expected" \
        "all compiler-owned nongeneric aliases must share the checker hint" ||
        fail "drop-builtin-alias-boundary mutant crossed the uniform-hint assertion"
      capture_checker_jar "$mutant_bin" "$builtin_boundary_fixture" \
        "$mdir/boundary.out"
      if assert_checker_exact "$mdir/boundary.out" "$builtin_boundary_expected" \
          "only singleton nullary builtin constructors get the alias hint" \
          > "$mdir/assert.out" 2>&1; then
        fail "drop-builtin-alias-boundary mutant stayed green"
      fi
      if ! assertion_failed_exactly "$mdir/assert.out" \
          "only singleton nullary builtin constructors get the alias hint" \
          "$mdir/assert.expected"; then
        cat "$mdir/assert.out" >&2
        fail "drop-builtin-alias-boundary mutant missed its owning assertion"
      fi
      echo "PASS  drop-builtin-alias-boundary compiles, then turns only nominal boundaries red"
      ;;

    *) fail "no assertion for mutant $1" ;;
  esac
  rm -rf "$mdir/selfhost" "$mdir/compiler-plan" "$mdir/dawnc" "$mdir/compiler.jar"
}

if [ -n "$only" ]; then
  only_jobs=1
  if [ -n "$dawnc" ]; then only_jobs="$(detect_jobs)"; fi
  found=0
  for name in "${mutants[@]}"; do
    if [ "$name" = "$only" ]; then
      syntax_phase_begin syntax-small-contract
      run_syntax_mutant "$name" "$only_jobs"
      syntax_phase_end syntax-small-contract
      found=1
    fi
  done
  [ "$found" -eq 1 ] || fail "no mutant named $only"
else
  shard_begin syntax-small-contract
  selected=()
  position=0
  for name in "${mutants[@]}"; do
    if ! shard_skips "$position"; then
      selected+=("$name")
    fi
    position=$((position + 1))
  done
  if [ -n "$dawnc" ] && [ "${#selected[@]}" -gt 1 ]; then
    jobs="$(detect_jobs)"
    if [ "$jobs" -gt 1 ]; then
      mkdir -p "$work/workers"
      pool_pids=()
      pool_running=0
      for name in "${selected[@]}"; do
        while [ "$pool_running" -ge "$jobs" ]; do
          wait -n || true
          pool_running=$((pool_running - 1))
        done
        (
          rc=0
          ( run_syntax_mutant "$name" 1 ) > "$work/workers/$name.out" 2> "$work/workers/$name.err" || rc=$?
          printf '%s\n' "$rc" > "$work/workers/$name.rc"
        ) &
        pool_pids+=("$!")
        pool_running=$((pool_running + 1))
      done
      for pid in "${pool_pids[@]}"; do
        wait "$pid" || true
      done
      for name in "${selected[@]}"; do
        rc="$(cat "$work/workers/$name.rc" 2>/dev/null || echo 1)"
        if [ "$rc" != "0" ]; then
          [ -s "$work/workers/$name.out" ] && cat "$work/workers/$name.out"
          [ -s "$work/workers/$name.err" ] && cat "$work/workers/$name.err" >&2
          exit "$rc"
        fi
        shard_record "$name"
        cat "$work/workers/$name.out"
      done
    else
      for name in "${selected[@]}"; do
        shard_record "$name"
        run_syntax_mutant "$name" 1
      done
    fi
  else
    single_jobs=1
    if [ -n "$dawnc" ]; then single_jobs="$(detect_jobs)"; fi
    for name in "${selected[@]}"; do
      shard_record "$name"
      run_syntax_mutant "$name" "$single_jobs"
    done
  fi
  shard_report "${#mutants[@]}"

  if [ -n "$dawnc" ]; then
    echo "NOTE  pattern-or-contract skipped under --dawnc (remains on JVM chain)"
    "$root/scripts/for-pattern-contract/run.sh" --dawnc "$dawnc" --shard "$shard_index/$shard_total"
  else
    "$root/scripts/pattern-or-contract/run.sh" --shard "$shard_index/$shard_total"
    "$root/scripts/for-pattern-contract/run.sh" --shard "$shard_index/$shard_total"
  fi
fi
