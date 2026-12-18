#!/usr/bin/env bash
# Hold range bound order in shared Core and against one absolute runtime oracle.
# Every compiler runs the same assertions before its red set is classified.
#
#   ./scripts/range-bound-order-contract/run.sh
#   ./scripts/range-bound-order-contract/run.sh --dawnc <native dawnc>
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/range-bound-order-contract"
probe="$root/scripts/spike-native/eval_order.dawn"
expect="$root/scripts/spike-native/eval_order.expect"
cc_bin=${CC:-cc}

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
  dawn="$dawnc"
else
  dawn=${DAWN_BIN:-"$root/bin/dawn"}
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/range-bound-order-contract.XXXXXX")
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mutation=restore-upper-first
owner_assertion=range_bound_order_is_lower_first
control_assertion=range_bounds_are_once_before_loop
python3 "$here/matrix_check.py" --self-test
python3 "$here/matrix_check.py" "$here/matrix.txt"
python3 "$here/core_check.py" --self-test

version_answers() { # output-file
  local output=$1 lines
  lines=$(wc -l < "$output" | tr -d ' ')
  if [ -n "$dawnc" ]; then
    [ "$lines" -eq 1 ] && grep -Eq '^dawnc [^[:space:]].*$' "$output"
  else
    [ "$lines" -eq 1 ] && grep -Eq '^dawn [^[:space:]].*$' "$output"
  fi
}
if [ -n "$dawnc" ]; then
  printf 'dawnc self-test\n' > "$work/version-good"
else
  printf 'dawn self-test\n' > "$work/version-good"
fi
: > "$work/version-empty"
printf 'compiler self-test\n' > "$work/version-wrong"
version_answers "$work/version-good" || fail "version output shape rejects dawn output"
if version_answers "$work/version-empty"; then
  fail "version output shape accepts empty output"
fi
if version_answers "$work/version-wrong"; then
  fail "version output shape accepts an unrelated line"
fi

compile_c() { # compiler output-c output-bin
  local compiler=$1 c_out=$2 bin_out=$3
  local emit_cmd="__emitc"
  if [ -n "$dawnc" ]; then
    emit_cmd="emitc"
  fi
  "$compiler" "$emit_cmd" --std "$root/std" "$probe" -o "$c_out" > "$c_out.emit" 2>&1 &&
    "$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
      -Wall -Wextra -Werror -Wno-unused-variable -Wno-unused-but-set-variable \
      -Wno-unused-parameter -Wno-unused-label -Wno-parentheses-equality -I "$root/runtime/c" \
      -o "$bin_out" "$c_out" "$root/runtime/c/dawn_rt.c" -lm \
      > "$c_out.cc" 2>&1
}

build_native_compiler() { # source-dir output-bin build-log
  local source_dir=$1 output_bin=$2 build_log=$3
  local c_dir="$output_bin.units"
  rm -rf "$c_dir"
  python3 - "$source_dir/dawn.toml" <<'PY'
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
  if ! "$dawnc" emitc "$source_dir/src/nmain.dawn" --split "$c_dir" --std "$root/std" \
      > "$build_log" 2>&1; then
    return 1
  fi
  python3 - "$c_dir" "$root/runtime/c" "$output_bin" >> "$build_log" 2>&1 <<'PY'
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import sys
import tempfile

units_dir = Path(sys.argv[1])
rt_dir = Path(sys.argv[2])
out_bin = sys.argv[3]
cc = os.environ.get("CC") or "cc"
avail = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
jobs = max(1, min(avail, 4))

srcs = sorted(units_dir.glob("tu*.c"))
if not srcs:
    srcs = [units_dir / "main.c"]
srcs.append(rt_dir / "dawn_rt.c")

flags = [
    "-std=c11", "-Wno-parentheses-equality", "-O0", "-fwrapv", "-fexceptions",
    "-fno-strict-aliasing", "-ffp-contract=off", "-pthread",
    "-I", str(units_dir), "-I", str(rt_dir),
]

with tempfile.TemporaryDirectory(prefix="dawn-range-cc-") as objdir:
    items = [(p.stat().st_size, idx, str(p), os.path.join(objdir, f"{idx:03d}.o"))
             for idx, p in enumerate(srcs)]

    def compile_one(item):
        _, _, src, obj = item
        return subprocess.run([cc] + flags + ["-c", src, "-o", obj]).returncode

    with ThreadPoolExecutor(max_workers=min(jobs, len(items))) as pool:
        rcs = list(pool.map(compile_one, sorted(items, reverse=True)))
    for rc in rcs:
        if rc != 0:
            sys.exit(rc)

    objs = [obj for _, _, _, obj in sorted(items, key=lambda item: item[1])]
    link = subprocess.run([cc] + flags + ["-o", out_bin] + objs + ["-lm"])
    sys.exit(link.returncode)
PY
}

assess() { # compiler tag
  local compiler=$1 tag=$2 dir core order_ok control_ok jvm_rc native_rc
  dir="$work/assess-$tag"
  mkdir -p "$dir/core"
  order_ok=1
  control_ok=1

  if "$compiler" __lower --std "$root/std" --dump "$dir/core" "$probe" \
      > "$dir/lower.out" 2> "$dir/lower.err"; then
    core="$dir/core/eval_order.core"
    [ -f "$core" ] || { order_ok=0; control_ok=0; }
    if [ -f "$core" ]; then
      python3 "$here/core_check.py" order "$core" \
        > "$dir/core-order.out" 2> "$dir/core-order.err" || order_ok=0
      python3 "$here/core_check.py" control "$core" \
        > "$dir/core-control.out" 2> "$dir/core-control.err" || control_ok=0
    fi
  else
    order_ok=0
    control_ok=0
  fi

  if [ -z "$dawnc" ]; then
    jvm_rc=0
    "$compiler" run --std "$root/std" "$probe" \
      > "$dir/jvm.out" 2> "$dir/jvm.err" || jvm_rc=$?
    [ "$jvm_rc" -eq 0 ] || order_ok=0
    cmp -s "$expect" "$dir/jvm.out" || order_ok=0
  fi

  if compile_c "$compiler" "$dir/probe.c" "$dir/probe.bin"; then
    native_rc=0
    "$dir/probe.bin" > "$dir/native.out" 2> "$dir/native.err" || native_rc=$?
    [ "$native_rc" -eq 0 ] || order_ok=0
    cmp -s "$expect" "$dir/native.out" || order_ok=0
    if [ -z "$dawnc" ]; then
      cmp -s "$dir/jvm.out" "$dir/native.out" || order_ok=0
      cmp -s "$dir/jvm.err" "$dir/native.err" || order_ok=0
      [ "$jvm_rc" -eq "$native_rc" ] || order_ok=0
    else
      [ ! -s "$dir/native.err" ] || order_ok=0
    fi
  else
    order_ok=0
  fi

  if [ "$order_ok" -eq 1 ]; then
    echo "$owner_assertion PASS"
  else
    echo "$owner_assertion FAIL"
  fi
  if [ "$control_ok" -eq 1 ]; then
    echo "$control_assertion PASS"
  else
    echo "$control_assertion FAIL"
  fi
}

reds_of() { # compiler mutation
  local name state
  assess "$1" "$2" | while read -r name state; do
    if [ "$state" = FAIL ]; then printf 'red\t%s\t%s\n' "$2" "$name"; fi
  done
}

"$dawn" --version > /dev/null
baseline=$(assess "$dawn" baseline)
printf '%s\n' "$baseline" | while read -r name state; do
  [ "$state" = PASS ] || fail "$name: the real compiler does not satisfy the contract"
done
printf '%s\n' "$baseline" | sed 's/ PASS$//;s/^/OK   /'

mutant="$work/$mutation"
mkdir -p "$mutant"
cp -R "$root/selfhost" "$mutant/selfhost"
ln -s "$root/packages" "$mutant/packages"
ln -s "$root/compiler-plan" "$mutant/compiler-plan"
python3 "$here/mutate.py" "$mutation" "$mutant"

if [ -n "$dawnc" ]; then
  if ! build_native_compiler "$mutant/selfhost" "$mutant/dawn" "$mutant/build.out"; then
    cat "$mutant/build.out" >&2
    fail "$mutation mutant did not compile"
  fi
  if ! "$mutant/dawn" --version > "$mutant/version.out" 2>&1; then
    cat "$mutant/version.out" >&2
    fail "$mutation mutant compiled but --version exited nonzero"
  fi
  if ! version_answers "$mutant/version.out"; then
    cat "$mutant/version.out" >&2
    fail "$mutation mutant --version did not print one dawn version line"
  fi
else
  if ! "$dawn" build "$mutant/selfhost" -o "$mutant/compiler.jar" \
      > "$mutant/build.out" 2>&1; then
    cat "$mutant/build.out" >&2
    fail "$mutation mutant did not compile"
  fi
  if ! java -XX:-UsePerfData -Xss512m -Xmx2g -jar "$mutant/compiler.jar" --version \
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
exec java -XX:-UsePerfData -Xss512m -Xmx2g -jar "$mutant/compiler.jar" "\$@"
EOF
  chmod +x "$mutant/dawn"
fi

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
[ "$control" = "$control_assertion" ] || fail "the control changed"
if grep -Fq $'\t'"$control" "$observed"; then
  fail "the counted mutant reddened the static control"
fi

echo "PASS  $mutation builds, answers --version, and turns only $owner red"
if [ -n "$dawnc" ]; then
  echo "range bound order contract ok (--dawnc: native Core, C emit, and mutant verified; JVM run leg skipped under --dawnc)"
else
  echo "range bound order contract ok"
fi
