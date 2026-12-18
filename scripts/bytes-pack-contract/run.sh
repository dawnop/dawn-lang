#!/usr/bin/env bash
# Contract test for the pack/unpack primitives, `bytes_pack_int`,
# `bytes_unpack_int`, `bytes_pack_float` and `bytes_unpack_float`
# (docs/bulk-array-bytes-design.md, section 3).
#
#   ./scripts/bytes-pack-contract/run.sh
#   ./scripts/bytes-pack-contract/run.sh --dawnc <native dawnc>
#
# There is no `--record`. `expected.txt` is the answer the written semantics
# give (byte order is the argument's, packing wraps to the low bits, unpacking
# sign- or zero-extends, a bad width or a ragged length panics with a fixed
# sentence; floats: width 8 is bit-exact, width 4 is IEEE round to nearest
# even), worked out from the design rather than taken from a run: the integer
# lines by hand, the float lines by an independent model (Python's struct for
# the raw IEEE bits, ctypes.c_float for the C narrowing), never by a backend:
# a recording would be a report of what a backend does, and the point is a
# check on it. Change what the probe prints and edit the file to match.
#
# The primitives name `Array`, which only std can, so as in
# scripts/array-contract the harness builds a copy of std/ with bytespack.dawn
# dropped in and compiles probe.dawn, an ordinary user module, against it. The
# same probe runs on both backends and both must equal expected.txt, which
# also makes them equal to each other: the JVM runtime (rtclasses.dawn, a
# ByteBuffer loop) and the native one (dawn_rt.c) share no code.
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/bytes-pack-contract"
cc_bin="${CC:-cc}"
# the runtime the native leg links; overridable so a negative control can hand
# it a deliberately broken copy without touching the tree
rt_dir="${BYTES_PACK_RT_DIR:-$root/runtime/c}"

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
else
  # warm the toolchain first: bin/dawn announces a rebuild on stderr
  "$root/bin/dawn" --version > /dev/null

  java_bin="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn")"
  compiler_jvm_opts=(-XX:-UsePerfData -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g)
  run_dawn() {
    "$java_bin" "${compiler_jvm_opts[@]}" -jar "$root/build/dawn-selfhost.jar" "$@"
  }
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cp "$root"/std/*.dawn "$root/std/modules.txt" "$work/"
for d in "$root"/std/*/; do if [ -d "$d" ]; then cp -r "$d" "$work/"; fi; done
cp "$here/bytespack.dawn" "$work/"
echo bytespack >> "$work/modules.txt"

# Run the independent JVM leg (default mode only), native leg, and
# comptime-bytes contract concurrently, then replay outputs in exact original
# order (fail-closed).
jvm_pid=""
if [ -z "$dawnc" ]; then
  (
    set +e
    (
      set -euo pipefail
      run_dawn run --std "$work" "$here/probe.dawn" > "$work/jvm.out"
      if ! diff -u "$here/expected.txt" "$work/jvm.out"; then
        echo "FAIL: the JVM backend disagrees with the written semantics" >&2
        exit 1
      fi
    ) > "$work/jvm.task.out" 2> "$work/jvm.task.err"
    printf '%s\n' "$?" > "$work/jvm.rc"
  ) &
  jvm_pid=$!
fi

(
  set +e
  (
    set -euo pipefail
    if [ -n "$dawnc" ]; then
      dawn_emitc "$root" "$dawnc" --std "$work" "$here/probe.dawn" -o "$work/probe.c"
    else
      run_dawn __emitc --std "$work" "$here/probe.dawn" -o "$work/probe.c"
    fi
    "$cc_bin" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
      -Wall -Wextra -Werror \
      -Wno-unused-variable -Wno-unused-but-set-variable \
      -Wno-unused-parameter -Wno-unused-label -Wno-parentheses-equality \
      -I "$rt_dir" \
      -o "$work/probe" "$work/probe.c" "$rt_dir/dawn_rt.c" -lm
    "$work/probe" > "$work/native.out"
    if ! diff -u "$here/expected.txt" "$work/native.out"; then
      echo "FAIL: the native backend disagrees with the written semantics" >&2
      exit 1
    fi
  ) > "$work/native.task.out" 2> "$work/native.task.err"
  printf '%s\n' "$?" > "$work/native.rc"
) &
native_pid=$!

(
  set +e
  if [ -n "$dawnc" ]; then
    DAWNC_BIN="$dawnc" "$root/scripts/comptime-bytes-contract/run.sh" --native-host > "$work/comptime.out" 2> "$work/comptime.err"
  else
    "$root/scripts/comptime-bytes-contract/run.sh" > "$work/comptime.out" 2> "$work/comptime.err"
  fi
  printf '%s\n' "$?" > "$work/comptime.rc"
) &
comptime_pid=$!

if [ -n "$jvm_pid" ]; then
  wait "$jvm_pid" 2>/dev/null || true
fi
wait "$native_pid" 2>/dev/null || true

bytes_pack_fail=0
legs=(native)
if [ -z "$dawnc" ]; then
  legs=(jvm native)
fi
for leg in "${legs[@]}"; do
  if [ -s "$work/$leg.task.out" ]; then cat "$work/$leg.task.out"; fi
  if [ -s "$work/$leg.task.err" ]; then cat "$work/$leg.task.err" >&2; fi
  if [ ! -f "$work/$leg.rc" ] || [ "$(cat "$work/$leg.rc")" != 0 ]; then
    bytes_pack_fail=1
  fi
done

if [ "$bytes_pack_fail" != 0 ]; then
  kill "$comptime_pid" 2>/dev/null || true
  wait "$comptime_pid" 2>/dev/null || true
  exit 1
fi

if [ -n "$dawnc" ]; then
  echo "PASS  bytes_pack/unpack int and float: $(wc -l < "$here/expected.txt") lines, native (--dawnc: JVM leg skipped; comptime-bytes --native-host)"
else
  echo "PASS  bytes_pack/unpack int and float: $(wc -l < "$here/expected.txt") lines, JVM and native"
fi

wait "$comptime_pid" 2>/dev/null || true
if [ -s "$work/comptime.out" ]; then cat "$work/comptime.out"; fi
if [ -s "$work/comptime.err" ]; then cat "$work/comptime.err" >&2; fi
if [ ! -f "$work/comptime.rc" ] || [ "$(cat "$work/comptime.rc")" != 0 ]; then
  exit 1
fi
