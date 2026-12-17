#!/usr/bin/env bash
# The DOM bridge, end to end, with no browser.
#
# `dawnc build --target wasm --reactor` produces a reactor: no `_start`, one
# exported `dawn_turn` the host calls per message. This script builds
# examples/projects/tea_dom_counter_contract that way, drives it through a scripted
# session against a recording document stub
# (scripts/wasm-dom-contract/domstub.mjs), and holds the whole transcript --
# what crossed the boundary, which patches came back, what the bridge did to
# the document, and what the document then was -- to expected.txt.
#
# Then it does the same for examples/projects/tea_dom_todo against
# transcript-todo.mjs and expected-todo.txt. Two applications and not one,
# because the counter's child list varies only in length: pairing children by
# index is always right for it, so the cost of unkeyed pairing and the cost
# of lifting a widget's private draft into the model are both invisible
# there. The todo transcript is where those two are numbers. Each case has
# its own mutants, listed at its own section below.
#
# What the counter transcript covers, and why each is there:
#
#   init            the only turn where the whole document crosses
#   two clicks up   one `replace` deep in the tree and one `append` at the
#                   bar; nothing else is mentioned
#   three down      the `truncate` half of the tail ops, and then a
#                   `set-self` at the root when the count crosses zero,
#                   whose payload must not carry the document under it
#   boom            the guest's `update` panics on purpose. The wasm failure
#                   runtime lands it (scripts/wasm-contract is what says that
#                   landing is honest), `serve` answers with an error, the
#                   document is untouched, and the turn after it works
#   stray event     an address that listens for nothing is an error rather
#                   than a silent no-op
#
# The addresses in the request lines are *recovered by the bridge* from the
# element the click landed on -- the script clicks a button it found by its
# label -- so wrong routing shows up as a wrong request line.
#
# Then plateau.mjs, which asks the one question a transcript cannot: a
# reactor never exits, so it is the only shape here where "allocated and
# never freed" is unbounded rather than paid once. Its head says why the
# three gates that already measure memory are each blind to it.
#
# Then the mutants, each a real wrong build of a production file, each held
# to the transcript of its case. A mutant that passes means the transcript
# has no teeth about the thing it broke, and this script says so.
#
# Before any of that, seven checks that need no wasm toolchain, each with its
# own mutants and its own head explaining why it is not a transcript. Five are
# driven straight at the bridge with node: keyed-ops.sh for the three ops
# neither application here reaches, props.sh for the attribute/property split,
# whose failure a transcript cannot see, payload.sh for the parts of an event
# payload no application here declares, foreign.sh for the custom-element
# boundary no application here mounts, and remote.sh for the worker host,
# whose turns are not over when their event returns. The sixth, collect.sh, needs bin/dawn
# and not node: it is about how a node's children are *built* rather than
# about what crossed the boundary, and the encoder cannot see that -- it holds
# both the fixture the shape was designed on and the first application that
# ships it (examples/projects/tea_dom_search, the site's search panel). The
# seventh, flags.sh, needs both: an init's flags are read once by an application
# whose initial model is a function of them, and neither application here has
# one. After the driver preflight, retained.sh adds the stateful boundary the
# two demo transcripts do not have: the same session in one JVM process and in
# one wasm instance entered through a separate dawn_turn for every line, a
# source-seam mutant, and production mutants for forgetting or prematurely
# replacing the retained root.
#
#   ./scripts/wasm-dom-contract/run.sh
#   ./scripts/wasm-dom-contract/run.sh --record        # re-record all transcripts
#   DAWNC_BIN=/path/to/dawnc ./scripts/wasm-dom-contract/run.sh
#   DAWN_WASM_CONTRACT_JOBS=4 ./scripts/wasm-dom-contract/run.sh
#
# Needs the same toolchain as scripts/wasm-contract (clang 20 or newer with a
# wasm32 sysroot, lld, wasi-libc, wasm32 compiler-rt) plus node >= 20. The
# wasm triple is the driver's business alone and nothing here compiles for it;
# see `cc_build_for`. In CI both come from the pinned wasi-sdk; see
# .github/workflows/gates.yml. collect.sh does compile Dawn, with bin/dawn,
# for the host and not for wasm.
set -euo pipefail

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$root/scripts/wasm-dom-contract"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

record=0
[ "${1:-}" = "--record" ] && record=1

detect_jobs() {
  local raw="${DAWN_WASM_CONTRACT_JOBS:-}"
  if [ -n "$raw" ]; then
    case "$raw" in
      ''|*[!0-9]*) echo "error: DAWN_WASM_CONTRACT_JOBS must be a positive integer: $raw" >&2; exit 2 ;;
    esac
    [ "$raw" -ge 1 ] || { echo "error: DAWN_WASM_CONTRACT_JOBS must be >= 1: $raw" >&2; exit 2; }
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

jobs="$(detect_jobs)"
export DAWN_WASM_CONTRACT_JOBS="$jobs"

# Warm bin/dawn once so collect.sh, flags.sh, and retained.sh share the exact
# java binary and freshly verified selfhost JAR without repeating SHA-256 stamps.
if [ -z "${DAWN_BIN:-}" ] && [ -x "$root/bin/dawn" ]; then
  "$root/bin/dawn" --version >/dev/null
  DAWN_WASM_DOM_JAVA="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$root/bin/dawn")"
  DAWN_WASM_DOM_SJAR="$root/build/dawn-selfhost.jar"
  if [ -n "$DAWN_WASM_DOM_JAVA" ] && [ -f "$DAWN_WASM_DOM_SJAR" ]; then
    export DAWN_WASM_DOM_JAVA DAWN_WASM_DOM_SJAR
  fi
fi

pool_pids=()
pool_running=0
pool_launch() {
  if [ "$jobs" -le 1 ]; then
    "$@" || true
    return
  fi
  while [ "$pool_running" -ge "$jobs" ]; do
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

# ---- the node-only checks, first, because they need nothing but node ------
# Run the six independent node-only harnesses in parallel, then print their
# logs in exact original order.
run_sub_script() { # <name>
  local name="$1"
  if "$here/$name.sh" >"$work/sub-$name.log" 2>&1; then
    printf '0\n' >"$work/sub-$name.status"
  else
    printf '1\n' >"$work/sub-$name.status"
  fi
}

node_subs=(keyed-ops props payload foreign remote fetch)
for sub in "${node_subs[@]}"; do
  pool_launch run_sub_script "$sub"
done
pool_drain
for sub in "${node_subs[@]}"; do
  cat "$work/sub-$sub.log"
  if [ "$(cat "$work/sub-$sub.status")" != 0 ]; then
    exit 1
  fi
done

"$here/collect.sh"
"$here/flags.sh"

fail=0
demo="$root/examples/projects/tea_dom_counter_contract"
expected="$here/expected.txt"
todo_demo="$root/examples/projects/tea_dom_todo"
todo_expected="$here/expected-todo.txt"

# ---- toolchain preflight: missing pieces are named, never silent ----------
wasm_cc="${DAWN_WASM_CC:-clang}"
if ! command -v "$wasm_cc" >/dev/null; then
  echo "MISSING: $wasm_cc is not on PATH." >&2
  echo "  Debian/Ubuntu: apt install clang-20 lld wasi-libc libclang-rt-20-dev-wasm32" >&2
  exit 1
fi
if ! command -v node >/dev/null; then
  echo "MISSING: node is not on PATH (it is the wasm host and the bridge's runtime)." >&2
  exit 1
fi

# ---- the driver under test ------------------------------------------------
DAWNC="${DAWNC_BIN:-}"
if [ -z "$DAWNC" ]; then
  echo "building the native driver from selfhost/src/nmain.dawn..."
  # the units compile in parallel (scripts/cc-units.sh, docs/c-tu-split-design.md)
  "$root/bin/dawn" __emitc "$root/selfhost/src/nmain.dawn" --split "$work/nmain"
  "$root/scripts/cc-units.sh" -o "$work/dawnc" "$work/nmain"
  DAWNC="$work/dawnc"
fi
case "$DAWNC" in /*) ;; *) DAWNC="$root/$DAWNC" ;; esac

# ---- guest-retained init state -------------------------------------------
# This has to follow driver resolution: unlike the six preflight checks above,
# its wasm half builds both a base reactor and the production mutants. Recording
# is forwarded so its JVM/wasm transcript is refreshed along with the demos.
retained_args=()
[ "$record" -eq 1 ] && retained_args+=(--record)
DAWNC_BIN="$DAWNC" "$here/retained.sh" "${retained_args[@]}"

build_reactor_job() { # <label> <project> <out.wasm>
  local label="$1" proj="$2" out="$3"
  local tdir="$work/t-build-$label"
  mkdir -p "$tdir"
  if TMPDIR="$tdir" "$DAWNC" build --target wasm --reactor "$proj" -o "$out" 2>"$work/$label.build-err"; then
    printf '0\n' >"$work/$label.build-status"
  else
    printf '1\n' >"$work/$label.build-status"
  fi
}

# Minimal mutant tree helper: copy only what each mutant modifies (packages/tea-dom
# for bridge/wire/reactor edits, or the target example for todo edits) and symlink
# untouched packages instead of duplicating selfhost/runtime/std/examples/bin 9x.
plant_mutant_tree() { # <dest> <mode: js|counter|todo>
  local dest="$1" mode="$2" p base
  rm -rf "$dest"
  mkdir -p "$dest/scripts" "$dest/packages"
  cp -r "$here" "$dest/scripts/wasm-dom-contract"
  if [ "$mode" = js ]; then
    cp -r "$root/packages/tea-dom" "$dest/packages/tea-dom"
    return
  fi
  for p in "$root/packages"/*; do
    base="$(basename "$p")"
    if [ "$mode" = counter ] && [ "$base" = tea-dom ]; then
      cp -r "$p" "$dest/packages/tea-dom"
    else
      ln -s "$p" "$dest/packages/$base"
    fi
  done
  mkdir -p "$dest/examples/projects"
  if [ "$mode" = counter ]; then
    cp -r "$demo" "$dest/examples/projects/tea_dom_counter_contract"
  else
    cp -r "$todo_demo" "$dest/examples/projects/tea_dom_todo"
  fi
}

run_rebuild_mutant_job() { # <name> <case: counter|todo> <what>
  local name="$1" which_case="$2" what="$3"
  local mtree="$work/mtree-$name" tdir="$work/t-mut-$name" proj script exp_file rc=0
  mkdir -p "$tdir"
  if [ "$which_case" = counter ]; then
    proj="examples/projects/tea_dom_counter_contract"
    script="transcript.mjs"
    exp_file="$expected"
  else
    proj="examples/projects/tea_dom_todo"
    script="transcript-todo.mjs"
    exp_file="$todo_expected"
  fi
  plant_mutant_tree "$mtree" "$which_case"
  if ! python3 "$here/mutate.py" "$name" "$mtree" 2>"$work/$name.mutate-err"; then
    printf 'stale\n' >"$work/$name.status"
    return
  fi
  if ! TMPDIR="$tdir" "$DAWNC" build --target wasm --reactor "$mtree/$proj" \
    -o "$work/$name.wasm" 2>"$work/$name.build-err"; then
    printf 'no-build\n' >"$work/$name.status"
    return
  fi
  set +e
  node --no-warnings "$mtree/scripts/wasm-dom-contract/$script" \
    "$work/$name.wasm" >"$work/$name.out" 2>"$work/$name.err"
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then
    printf 'run-fail\n' >"$work/$name.status"
  elif cmp -s "$exp_file" "$work/$name.out"; then
    printf 'survived\n' >"$work/$name.status"
  else
    printf 'killed\n' >"$work/$name.status"
  fi
}

run_js_mutant_job() { # <name> <what>
  local name="$1" rc=0
  local mtree="$work/mtree-$name"
  plant_mutant_tree "$mtree" js
  if ! python3 "$here/mutate.py" "$name" "$mtree" 2>"$work/$name.mutate-err"; then
    printf 'stale\n' >"$work/$name.status"
    return
  fi
  set +e
  node --no-warnings "$mtree/scripts/wasm-dom-contract/transcript.mjs" \
    "$work/counter.wasm" >"$work/$name.out" 2>"$work/$name.err"
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then
    printf 'run-fail\n' >"$work/$name.status"
  elif cmp -s "$expected" "$work/$name.out"; then
    printf 'survived\n' >"$work/$name.status"
  else
    printf 'killed\n' >"$work/$name.status"
  fi
}

# ---- build base reactors (and all 4 independent wasm-rebuild mutants) -----
pool_launch build_reactor_job counter "$demo" "$work/counter.wasm"
pool_launch build_reactor_job todo "$todo_demo" "$work/todo.wasm"
if [ "$record" = 0 ]; then
  pool_launch run_rebuild_mutant_job setself-payload counter "set-self ships its children"
  pool_launch run_rebuild_mutant_job no-catch counter "the panic catch at the boundary is removed"
  pool_launch run_rebuild_mutant_job todo-msg todo "a payload lands in the wrong field"
  pool_launch run_rebuild_mutant_job todo-filter todo "the done filter admits everything"
fi
pool_drain

if [ "$(cat "$work/counter.build-status")" != 0 ]; then
  echo "FAIL: the reactor build broke for $demo:" >&2
  cat "$work/counter.build-err" >&2
  exit 1
fi
if [ "$(cat "$work/todo.build-status")" != 0 ]; then
  echo "FAIL: the reactor build broke for $todo_demo:" >&2
  cat "$work/todo.build-err" >&2
  exit 1
fi

# ---- the reactor is a reactor, plateau, transcripts & 5 JS mutants --------
run_exports_job() {
  node --no-warnings -e '
    const fs = require("fs");
    WebAssembly.compile(fs.readFileSync(process.argv[1])).then((m) => {
      console.log(WebAssembly.Module.exports(m).map((e) => e.name).sort().join(","));
    });
  ' "$work/counter.wasm" >"$work/exports.txt"
}

run_plateau_job() {
  if node --no-warnings "$here/plateau.mjs" "$work/counter.wasm" >"$work/plateau.log" 2>&1; then
    printf '0\n' >"$work/plateau.status"
  else
    printf '1\n' >"$work/plateau.status"
  fi
}

run_transcript_job() { # <label> <script> <wasm> <out>
  local label="$1" script="$2" wasm="$3" out="$4"
  if node --no-warnings "$here/$script" "$wasm" >"$out" 2>"$work/$label.err"; then
    printf '0\n' >"$work/$label.status"
  else
    printf '1\n' >"$work/$label.status"
  fi
}

pool_launch run_exports_job
pool_launch run_plateau_job
pool_launch run_transcript_job counter transcript.mjs "$work/counter.wasm" "$work/actual.txt"
pool_launch run_transcript_job todo transcript-todo.mjs "$work/todo.wasm" "$work/todo-actual.txt"
if [ "$record" = 0 ]; then
  pool_launch run_js_mutant_job truncate-off-by-one "truncate keeps one child too many"
  pool_launch run_js_mutant_job patch-kind "set-self interpreted as replace"
  pool_launch run_js_mutant_job patch-order "patches applied in reverse"
  pool_launch run_js_mutant_job event-address "the recovered address is reversed"
  pool_launch run_js_mutant_job payload-ignores-kind "the host sends a value whatever the listener asked for"
fi
pool_drain

exports="$(cat "$work/exports.txt")"
if [ "$exports" = "_initialize,dawn_turn,memory" ]; then
  echo "OK   reactor: exports are $exports (no _start)"
else
  echo "FAIL: expected a reactor exporting _initialize,dawn_turn,memory; got $exports" >&2
  fail=1
fi

cat "$work/plateau.log"
if [ "$(cat "$work/plateau.status")" != 0 ]; then
  fail=1
fi

if [ "$(cat "$work/counter.status")" != 0 ]; then
  cat "$work/counter.err" >&2
  exit 1
fi
if [ "$(cat "$work/todo.status")" != 0 ]; then
  cat "$work/todo.err" >&2
  exit 1
fi

if [ "$record" = 1 ]; then
  cp "$work/actual.txt" "$expected"
  cp "$work/todo-actual.txt" "$todo_expected"
  echo "recorded $(wc -l <"$expected") lines into ${expected#"$root"/}"
  echo "recorded $(wc -l <"$todo_expected") lines into ${todo_expected#"$root"/}"
  exit 0
fi

check_transcript() { # <label> <expected> <actual>
  if diff -u "$2" "$3" >"$work/transcript.diff"; then
    echo "OK   $1 transcript: $(wc -l <"$2") lines, byte for byte"
  else
    echo "FAIL: the $1 transcript changed:" >&2
    head -40 "$work/transcript.diff" >&2
    fail=1
  fi
}

check_transcript counter "$expected" "$work/actual.txt"
check_transcript todo "$todo_expected" "$work/todo-actual.txt"

report_mutant() { # <name> <what>
  local name="$1" what="$2"
  case "$(cat "$work/$name.status")" in
    stale)
      echo "FAIL: a mutant is stale -- $(cat "$work/$name.mutate-err")" >&2
      fail=1 ;;
    no-build)
      echo "OK   mutant $name goes red (it does not even build): $what" ;;
    run-fail)
      echo "OK   mutant $name goes red (it fails to run): $what" ;;
    survived)
      echo "FAIL: mutant $name produced the expected transcript -- $what is not covered" >&2
      fail=1 ;;
    killed)
      echo "OK   mutant $name goes red: $what" ;;
  esac
}

report_mutant truncate-off-by-one "truncate keeps one child too many"
report_mutant patch-kind "set-self interpreted as replace"
report_mutant patch-order "patches applied in reverse"
report_mutant event-address "the recovered address is reversed"
report_mutant setself-payload "set-self ships its children"
report_mutant payload-ignores-kind "the host sends a value whatever the listener asked for"
report_mutant no-catch "the panic catch at the boundary is removed"
report_mutant todo-msg "a payload lands in the wrong field"
report_mutant todo-filter "the done filter admits everything"

if [ "$fail" != 0 ]; then exit 1; fi
echo "wasm dom contract ok (2 transcripts + 3 plateaus + 9 mutants, plus retained state and its seam/production mutants, the keyed ops, the props, the payloads, the foreign elements, the worker host, the collector and the flags)"
