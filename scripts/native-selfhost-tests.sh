#!/usr/bin/env bash
# The compiler's own inline tests, on the native backend.
#
# `gates.yml`'s `test-compiler` job runs `./bin/dawn test selfhost`, which is
# the JVM and only the JVM, so every inline test in the compiler was read by one
# backend. That was tolerable while those tests were about data structures. It
# stopped being tolerable on 2026-09-04, when `Console` and `Exit` became
# effects and twenty-four CLI cases moved out of scripts/native-cli-diff.sh
# into selfhost/src/main.dawn and nmain.dawn (docs/effects-design.md §8.1): an
# inline test runs on whichever backend runs `dawn test`, so without this leg
# each moved case would have traded two backends for one.
#
# The target is the native driver's own module graph, not the `selfhost`
# project. This backend refuses `use java` (jsig_refused) and main.dawn,
# jvm/emit, jvm/codegen and jvm/jreflect are built on it, so `dawnc test
# selfhost` is 768 errors -- all of them that refusal, none of them a bug.
# nmain.dawn's graph is the half of selfhost this backend compiles at all, and
# it is the half the moved cases' native halves live in. The JVM half stays
# covered by `./bin/dawn test selfhost`, which is the only place main.dawn's
# parsers can run.
#
# The binary is built the plain way (emitc --split + scripts/cc-units.sh), which is what
# native-cli-diff.sh does when DAWNC_BIN is unset: this leg's subject is the
# tests, not the release artifact.
#
#   ./scripts/native-selfhost-tests.sh              # builds the native driver
#   DAWNC_BIN=/path/to/dawnc ./scripts/native-selfhost-tests.sh   # reuse one
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar
cd "$(dirname "$0")/.."
ROOT=$(pwd)

OUT=${TMPDIR:-/tmp}/native-selfhost-tests.$$
mkdir -p "$OUT"
if [ -z "${KEEP:-}" ]; then trap 'rm -rf "$OUT"' EXIT; fi

resolve_jobs() {
  local raw="${DAWN_NATIVE_TEST_JOBS:-}"
  if [ -n "$raw" ]; then
    case "$raw" in
      ''|*[!0-9]*)
        echo "error: DAWN_NATIVE_TEST_JOBS must be a positive integer, got '$raw'" >&2
        exit 2
        ;;
    esac
    if [ "$raw" -lt 1 ]; then
      echo "error: DAWN_NATIVE_TEST_JOBS must be a positive integer, got '$raw'" >&2
      exit 2
    fi
    printf '%s\n' "$raw"
    return
  fi
  python3 -c 'import os; n = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1); print(max(1, min(n, 4)))'
}

jobs=$(resolve_jobs)

DAWNC=${DAWNC_BIN:-}
if [ -z "$DAWNC" ]; then
  # keep the toolchain's rebuild chatter out of the build below
  ./bin/dawn --version > /dev/null
  echo "building the native driver from selfhost/src/nmain.dawn..."
  # the units compile in parallel (scripts/cc-units.sh, docs/c-tu-split-design.md)
  ./bin/dawn __emitc selfhost/src/nmain.dawn --split "$OUT/nmain"
  CC_JOBS="${CC_JOBS:-$jobs}" scripts/cc-units.sh -o "$OUT/dawnc" "$OUT/nmain"
  DAWNC="$OUT/dawnc"
fi
case "$DAWNC" in /*) ;; *) DAWNC="$ROOT/$DAWNC" ;; esac

real_cc="${CC:-cc}"
test_cc="$real_cc"
if [ "$jobs" -gt 1 ]; then
  cat > "$OUT/par-cc.py" <<'PY'
#!/usr/bin/env python3
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

real_cc = os.environ["DAWN_REAL_CC"]
jobs = int(os.environ["DAWN_PAR_CC_JOBS"])
args = sys.argv[1:]

if any(a in ("-c", "-E", "-S") for a in args):
    os.execvp(real_cc, [real_cc] + args)

flags = []
srcs = []
libs = []
out = None
i = 0
while i < len(args):
    a = args[i]
    if a == "-o" and i + 1 < len(args):
        out = args[i + 1]
        i += 2
    elif a.endswith(".c"):
        srcs.append(a)
        i += 1
    elif a.startswith("-l") or a.startswith("-Wl,"):
        libs.append(a)
        i += 1
    else:
        flags.append(a)
        i += 1

if out is None or len(srcs) <= 1:
    os.execvp(real_cc, [real_cc] + args)

with tempfile.TemporaryDirectory(prefix="dawn-par-cc-") as objdir:
    items = [
        (os.path.getsize(src), idx, src, os.path.join(objdir, f"{idx:03d}.o"))
        for idx, src in enumerate(srcs)
    ]

    def compile_one(item):
        _, _, src, obj = item
        proc = subprocess.run([real_cc] + flags + ["-c", src, "-o", obj])
        return proc.returncode

    # Compile largest translation units first; link strictly in input source order.
    with ThreadPoolExecutor(max_workers=min(jobs, len(items))) as pool:
        rcs = list(pool.map(compile_one, sorted(items, reverse=True)))
    for rc in rcs:
        if rc != 0:
            sys.exit(rc)

    objs = [obj for _, _, _, obj in sorted(items, key=lambda item: item[1])]
    link = subprocess.run([real_cc] + flags + ["-o", out] + objs + libs)
    sys.exit(link.returncode)
PY
  chmod +x "$OUT/par-cc.py"
  test_cc="$OUT/par-cc.py"
fi

# `dawnc test` emits C for the target, builds it with cc and runs it
# (nmain.dawn, build_and_exec), so this needs a C compiler as much as the
# build above does. It runs from the repo root because a handful of these
# tests load the standard library through a relative `--std`, the way
# driver/stdlib's own tests do.
# Prepare the independent raw fixtures before the one existing test build.
# Both metadata qualification paths then share that build's compiler graph.
echo "== Java signature fixtures =="
python3 scripts/java-metadata/semantic.py --prepare-native --out "$OUT/signatures"
native_entry=$(python3 scripts/native-source-tree.py "$OUT/source")
python3 scripts/java-metadata/semantic.py --entry "$native_entry" --out "$OUT/signatures"
echo "== selfhost tests, native backend =="
DAWN_REAL_CC="$real_cc" DAWN_PAR_CC_JOBS="$jobs" CC="$test_cc" \
  DAWN_TEST_JOBS="${DAWN_TEST_JOBS:-$jobs}" \
  DAWN_JAVA_SIGNATURE_WORK="$OUT/signatures" \
  "$DAWNC" test "$native_entry" | tee "$OUT/tests.log"
python3 scripts/java-metadata/semantic.py --native-log "$OUT/tests.log" --out "$OUT/signatures"

# check/identity.dawn used to get a second `dawnc test` of its own, from when
# it was not yet on the native driver's production graph. It is now, and all
# 55 tests that target ran (front/lexer, front/effect_name, check/identity)
# appear with the same labels among nmain's, so the second target only paid
# another emitc and cc for tests already run (2026-09-30).

# Repeat the byte vectors after folding on this native compiler host.
DAWNC_BIN="$DAWNC" "$ROOT/scripts/comptime-bytes-contract/run.sh" --native-host

# Exercise package test ownership through the native driver as well.
python3 scripts/dependency-test-contract/run.py --native-host "$DAWNC"
