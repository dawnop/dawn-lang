#!/usr/bin/env bash
# Differential test for packages/inflate against java.util.zip.
#
#   ./scripts/inflate-contract/run.sh
#   ./scripts/inflate-contract/run.sh --dawnc <native dawnc> [--skip-jvm]
#   ./scripts/inflate-contract/run.sh --jvm-only
#
# Java compresses, Dawn decompresses. That direction is the point: a round
# trip through one implementation proves only that it agrees with itself, and
# what has to hold is that this reads archives someone else wrote.
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/inflate-contract"

dawnc="${DAWNC_BIN:-}"
skip_jvm=0
jvm_only=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2; exit 2; }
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
    *)
      echo "usage: run.sh [--dawnc <native dawnc>] [--skip-jvm | --jvm-only]" >&2
      exit 2
      ;;
  esac
done

if [ "$skip_jvm" -eq 1 ] && [ "$jvm_only" -eq 1 ]; then
  echo "error: --skip-jvm and --jvm-only are mutually exclusive" >&2
  exit 2
fi
if [ "$jvm_only" -eq 1 ] && [ -n "$dawnc" ]; then
  echo "error: --jvm-only cannot be combined with --dawnc / DAWNC_BIN" >&2
  exit 2
fi

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
  skip_jvm=1
fi

run_jvm=1
run_native=1
if [ "$skip_jvm" -eq 1 ]; then
  run_jvm=0
fi
if [ "$jvm_only" -eq 1 ]; then
  run_native=0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if [ "$run_jvm" -eq 1 ]; then
  mkdir -p "$work/src"
  cp "$here/probe.dawn" "$work/src/main.dawn"
  cp "$here/gzip_cases.dawn" "$work/src/gzip_cases.dawn"
  cat > "$work/dawn.toml" <<TOML
schema = 1
name = "inflate_contract"

[deps]
inflate = "$root/packages/inflate"
TOML

  # a real source file: hundreds of KB of text, which is what makes the level
  # 6/9 cases dynamic-Huffman rather than a toy
  out="$("$root/bin/dawn" run "$work" -- "$root/selfhost/src/check/types.dawn")"

  if [ "$(printf '%s\n' "$out" | tail -n 1)" != "mismatches 0" ]; then
    printf '%s\n' "$out" >&2
    echo "FAIL: packages/inflate disagrees with java.util.zip" >&2
    exit 1
  fi

  echo "PASS  packages/inflate reads what java.util.zip writes"
fi

# The member-framing corpus is pure Dawn, so run the exact same source through
# both backends. The Java differential above cannot do this because its oracle
# imports java.util.zip, which the native backend correctly refuses.
mkdir -p "$work/pure/src"
cp "$here/native.dawn" "$work/pure/src/main.dawn"
cp "$here/gzip_cases.dawn" "$work/pure/src/gzip_cases.dawn"
cat > "$work/pure/dawn.toml" <<TOML
schema = 1
name = "inflate_gzip_contract"

[deps]
inflate = "$root/packages/inflate"
TOML

pure_jvm="$work/pure.jvm"
if [ "$run_jvm" -eq 1 ]; then
  "$root/bin/dawn" run "$work/pure" > "$pure_jvm"
  if [ "$(tail -n 1 "$pure_jvm")" != "mismatches 0" ]; then
    cat "$pure_jvm" >&2
    echo "FAIL: gzip member boundaries failed on the JVM backend" >&2
    exit 1
  fi
  if [ "$run_native" -eq 0 ]; then
    echo "PASS  gzip member boundaries pass on the JVM backend"
  fi
fi

if [ "$run_native" -eq 1 ]; then
  dawn_emitc "$root" "$dawnc" "$work/pure" -o "$work/pure.c" > /dev/null
  "${CC:-cc}" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    -Wall -Wextra -Werror -Wno-unused-variable -Wno-unused-but-set-variable \
    -Wno-unused-parameter -Wno-unused-label -Wno-parentheses-equality \
    -I "$root/runtime/c" -o "$work/pure.bin" "$work/pure.c" "$root/runtime/c/dawn_rt.c" -lm
  "$work/pure.bin" > "$work/pure.native"
  if [ "$run_jvm" -eq 1 ]; then
    if ! diff -u "$pure_jvm" "$work/pure.native"; then
      echo "FAIL: gzip member boundaries differ between JVM and native" >&2
      exit 1
    fi
    echo "PASS  gzip member boundaries agree on JVM and native"
  else
    if [ "$(tail -n 1 "$work/pure.native")" != "mismatches 0" ]; then
      cat "$work/pure.native" >&2
      echo "FAIL: gzip member boundaries failed on the native backend" >&2
      exit 1
    fi
    echo "PASS  gzip member boundaries pass natively (--dawnc/--skip-jvm: JVM leg skipped)"
  fi
fi

if [ "$run_native" -eq 1 ]; then
  # The fetcher's checksums at byte speed, natively (perf-native-zip).
  #
  # pkgfetch runs CRC-32 over every zip entry and SHA-256 over the whole
  # unpacked tree. Both read a `List` per input byte until sha2 2.0.1 and
  # inflate 3.1.1, and the native `dawn add` of a 234 MB zip took 94 s against
  # 12 s on the JVM. 64 MiB through both now takes about 2 s natively and took
  # 26 to 40 s before, so 10 s is far from the fixed code and still red on a
  # return of per-byte `List` reads. The digests must match Python's.
  mkdir -p "$work/sums/src"
  cp "$here/checksums.dawn" "$work/sums/src/main.dawn"
  cat > "$work/sums/dawn.toml" <<TOML
schema = 1
name = "inflate_checksum_speed"

[deps]
inflate = "$root/packages/inflate"
sha2 = "$root/packages/sha2"
TOML
  dawn_emitc "$root" "$dawnc" "$work/sums" -o "$work/sums.c" > /dev/null
  "${CC:-cc}" -std=c11 -O2 -fwrapv -fexceptions -fno-strict-aliasing -ffp-contract=off -pthread \
    -I "$root/runtime/c" -o "$work/sums.bin" "$work/sums.c" "$root/runtime/c/dawn_rt.c" -lm
  sums_want="$(python3 -c '
import hashlib, zlib
mb = bytes((i * 7 + 3) & 0xFF for i in range(1 << 20))
h = hashlib.sha256()
for _ in range(64):
    h.update(mb)
print("crc32", zlib.crc32(mb))
print("sha256", h.hexdigest())
')"
  if sums_got="$( (ulimit -v 4000000 && timeout 10 "$work/sums.bin" 64) 2>&1)" &&
      [ "$sums_got" = "$sums_want" ]; then
    echo "PASS  CRC-32 and SHA-256 of 64 MiB match zlib and hashlib natively within 10 s"
  else
    printf '%s\n' "$sums_got" | sed 's/^/  | /' >&2
    echo "FAIL: native CRC-32 and SHA-256 of 64 MiB were wrong or took over 10 s" >&2
    exit 1
  fi
fi

# Every rule below has a live behavioral mutant. A mutant must compile and run;
# only the named contract failure counts as a red gate, so a stale replacement
# or an unrelated compiler error cannot masquerade as discrimination.
expect_mutant_red() { # name, expected failure label
  local name expected safe mutant
  name=$1
  expected=$2
  safe=${name//-/_}
  mutant="$work/mutant-$name"
  mkdir -p "$mutant/packages/inflate" "$mutant/project/src"
  cp -R "$root/packages/inflate/." "$mutant/packages/inflate/"
  cp "$here/native.dawn" "$mutant/project/src/main.dawn"
  cp "$here/gzip_cases.dawn" "$mutant/project/src/gzip_cases.dawn"
  cat > "$mutant/project/dawn.toml" <<TOML
schema = 1
name = "inflate_mutant_$safe"

[deps]
inflate = "$mutant/packages/inflate"
TOML
  # The anchors live in mutate.py, one registered mutation per mutant name, so
  # mutation-anchor-preflight.py proves each one matches exactly once before
  # any build, not only when this contract runs.
  python3 "$here/mutate.py" "$name" "$mutant"
  local runner="$root/bin/dawn"
  if [ -n "$dawnc" ]; then
    runner="$dawnc"
  fi
  if ! "$runner" run "$mutant/project" > "$mutant/out" 2> "$mutant/err"; then
    cat "$mutant/err" >&2
    echo "FAIL: $name mutant did not compile and run" >&2
    exit 1
  fi
  if [ "$(tail -n 1 "$mutant/out")" = "mismatches 0" ]; then
    echo "FAIL: $name mutant stayed green" >&2
    exit 1
  fi
  if ! grep -Fq "$expected" "$mutant/out"; then
    cat "$mutant/out" >&2
    echo "FAIL: $name mutant missed its intended contract: $expected" >&2
    exit 1
  fi
  echo "PASS  $name mutant turns the gzip contract red"
}

if [ "$run_native" -eq 1 ]; then
  expect_mutant_red member-loop 'concatenated members'
  expect_mutant_red final-trailer 'concatenated members'
  expect_mutant_red aggregate-cap 'aggregate cap is not reset'
  expect_mutant_red reserved-flags 'reserved flags in later member'
  expect_mutant_red fhcrc 'bad FHCRC in second member'
  expect_mutant_red fhcrc-origin 'valid FHCRC in second member'
fi

# The compression bomb, in a heap far smaller than the expansion.
#
# A ceiling is only a ceiling if it binds before the memory is spent, and
# nothing about the *answer* can tell the two apart: a limit applied to the
# finished output refuses exactly the same streams, having built them first.
# What tells them apart is the heap. 512MB of expansion against a 256MB heap
# is an OutOfMemoryError for the second and a refusal for the first, so this
# leg is the one that would go red if the check moved back out of the loop.
#
# The bomb is built by Deflater, a megabyte at a time and drained as it goes,
# so the process that makes it never holds the expansion either.
#
# Built to a jar and launched directly, because `dawn run` forks a second JVM
# for the program and DAWN_JVM_OPTS reaches only the compiler's. Pointing the
# heap flag at the wrong process is how this leg first "passed" against a
# deliberately broken ceiling.
if [ "$run_jvm" -eq 1 ]; then
  bomb_out="$work/bomb.txt"
  java=java
  if [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/java" ]; then
    java="$JAVA_HOME/bin/java"
  fi
  "$root/bin/dawn" build "$work" -o "$work/probe.jar" > /dev/null
  if "$java" -XX:-UsePerfData -Xss512m -Xmx256m -jar "$work/probe.jar" --bomb 512 \
      > "$bomb_out" 2>&1 && [ "$(tail -n 1 "$bomb_out")" = "mismatches 0" ]; then
    echo "PASS  a 512MB compression bomb is refused inside a 256MB heap"
  else
    sed 's/^/  | /' "$bomb_out" >&2
    echo "FAIL: the output ceiling did not bind before the memory was spent" >&2
    exit 1
  fi

  # The same bomb with no `cap` at all, through deflate, gzip (alone and after a
  # small member) and zip, in the same heap. Version 2 of the package defaulted
  # to no ceiling, and under that default every one of these is an
  # OutOfMemoryError; the default ceiling has to refuse each of them and say so.
  # This is the leg that goes red if the default is ever put back to `None`.
  default_out="$work/bomb-default.txt"
  if "$java" -XX:-UsePerfData -Xss512m -Xmx256m -jar "$work/probe.jar" --bomb-default 512 \
      > "$default_out" 2>&1 && [ "$(tail -n 1 "$default_out")" = "mismatches 0" ]; then
    echo "PASS  the default ceiling refuses a 512MB bomb inside a 256MB heap, at every entry point"
  else
    sed 's/^/  | /' "$default_out" >&2
    echo "FAIL: the default ceiling did not refuse the bomb at every entry point" >&2
    exit 1
  fi

  # Empty blocks, against a wall clock (security audit item 6).
  #
  # An empty block writes nothing, so the output ceiling never sees it; the only
  # bound on such a stream is how much work the decoder does per block. The
  # decoder used to rebuild both fixed tables for every fixed block, with a table
  # build quadratic in the table size, and 40 000 empty fixed blocks (50 KB) took
  # 90 to 110 s in the toolchain's JVM flags, which is where pkgfetch meets such
  # a stream. Hoisted and linear, they take well under a second, so a 30 s limit
  # is far from both and does not care how loaded the machine is.
  empty_out="$work/empty-fixed.txt"
  if timeout 30 "$java" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -jar "$work/probe.jar" \
      --empty-blocks fixed 40000 > "$empty_out" 2>&1 &&
      [ "$(tail -n 1 "$empty_out")" = "mismatches 0" ]; then
    echo "PASS  40000 empty fixed blocks decode in linear time"
  else
    sed 's/^/  | /' "$empty_out" >&2
    echo "FAIL: 40000 empty fixed blocks did not decode within 30 s" >&2
    exit 1
  fi
fi

# The package fetcher, end to end, in the toolchain's own heap (#405).
#
# Everything above calls the package; this calls `dawn add`, which is where a
# hostile archive actually arrives: a `[deps]` url is fetched and unpacked
# before its d1 hash can be checked. pkgfetch hands the decompressor a byte
# ceiling, and a byte ceiling is only a memory ceiling if the heap can hold
# that many bytes in the decompressor's representation. Its tar.gz ceiling was
# 256 MiB, and a megabyte of gzipped 0xFF took the compiler down with an
# OutOfMemoryError instead of being refused; this leg is red on that tree.
#
# DAWN_JVM_OPTS is cleared so the heap is the one bin/dawn pins, which is the
# heap the promise is about. The pass condition is the ceiling's own words,
# and an OutOfMemoryError anywhere in the output is a failure even if the
# words appear too.
#
# The words have to name pkgfetch's own ceiling, read from its source: a
# refusal by some other limit (inflate's 64 MiB default, say, if pkgfetch ever
# stopped passing `cap`) would also be the ceiling's words, and would leave
# the ceiling pkgfetch actually sets unmeasured. Reading the constant here is
# also what makes this leg one of the gates that see a change to that file.
pkgfetch_src="$root/compiler-plan/src/pkgfetch.dawn"
expanded_limit="$(sed -n 's/^const MAX_EXPANDED_BYTES: Int = \([0-9][0-9]*\)$/\1/p' "$pkgfetch_src")"
if [ -z "$expanded_limit" ]; then
  echo "FAIL: no MAX_EXPANDED_BYTES constant in $pkgfetch_src" >&2
  exit 1
fi
# That only works while the two numbers differ. Were pkgfetch's ceiling ever
# set equal to inflate's default, a pkgfetch that dropped its `cap` would be
# refused in the very same words, and this leg could no longer see it.
deflate_src="$root/packages/inflate/src/deflate.dawn"
default_cap="$(sed -n 's/^pub const DEFAULT_CAP: Int = \([0-9][0-9]*\)$/\1/p' "$deflate_src")"
if [ -z "$default_cap" ] || [ "$default_cap" = "$expanded_limit" ]; then
  echo "FAIL: pkgfetch's MAX_EXPANDED_BYTES ($expanded_limit) must differ from inflate's DEFAULT_CAP (${default_cap:-unreadable})" >&2
  exit 1
fi
pkg_case() { # kind
  local kind=$1 dir="$work/pkg-$1" out add_bin="$root/bin/dawn"
  if [ -n "$dawnc" ]; then
    add_bin="$dawnc"
  fi
  mkdir -p "$dir/proj/src" "$dir/cache"
  printf 'schema = 1\nname = "victim"\nversion = "0.1.0"\n' > "$dir/proj/dawn.toml"
  printf 'pub fn main() -> Unit = ()\n' > "$dir/proj/src/main.dawn"
  python3 "$here/pkgbomb.py" "$kind" "$dir/bomb.$kind" 1024
  out="$dir/out.txt"
  if env -u DAWN_JVM_OPTS DAWN_PKG_CACHE="$dir/cache" \
      "$add_bin" add "file://$dir/bomb.$kind" --dir "$dir/proj" > "$out" 2>&1; then
    sed 's/^/  | /' "$out" >&2
    echo "FAIL: dawn add accepted a 1 GiB $kind bomb" >&2
    exit 1
  fi
  if grep -q 'OutOfMemoryError' "$out" ||
      ! grep -Fq "exceeds the $expanded_limit byte limit (stopped at" "$out"; then
    sed 's/^/  | /' "$out" | grep -v '^  | *at ' >&2
    echo "FAIL: a 1 GiB $kind bomb was not refused by pkgfetch's ceiling in the toolchain heap" >&2
    exit 1
  fi
  echo "PASS  dawn add refuses a 1 GiB $kind bomb by its ceiling, inside the toolchain heap"
}

pkg_case targz
pkg_case zip
if [ "$jvm_only" -eq 1 ]; then
  echo "PASS  inflate contract JVM-only suite (java.util.zip differential, pure JVM framing, Deflater JVM heap legs, JVM dawn add bomb ceilings)"
elif [ "$skip_jvm" -eq 1 ]; then
  echo "PASS  inflate contract native suite (--dawnc/--skip-jvm: gzip framing, 64 MiB checksums, 6 mutants, targz/zip bomb ceilings; java.util.zip differential and Deflater JVM heap legs skipped)"
fi
