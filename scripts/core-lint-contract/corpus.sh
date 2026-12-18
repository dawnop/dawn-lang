#!/usr/bin/env bash
# Core lint over everything the tree compiles: zero violations is the claim.
#
#   ./scripts/core-lint-contract/corpus.sh            # spike-native corpus + selfhost
#   ./scripts/core-lint-contract/corpus.sh --jobs 4
#   ./scripts/core-lint-contract/corpus.sh --dawnc <native dawnc> --jobs 4
#
# Why this exists beside run.py. run.py proves each rule can go red; this
# proves none of them goes red on a program that is right. A lint that flags
# good Core gets switched off, and then it proves nothing, so the false-positive
# count is measured on the widest inputs the tree has: every
# scripts/spike-native entry on both backends (std plus stdext/raw, the way
# spike-native/run.sh compiles them, `.jvm-only` entries on the JVM alone), and
# the compiler itself -- JVM `__emit selfhost` and native `__emitc` of
# selfhost/src/nmain.dawn.
#
# It only compiles. Running the programs is spike-native/run.sh's job, and the
# lint runs at compile time, so a compile is the whole of what it can say.
# DAWN_CORE_LINT=1 is set for every compile; a compile that fails for any
# other reason is reported too, because a lint that crashed is not a lint
# that passed.
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
sn="$root/scripts/spike-native"
jobs=4
dawnc="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --jobs)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: corpus.sh [--jobs N] [--dawnc <native dawnc>]" >&2; exit 2; }
      jobs=$2
      shift 2
      ;;
    --jobs=*)
      jobs="${1#--jobs=}"
      [ -n "$jobs" ] || { echo "usage: corpus.sh [--jobs N] [--dawnc <native dawnc>]" >&2; exit 2; }
      shift
      ;;
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: corpus.sh [--jobs N] [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: corpus.sh [--jobs N] [--dawnc <native dawnc>]" >&2; exit 2; }
      shift
      ;;
    *)
      echo "usage: corpus.sh [--jobs N] [--dawnc <native dawnc>]" >&2
      exit 2
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/core-lint-corpus.XXXXXX")
trap 'rm -rf "$work"' EXIT

cd "$root"
if [ -z "$dawnc" ]; then
  "$root/bin/dawn" --version > /dev/null
fi
std="$work/std"
mkdir -p "$std"
cp "$root"/std/*.dawn "$root/std/modules.txt" "$std/"
for d in "$root"/std/*/; do if [ -d "$d" ]; then cp -r "$d" "$std/"; fi; done
cp "$sn/stdext/raw.dawn" "$std/"
echo raw >> "$std/modules.txt"

export DAWN_CORE_LINT=1 root sn std work dawnc

one() {
  local name=$1 prog
  if [ -f "$sn/$name.dawn" ]; then prog="$sn/$name.dawn"; else prog="$sn/$name"; fi
  local rc=0
  if [ -z "$dawnc" ]; then
    "$root/bin/dawn" __emit --std "$std" "$prog" -o "$work/$name.classes" \
      > "$work/$name.jvm.log" 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || echo "FAIL $name jvm" >> "$work/failures"
  fi
  if [ ! -f "$sn/$name.jvm-only" ]; then
    rc=0
    if [ -n "$dawnc" ]; then
      "$dawnc" emitc --std "$std" "$prog" -o "$work/$name.c" \
        > "$work/$name.c.log" 2>&1 || rc=$?
    else
      "$root/bin/dawn" __emitc --std "$std" "$prog" -o "$work/$name.c" \
        > "$work/$name.c.log" 2>&1 || rc=$?
    fi
    [ "$rc" -eq 0 ] || echo "FAIL $name c" >> "$work/failures"
  fi
}
export -f one
: > "$work/failures"

started=$(date +%s)
entries=$(grep -v '^#' "$sn/matrix.txt" | grep -v '^$')
count=$(printf '%s\n' "$entries" | wc -l | tr -d ' ')
printf '%s\n' "$entries" | xargs -P "$jobs" -I{} bash -c 'one "$@"' _ {}

if [ -n "$dawnc" ]; then
  cp -R "$root/selfhost" "$work/selfhost"
  ln -s "$root/compiler-plan" "$work/compiler-plan"
  ln -s "$root/packages" "$work/packages"
  python3 - "$work/selfhost/dawn.toml" <<'PY'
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
  rc=0
  "$dawnc" emitc "$work/selfhost/src/nmain.dawn" -o "$work/nmain.c" > "$work/nmain.c.log" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || echo "FAIL selfhost/src/nmain.dawn c" >> "$work/failures"
else
  rc=0
  "$root/bin/dawn" __emit selfhost -o "$work/selfhost.classes" > "$work/selfhost.jvm.log" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || echo "FAIL selfhost jvm" >> "$work/failures"
  rc=0
  "$root/bin/dawn" __emitc selfhost/src/nmain.dawn -o "$work/nmain.c" > "$work/nmain.c.log" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || echo "FAIL selfhost/src/nmain.dawn c" >> "$work/failures"
fi

elapsed=$(( $(date +%s) - started ))
if [ -s "$work/failures" ]; then
  while read -r _ name backend; do
    base=${name##*/}
    case "$name" in
      selfhost) log="$work/selfhost.jvm.log" ;;
      selfhost/src/nmain.dawn) log="$work/nmain.c.log" ;;
      *) log="$work/$base.$backend.log" ;;
    esac
    echo "FAIL: $name ($backend)" >&2
    head -20 "$log" >&2
  done < "$work/failures"
  echo "FAIL: $(wc -l < "$work/failures" | tr -d ' ') compile(s) failed under DAWN_CORE_LINT=1" >&2
  exit 1
fi
if [ -n "$dawnc" ]; then
  echo "PASS  core lint (--dawnc): $count spike-native entries (C backend, non-jvm-only) and nmain.dawn, no violation (JVM __emit leg skipped, ${elapsed}s)"
else
  echo "PASS  core lint: $count spike-native entries on both backends and the compiler itself, no violation (${elapsed}s)"
fi
