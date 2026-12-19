#!/usr/bin/env bash
# Differential for `selfhost run/test/doc/add/__pkghash` against the previous
# release (the N-1 oracle since kotlin-final): stdout+stderr and exit codes
# must match — including the failing-test report shape and the doc JSON byte
# for byte. An intentional CLI-output change lands with an `Emit-Change:`
# line in its commit message, which downgrades the mismatch to a note.
set -euo pipefail

# JVM class emitter; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar
cd "$(dirname "$0")/.."
ROOT=$(pwd)
. scripts/seedjar.sh
# EMITCHANGE_MODE=range turns "the seed" into the change's base toolchain
# (scripts/emitrange.sh); the rest of the script is unchanged.
. scripts/emitrange.sh
range_enter

detect_jobs() {
  local raw="${DAWN_DIFF_JOBS:-}"
  if [ -n "$raw" ]; then
    case "$raw" in
      ''|*[!0-9]*) echo "error: DAWN_DIFF_JOBS must be a positive integer: $raw" >&2; exit 2 ;;
    esac
    [ "$raw" -ge 1 ] || { echo "error: DAWN_DIFF_JOBS must be >= 1: $raw" >&2; exit 2; }
    printf '%s\n' "$raw"
    return
  fi
  local n=4
  if command -v python3 >/dev/null 2>&1; then
    n="$(python3 -c 'import os; print(len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1))' 2>/dev/null || echo 4)"
  elif command -v nproc >/dev/null 2>&1; then
    n="$(nproc 2>/dev/null || echo 4)"
  fi
  [ "$n" -gt 4 ] && n=4
  [ "$n" -lt 1 ] && n=1
  printf '%s\n' "$n"
}

JOBS="$(detect_jobs)"

OUT=${TMPDIR:-/tmp}/selfhost-run-diff.$$
mkdir -p "$OUT/c"
OUT="$(cd "$OUT" && pwd -P)"
trap 'rm -rf "$OUT"' EXIT

# ---- frozen baseline corpus for evolving repo targets ---------------------
#
# Seed feature discipline applies only to the selfhost compiler closure. Repo
# targets exercised here (site, playground, examples/*, plus their local [deps]
# and read-only fixture trees such as docs/ and scripts/tile-*) measure N vs
# N-1 (or N vs base in EMITCHANGE_MODE=range) CLI equivalence on identical
# inputs. Running those targets from HEAD forces the N-1 seed and its older std
# to compile evolving packages/site/examples that adopt newly landed stdlib
# APIs or language features before the next release advances the seed. Extract
# the baseline snapshot offline via `git archive` (removing std/ so each side
# uses its own explicit DAWN_STD) and run both PREV and HEAD inside that same
# directory; fail closed if the baseline ref or any target is missing.
TAG=$(tr -d ' \n' < scripts/seed-release.txt)
TAG=${RANGE_TAG:-$TAG}
if [ "${EMITCHANGE_MODE:-}" = range ]; then
  if ! git -C "$ROOT" rev-parse -q --verify "$TAG^{commit}" > /dev/null; then
    echo "FAIL: range base commit $TAG is not available in this clone; cannot extract frozen corpus" >&2
    exit 1
  fi
  CORPUS_REF="$TAG"
else
  if ! git -C "$ROOT" rev-parse -q --verify "refs/tags/$TAG^{commit}" > /dev/null; then
    echo "FAIL: seed tag $TAG is not available in this clone; cannot extract frozen corpus" >&2
    exit 1
  fi
  CORPUS_REF="refs/tags/$TAG"
fi

FROZEN_ROOT="$OUT/frozen-corpus"
mkdir -p "$FROZEN_ROOT"
if ! git -C "$ROOT" archive --format=tar "$CORPUS_REF" | tar -xf - -C "$FROZEN_ROOT"; then
  echo "FAIL: cannot extract frozen corpus from $CORPUS_REF" >&2
  exit 1
fi
rm -rf "$FROZEN_ROOT/std"

FROZEN_TARGETS=(
  site
  playground
  examples/interop/interop.dawn
  examples/projects/calc.dawn
  examples/effects/handlers.dawn
  examples/text/chars.dawn
  examples/errors/barriers.dawn
  examples/traits/traits.dawn
)
for ft in "${FROZEN_TARGETS[@]}"; do
  if [ ! -e "$FROZEN_ROOT/$ft" ]; then
    echo "FAIL: frozen corpus at $CORPUS_REF is missing target $ft" >&2
    exit 1
  fi
done

# the reference CLI = the previous release's jar, wrapped as one executable.
# It runs from a seed_root: the repo with std/ swapped for the seed's own
# released std (seedjar.sh), because today's std may be one generation ahead
# of the seed's checker. Relative targets resolve through the symlinks
# unchanged. Seeds before #291 find that std off the cwd; a seed from #291 on
# never reads the cwd and takes DAWN_STD instead, so the wrapper names the
# same directory there too, and does not inherit the caller's.
# It runs on bin/dawn's JDK, not PATH's (seedjar.sh seed_java).
SEEDJAR="$(seed_jar)"
case "$SEEDJAR" in
  /*) ;;
  *) SEEDJAR="$(cd "$(dirname "$SEEDJAR")" && pwd -P)/$(basename "$SEEDJAR")" ;;
esac
SEEDJAVA="$(seed_java)"
SEED_STD="$(seed_std_dir)"
case "$SEED_STD" in
  /*) ;;
  *) SEED_STD="$(cd "$SEED_STD" && pwd -P)" ;;
esac
seed_root "$OUT/seed-root"
printf '#!/bin/sh
cd "%s" && DAWN_STD="%s" exec "%s" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -XX:+UseSerialGC -jar "%s" "$@"
' "$OUT/seed-root" "$OUT/seed-root/std" "$SEEDJAVA" "$SEEDJAR" > "$OUT/seed-cli"
chmod +x "$OUT/seed-cli"
DAWN=${DAWN_BIN:-"$OUT/seed-cli"}
printf '#!/bin/sh
cd "%s" && DAWN_STD="%s" exec "%s" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -XX:+UseSerialGC -jar "%s" "$@"
' "$FROZEN_ROOT" "$SEED_STD" "$SEEDJAVA" "$SEEDJAR" > "$OUT/frozen-seed-cli"
chmod +x "$OUT/frozen-seed-cli"
if [ -n "${DAWN_BIN:-}" ]; then
  case "$DAWN_BIN" in
    /*) FROZEN_DAWN="$DAWN_BIN" ;;
    */*) FROZEN_DAWN="$(cd "$(dirname "$DAWN_BIN")" && pwd -P)/$(basename "$DAWN_BIN")" ;;
    *) FROZEN_DAWN="$DAWN_BIN" ;;
  esac
else
  FROZEN_DAWN="$OUT/frozen-seed-cli"
fi
# build the HEAD toolchain up front so rebuild chatter stays out of transcripts,
# then invoke its built JAR directly on bin/dawn's JDK to skip repeating the
# launcher's full-tree SHA-256 stamp 48 times.
./bin/dawn --version > /dev/null
HEAD_JAVA="$(DAWN_LAUNCHER_PRINT_JAVA=1 ./bin/dawn)"
HEAD_JAR="$ROOT/build/dawn-selfhost.jar"
printf '#!/bin/sh
DAWN_STD="${DAWN_STD:-%s}" exec "%s" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g -XX:+UseSerialGC -jar "%s" "$@"
' "$ROOT/std" "$HEAD_JAVA" "$HEAD_JAR" > "$OUT/head-cli"
chmod +x "$OUT/head-cli"
SH=("$OUT/head-cli")
printf '#!/bin/sh
cd "%s" && DAWN_STD="${DAWN_STD:-%s}" exec "%s" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g -XX:+UseSerialGC -jar "%s" "$@"
' "$FROZEN_ROOT" "$ROOT/std" "$HEAD_JAVA" "$HEAD_JAR" > "$OUT/frozen-head-cli"
chmod +x "$OUT/frozen-head-cli"
FROZEN_SH=("$OUT/frozen-head-cli")

. scripts/emitchange.sh
emitchange_load

fail=0
# On a failed check the transcripts below are the only evidence, and $OUT is
# deleted on exit. PR #653 once failed "test playground (with [deps]) differs
# (exits 0 vs 1)" and the rerun passed; nothing in the log said what the
# failing run had printed (and when only the exits differed, the diff step was
# short-circuited, so the diff shown was a previous check's). So print both
# sides (stdout+stderr as captured), bounded to the first and last
# EVIDENCE_HALF lines. EVIDENCE_HALF=0 prints nothing.
EVIDENCE_HALF=${EVIDENCE_HALF:-40}
show_evidence() { # label file
  local n
  n=$(wc -l < "$2")
  echo "---- $1 ($n lines) ----"
  if [ "$n" -le $((EVIDENCE_HALF * 2)) ]; then
    cat "$2"
  else
    head -n "$EVIDENCE_HALF" "$2"
    echo "... $((n - EVIDENCE_HALF * 2)) lines omitted ..."
    tail -n "$EVIDENCE_HALF" "$2"
  fi
}

check_slot() { # id name [gallery-target]
  local id="$1" label="$2" gallery="${3:-}"
  local dir="$OUT/c/$id"
  local k d differs=0
  k="$(cat "$dir/k.rc")"
  d="$(cat "$dir/d.rc")"
  if [ -f "$dir/manifest.diff" ] && [ -s "$dir/manifest.diff" ]; then
    cat "$dir/manifest.diff"
    echo "FAIL: $label manifests differ"
    fail=1
  fi
  diff "$dir/k.txt" "$dir/d.txt" > "$dir/check-diff.txt" || differs=1
  if [ "$k" != "$d" ]; then
    differs=1
  fi
  if ! emit_gate "$label" "$differs" "exits $k vs $d"; then
    head -20 "$dir/check-diff.txt"
    if [ "$EVIDENCE_HALF" -gt 0 ]; then
      show_evidence "reference (previous release), exit $k" "$dir/k.txt"
      show_evidence "HEAD, exit $d" "$dir/d.txt"
      echo "---- end of evidence for $label ----"
    fi
    fail=1
  elif [ "$differs" = 1 ] && [ -n "$gallery" ]; then
    # Settling a declared difference in a gallery example's transcript is not
    # the whole story: scripts/example-main-contract/registry.json pins the
    # same output byte for byte, and a declaration cannot cover that pin.
    # ab116b1 declared `run text/chars example`, this gate noted it, and the
    # stale pin still red CI a day later -- so the settlement itself now runs
    # the registry cases for that example against the head toolchain.
    if ! python3 scripts/example-main-contract/run.py --target "$gallery" \
        > "$dir/registry-pin.txt" 2>&1; then
      echo "FAIL $label is declared, but the example registry does not pin the head output of $gallery"
      echo "     (update scripts/example-main-contract/registry.json in the same batch"
      echo "      as the declaration; the pin is outside every declaration's reach)"
      tail -20 "$dir/registry-pin.txt"
      fail=1
    fi
  fi
}

# ---- prepare all read-only fixtures before fanning out workers ------------
PKG="$OUT/greeter-src"
mkdir -p "$PKG/src"
printf 'schema = 1\nname = "greeter"\nversion = "1.0.0"\n' > "$PKG/dawn.toml"
cat > "$PKG/src/hello.dawn" <<'EOF'
pub fn greet(who: String) -> String = "hello, " ++ who

test "greets" {
  assert greet("x") == "hello, x"
}
EOF
HASH=$("$DAWN" __pkghash "$PKG")
python3 - "$PKG" "$OUT/greeter.zip" <<'EOF'
import os, sys, zipfile
src, dst = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(dst, 'w') as z:
    for root, _, files in os.walk(src):
        for f in sorted(files):
            p = os.path.join(root, f)
            z.write(p, os.path.relpath(p, src))
EOF
APP="$OUT/urlapp"
mkdir -p "$APP/src"
# the dep is consumed under an alias (`g`) that differs from its real name
# (`greeter`) — both compilers must canonicalize imports to the real name
cat > "$APP/dawn.toml" <<EOF
schema = 1
name = "urlapp"

[deps.g]
url = "file://$OUT/greeter.zip"
version = "1.0.0"
hash = "$HASH"
EOF
cat > "$APP/src/main.dawn" <<'EOF'
use g/hello

pub fn main() -> Unit !io = println(hello.greet("packages"))

test "the url dependency is linked" {
  assert hello.greet("a") == "hello, a"
}
EOF

ADDT="$OUT/add-template"
mkdir -p "$ADDT/src"
printf '# my app\nschema = 1\nname = "app"   # keep\n' > "$ADDT/dawn.toml"
printf 'pub fn main() -> Unit !io = println("x")\n' > "$ADDT/src/main.dawn"

cat > "$OUT/failing.dawn" <<'EOF'
fn double(x: Int) -> Int = x * 2

test "doubling four" {
  assert double(4) == 8
}

test "a deliberate failure" {
  assert double(3) == 7
}
EOF

cat > "$OUT/effects_doc.dawn" <<'EOF'
## Answer questions from ambient context.
pub effect Ask {
  ## The context's number.
  fn ask(prompt: String) -> Int
  fn tell(n: Int) -> Unit
}

effect Hidden {
  fn peek() -> Int
}

pub fn main() -> Unit !io = println("ok")
EOF

cat > "$OUT/broken.dawn" <<'EOF'
fn f(x: Int) -> String = x + 1

pub fn main() -> Unit !io = {
  let y = undefined_fn(2)
  println(f(3))
}
EOF

BADMF="$OUT/badmf"
mkdir -p "$BADMF/src"
printf 'name = "x"\nschema = 1\nweird = true\n\n[stuff]\na = 1.5\n' > "$BADMF/dawn.toml"
printf 'pub fn main() -> Unit !io = println("hi")\n' > "$BADMF/src/main.dawn"

BADTOML="$OUT/badtoml"
mkdir -p "$BADTOML/src"
printf 'schema = 1\nname = "x\nver = 1.5.2\n' > "$BADTOML/dawn.toml"
printf 'pub fn main() -> Unit !io = println("hi")\n' > "$BADTOML/src/main.dawn"

BADURL="$OUT/badurl"
mkdir -p "$BADURL/src"
printf 'schema = 1\nname = "x"\n\n[deps.g]\nurl = "ftp://z"\nversion = "1.0"\n' > "$BADURL/dawn.toml"
printf 'pub fn main() -> Unit !io = println("hi")\n' > "$BADURL/src/main.dawn"

DUPJ="$OUT/dupj"
mkdir -p "$DUPJ/src"
printf 'schema = 1\nname = "x"\n\n[java-deps]\na = "g:a:1"\nb = "g:a:2"\nc = "bad::x"\n' > "$DUPJ/dawn.toml"
printf 'pub fn main() -> Unit !io = println("hi")\n' > "$DUPJ/src/main.dawn"

NOMAIN="$OUT/nomain"
mkdir -p "$NOMAIN/src"
printf 'schema = 1\nname = "nomain"\n' > "$NOMAIN/dawn.toml"
printf 'pub fn helper() -> Int = 1\n' > "$NOMAIN/src/main.dawn"
printf 'fn g() -> Int = 2\n' > "$OUT/notest.dawn"
printf 'hello\n' > "$OUT/plain.txt"
printf 'fn f(x: Int) -> String = x\n' > "$OUT/typeerr.dawn"
printf 'fn main() -> Unit !io = {\n  let x = 1 \\ 2\n}\n' > "$OUT/nolex.dawn"

# ---- bounded parallel worker pool -----------------------------------------
pool_pids=()
pool_running=0
pool_launch() {
  if [ "$JOBS" -le 1 ]; then
    "$@" || true
    return
  fi
  while [ "$pool_running" -ge "$JOBS" ]; do
    wait -n || true
    pool_running=$((pool_running - 1))
  done
  "$@" &
  pool_pids+=("$!")
  pool_running=$((pool_running + 1))
}
pool_drain() {
  local pid
  for pid in "${pool_pids[@]}"; do
    wait "$pid" || true
  done
  pool_pids=()
  pool_running=0
}

run_ref_job() { # id args...
  local id="$1"; shift
  local dir="$OUT/c/$id" k=0
  mkdir -p "$dir"
  "$DAWN" "$@" > "$dir/k.txt" 2>&1 || k=$?
  printf '%s\n' "$k" > "$dir/k.rc"
}

run_head_job() { # id args...
  local id="$1"; shift
  local dir="$OUT/c/$id" d=0
  mkdir -p "$dir"
  "${SH[@]}" "$@" > "$dir/d.txt" 2>&1 || d=$?
  printf '%s\n' "$d" > "$dir/d.rc"
}

launch_pair() { # id args...
  local id="$1"; shift
  pool_launch run_ref_job "$id" "$@"
  pool_launch run_head_job "$id" "$@"
}

run_frozen_ref_job() { # id args...
  local id="$1"; shift
  local dir="$OUT/c/$id" k=0
  mkdir -p "$dir"
  (cd "$FROZEN_ROOT" && "$FROZEN_DAWN" "$@") > "$dir/k.txt" 2>&1 || k=$?
  printf '%s\n' "$k" > "$dir/k.rc"
}

run_frozen_head_job() { # id args...
  local id="$1"; shift
  local dir="$OUT/c/$id" d=0
  mkdir -p "$dir"
  "${FROZEN_SH[@]}" "$@" > "$dir/d.txt" 2>&1 || d=$?
  printf '%s\n' "$d" > "$dir/d.rc"
}

launch_frozen_pair() { # id args...
  local id="$1"; shift
  pool_launch run_frozen_ref_job "$id" "$@"
  pool_launch run_frozen_head_job "$id" "$@"
}

run_url_warm_and_cold_job() { # warm_id cold_id
  local wid="$1" cid="$2"
  local wdir="$OUT/c/$wid" cdir="$OUT/c/$cid" k=0 d=0 dc=0
  mkdir -p "$wdir" "$cdir"
  # Reference populates the cache; HEAD reads that warm cache.
  DAWN_PKG_CACHE="$wdir/pkgcache" "$DAWN" test "$APP" > "$wdir/k.txt" 2>&1 || k=$?
  DAWN_PKG_CACHE="$wdir/pkgcache" "${SH[@]}" test "$APP" > "$wdir/d.txt" 2>&1 || d=$?
  printf '%s\n' "$k" > "$wdir/k.rc"
  printf '%s\n' "$d" > "$wdir/d.rc"
  # Cold-cache HEAD run compared against the same reference transcript.
  cp "$wdir/k.txt" "$cdir/k.txt"
  printf '%s\n' "$k" > "$cdir/k.rc"
  DAWN_PKG_CACHE="$cdir/pkgcache-cold" "${SH[@]}" test "$APP" > "$cdir/d.txt" 2>&1 || dc=$?
  printf '%s\n' "$dc" > "$cdir/d.rc"
}

run_add_pair_job() { # id spec...
  local id="$1"; shift
  local dir="$OUT/c/$id" proj k=0 d=0
  mkdir -p "$dir"
  proj="$dir/addproj"
  rm -rf "$proj"; cp -r "$ADDT" "$proj"
  DAWN_PKG_CACHE="$dir/pkgcache-add-k" "$DAWN" add "$@" --dir "$proj" > "$dir/k.txt" 2>&1 || k=$?
  cp "$proj/dawn.toml" "$dir/k.toml"
  rm -rf "$proj"; cp -r "$ADDT" "$proj"
  DAWN_PKG_CACHE="$dir/pkgcache-add-d" "${SH[@]}" add "$@" --dir "$proj" > "$dir/d.txt" 2>&1 || d=$?
  diff "$dir/k.toml" "$proj/dawn.toml" > "$dir/manifest.diff" 2>&1 || true
  printf '%s\n' "$k" > "$dir/k.rc"
  printf '%s\n' "$d" > "$dir/d.rc"
}

# Schedule heaviest multi-module suites first (LPT) so tail latency stays tiny.
# Evolving repo targets run from the frozen baseline archive so PREV and HEAD
# execute identical inputs without forcing the N-1 seed onto HEAD stdlib users.
launch_frozen_pair 08 test site
launch_frozen_pair 09 test playground
pool_launch run_url_warm_and_cold_job 10 11
launch_frozen_pair 20 doc site
launch_frozen_pair 03 run examples/interop/interop.dawn -- /p
launch_frozen_pair 04 test examples/interop/interop.dawn
launch_frozen_pair 01 run examples/projects/calc.dawn -- "1 + 2 * 3"
launch_frozen_pair 02 run examples/projects/calc.dawn
launch_frozen_pair 05 run examples/effects/handlers.dawn
launch_frozen_pair 06 run examples/text/chars.dawn
launch_frozen_pair 07 run examples/errors/barriers.dawn
launch_pair 18 test "$OUT/failing.dawn"
launch_pair 19 doc --builtins
launch_frozen_pair 21 doc examples/traits/traits.dawn
launch_pair 22 doc "$OUT/effects_doc.dawn"
pool_launch run_add_pair_job 14 "../../../greeter-src"
pool_launch run_add_pair_job 15 "org.ow2.asm:asm:9.7.1"
pool_launch run_add_pair_job 16 "file://$OUT/greeter.zip" --as g
pool_launch run_add_pair_job 17 "a::c"
launch_pair 12 __pkghash "$PKG"
launch_pair 13 __pkghash "$OUT/nowhere"
launch_pair 23 run "$OUT/broken.dawn"
launch_pair 24 doc "$OUT/broken.dawn"
launch_pair 25 build "$BADMF" -o "$OUT/c/25/x.jar"
launch_pair 26 doc "$BADMF"
launch_pair 27 run "$BADTOML"
launch_pair 28 add ../nowhere --dir "$BADTOML"
launch_pair 29 build "$BADURL" -o "$OUT/c/29/x.jar"
launch_pair 30 build "$DUPJ" -o "$OUT/c/30/x.jar"

CLI_CASES=(
  "run $NOMAIN"
  "build $NOMAIN"
  "test $OUT/notest.dawn"
  "run $OUT/nope"
  "run $OUT/plain.txt"
  "fmt $OUT/nope"
  "doc $OUT/nope"
  "run"
  "test"
  "build"
  "fmt"
  "doc"
)
cid=31
for case in "${CLI_CASES[@]}"; do
  # shellcheck disable=SC2086
  launch_pair "$cid" $case
  cid=$((cid + 1))
done

VERDICT_CASES=(
  "check $OUT/notest.dawn"
  "check $OUT/typeerr.dawn"
  "check $OUT/nope"
  "check"
  "fmt --check $OUT/plain.txt"
  "fmt --check $OUT/nolex.dawn"
)
for case in "${VERDICT_CASES[@]}"; do
  # shellcheck disable=SC2086
  launch_pair "$cid" $case
  cid=$((cid + 1))
done

pool_drain

# ---- evaluate and print every label in exact original order ---------------
check_slot 01 "run calc (args)" examples/projects/calc.dawn
check_slot 02 "run calc (usage)" examples/projects/calc.dawn
check_slot 03 "run interop example" examples/interop/interop.dawn
check_slot 04 "test interop example"
check_slot 05 "run effects/handlers example" examples/effects/handlers.dawn
check_slot 06 "run text/chars example" examples/text/chars.dawn
check_slot 07 "run errors/barriers example" examples/errors/barriers.dawn
check_slot 08 "test site"
check_slot 09 "test playground (with [deps])"
check_slot 10 "test url dep (aliased; fetched cache, selfhost reads it)"
check_slot 11 "test url dep (selfhost fetches a cold cache)"
check_slot 12 "__pkghash"
check_slot 13 "__pkghash (error path)"
check_slot 14 "add (local path dep)"
check_slot 15 "add (maven coordinate)"
check_slot 16 "add (url dep, aliased)"
check_slot 17 "add (bad coordinate errors)"
check_slot 18 "test failing fixture"
check_slot 19 "doc --builtins"
check_slot 20 "doc site"
check_slot 21 "doc traits example"
check_slot 22 "doc (pub effect)"
check_slot 23 "run (compile errors render)"
check_slot 24 "doc (compile errors, no count line)"
check_slot 25 "build (invalid manifest renders)"
check_slot 26 "doc (loader reports manifest diagnostics)"
check_slot 27 "run (toml syntax errors render)"
check_slot 28 "add (invalid manifest renders twice-parsed diags)"
check_slot 29 "build (url dep validation)"
check_slot 30 "build (duplicate java-deps coordinates)"

cid=31
for case in "${CLI_CASES[@]}"; do
  check_slot "$cid" "cli error (${case//$OUT/\$TMP})"
  cid=$((cid + 1))
done
for case in "${VERDICT_CASES[@]}"; do
  check_slot "$cid" "verdict (${case//$OUT/\$TMP})"
  cid=$((cid + 1))
done

[ "$fail" = 0 ] || { echo "FAIL: see the FAIL lines above (an undeclared difference, or a label this script prints that scripts/emit-labels.txt does not list)"; exit 1; }
echo "OK: selfhost run/test/doc/add/__pkghash and every error path agree with the previous release"
