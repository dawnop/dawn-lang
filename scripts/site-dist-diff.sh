#!/usr/bin/env bash
# The site generator's second-backend differential: JVM and C must write the
# same site/dist, byte for byte. site/README.md has called that a project
# tradition since M5; this script is the first thing that enforces it.
#
# Which side is the reference changed on 2026-10-20 (native A1,
# ruling-full-native item 1): site/build.sh now runs the generator with dawnc,
# so the dist that ships is the native one and the JVM leg is the baseline it
# is held against. The comparison is the same `diff -r`; what moved is what a
# difference means. A mismatch is a defect in one of the two backends and is
# reported as such, never repaired by changing the generator to suit the
# native side: the generator is one program, and the day it needs a different
# spelling per backend the tradition above is over.
#
# Two things were wrong with the way it used to be done by hand.
#
# 1. `dawn run site` twice with a `diff -r` between the runs reads the *working
#    tree* both times. On 2026-08-04 another agent edited docs/spec.md between
#    the two builds: `diff -r` reported ~40 lines and not one of them was a
#    backend disagreement. A tree diff run over live inputs cannot tell "the
#    two backends disagree" from "the input moved" -- and the same structure
#    fails the other way round too, silently: two edits that cancel out leave
#    both builds wrong and still identical.
#
#    So the inputs are snapshotted first, and both backends are pointed at the
#    snapshot. Nothing anybody does to the working tree while this runs can
#    reach either build, in either direction. The snapshot needs no manifest to
#    be complete: the generator is fail-fast on every read (`must_read`), so a
#    file left out of it fails the build rather than changing the answer.
#
#    Not a git worktree, which was the other candidate. #143 measured that
#    `unwrapped None at <path>:<line>` bakes absolute paths into products, so
#    two worktrees are guaranteed to differ; and selfhost-core-diff.sh's
#    cross-machine reproducibility rests on a *relative* path argument, so
#    moving the tree is exactly the thing this repository has learned not to
#    do. A snapshot in one fixed directory has neither problem.
#
# 2. The comparison had quietly stopped being possible at all. Two `use java`
#    lines entered site/src/gen/pages.dawn with the favicon (286610d) and one
#    `use java` anywhere makes the whole program uncompilable on the C backend
#    ("`use java` cannot be compiled to native"), so for a milestone there was
#    no native side to compare against and README still advertised the
#    comparison. Those two lines are gone; if they come back this script says
#    so at the emit step instead of the claim rotting again.
#
# What is snapshotted and what is not: the generator's *data* -- docs/,
# examples/, site/, packages/, the example registry under scripts/ whose
# pinned stdout the gallery renders, and the three tile directories under
# scripts/ (tileir-features, tile-golden, tile-gpu-diff) whose coverage
# tables, goldens and device ledgers the cuTile page (site/src/gen/gpu.dawn)
# counts and prints -- is copied, and so is compiler-plan/, a dependency of
# the generator itself (the packages page reads manifests through it). The
# toolchain (bin/dawn, selfhost/src, std/, runtime/c) cannot be, because the JVM leg runs through
# `bin/dawn`, which rebuilds itself from the recursive Planner source closure on
# demand. So the toolchain is fingerprinted instead, before and after; a change there aborts
# with "toolchain moved" rather than being reported as a backend divergence.
# That is the residual hole, named rather than papered over.
#
#   ./site/prepare.sh && ./site/build.sh
#   ./scripts/site-dist-diff.sh          # native leg (dawnc) then the JVM baseline
#   DAWNC_BIN=<file> ...                 # use that dawnc (site/dawnc.sh)
#   KEEP=1 ./scripts/site-dist-diff.sh   # keep the work directory
set -euo pipefail

# JAR generation stamp; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar
cd "$(dirname "$0")/.."
ROOT=$(pwd)
. site/dawnc.sh

OUT=${TMPDIR:-/tmp}/site-dist-diff.$$
mkdir -p "$OUT"

detect_jobs() {
  local raw="${DAWN_SITE_DIST_DIFF_JOBS:-}"
  if [ -n "$raw" ]; then
    case "$raw" in
      ''|*[!0-9]*|0)
        echo "error: DAWN_SITE_DIST_DIFF_JOBS must be a positive integer: $raw" >&2
        exit 2 ;;
    esac
    printf '%s\n' "$raw"
    return 0
  fi
  python3 -c 'import os
c = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
print(max(1, min(c, 4)))'
}

JOBS="$(detect_jobs)"

terminate_pgid() {
  local pgid=$1
  kill -TERM -- "-$pgid" 2>/dev/null || true
  kill -KILL -- "-$pgid" 2>/dev/null || true
}

cleanup() {
  local p
  local pgid
  if [ -d "$OUT/active-pgids" ]; then
    for p in "$OUT/active-pgids"/*; do
      [ -f "$p" ] || continue
      pgid=$(basename "$p")
      terminate_pgid "$pgid"
      rm -f "$p"
    done
  fi
  if [ -z "${KEEP:-}" ]; then
    rm -rf "$OUT"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Everything the *compiler* is made of. bin/dawn's source stamp consumes the
# Planner's recursive source-input manifest, so compiler-plan and its local
# dependencies move this fingerprint without another hand-maintained package
# list. runtime/c is added separately because the native leg links it after the
# compiler has emitted C.
toolchain_fingerprint() {
  local source_fingerprint
  source_fingerprint=$(DAWN_PRINT_STAMP=1 "$ROOT/bin/dawn") || return 1
  {
    printf 'source\t%s\n' "$source_fingerprint"
    while IFS= read -r -d '' f; do
      if [ -f "$f" ]; then
        sha256sum "$f"
      elif ! git ls-files --deleted --error-unmatch -- "$f" > /dev/null 2>&1; then
        echo "ERROR: tracked toolchain input is unreadable: $f" >&2
        return 1
      fi
    done < <(git ls-files -z runtime/c)
  } | sha256sum | cut -d' ' -f1
}

FP_BEFORE=$(toolchain_fingerprint)

# ---- the snapshot ----
SNAP="$OUT/snap"
mkdir -p "$SNAP"
# site/dist is the product, not an input; node_modules is npm's, and the
# generator only ever reads site/play-ui/dist.
tar -cf - --exclude='site/dist' --exclude='site/play-ui/node_modules' --exclude='site/build/native' \
  --exclude='site/build/java-metadata' \
  docs examples site packages compiler-plan scripts/example-main-contract/registry.json \
  scripts/tileir-features scripts/tile-golden scripts/tile-gpu-diff \
  | tar -xf - -C "$SNAP"
# The production build already generated and validated this fresh bundle.
# Validate its source and tool receipts before using its snapshotted bytes;
# this gate never substitutes a JVM document into the production bundle.
python3 site/inputs.py check-bundle --out site/build/doc-inputs
DAWNC_BIN="$(python3 site/inputs.py check)"
export DAWNC_BIN

echo "snapshot: $(find "$SNAP" -type f | wc -l) input file(s)"

# The front page's figures come from selfhost/ and scripts/, which the snapshot
# does not hold, so they are computed here from the working tree and handed to
# both legs through the environment they share (scripts/site-figures.sh says
# why). The generator refuses to build without them.
. scripts/site-figures-env.sh

. site/build-env.sh

# ---- leg 1: the native backend, the dist that ships ----
# Run from the snapshot, with the same generator binary site/build.sh runs, so
# the program run here is the program the JVM leg runs below, whatever the
# working tree is doing. dawnc is the toolchain, not an input: if the binary has
# to be built, dawnc is built from the working tree (or DAWNC_BIN) first, before
# the fingerprint below is checked again.
echo "== native =="
# The generator is built from the working tree's site/ (the bytes the snapshot
# holds; the cache key is their content) and shared with site/build.sh's.
gen_bin="$(site_prog site_gen)" || { echo "FAIL: the site generator did not build"; exit 1; }
case "$gen_bin" in /*) ;; *) gen_bin="$ROOT/$gen_bin" ;; esac
(cd "$SNAP" && "$gen_bin") > "$OUT/native.log" 2>&1 || {
  echo "FAIL: the native generator did not finish"; tail -20 "$OUT/native.log"; exit 1
}
mv "$SNAP/site/dist" "$OUT/dist-native"

# ---- independent JVM documents, then the JVM renderer ----
# The reference consumes the snapshotted source and writes its own documents.
# No production driver dispatch or cached JSON participates in this leg.
echo "== documentation: native doc vs JVM doc =="
mkdir -p "$OUT/docs-jvm/packages" "$OUT/doc-logs" "$OUT/active-pgids"
"$ROOT/bin/dawn" --version > /dev/null
HEAD_JAVA=$(DAWN_LAUNCHER_PRINT_JAVA=1 "$ROOT/bin/dawn" | tail -n 1)
[ -n "$HEAD_JAVA" ] || { echo "FAIL: could not resolve launcher java" >&2; exit 1; }
HEAD_JAR="$ROOT/build/dawn-selfhost.jar"
[ -f "$HEAD_JAR" ] || { echo "FAIL: missing warmed compiler jar: $HEAD_JAR" >&2; exit 1; }
JVM_DOC_OPTS=(-XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1)

doc_targets=("--stdlib")
doc_outputs=("$OUT/docs-jvm/stdlib.json")
for manifest in "$SNAP"/packages/*/dawn.toml; do
  name="$(basename "$(dirname "$manifest")")"
  doc_targets+=("packages/$name")
  doc_outputs+=("$OUT/docs-jvm/packages/$name.json")
done

run_one_jvm_doc() {
  local target=$1
  local dest=$2
  (cd "$SNAP" && DAWN_STD="$ROOT/std" "$HEAD_JAVA" "${JVM_DOC_OPTS[@]}" -jar "$HEAD_JAR" doc "$target") > "$dest"
}

if [ "$JOBS" -le 1 ] || [ "${#doc_targets[@]}" -le 1 ]; then
  for ((idx = 0; idx < ${#doc_targets[@]}; idx++)); do
    run_one_jvm_doc "${doc_targets[$idx]}" "${doc_outputs[$idx]}"
  done
else
  pids=()
  pid_idx=()
  next=0
  running=0
  total=${#doc_targets[@]}
  while [ "$next" -lt "$total" ] || [ "$running" -gt 0 ]; do
    while [ "$running" -lt "$JOBS" ] && [ "$next" -lt "$total" ]; do
      idx=$next
      next=$((next + 1))
      set -m
      (
        trap - EXIT INT TERM
        set +m
        run_one_jvm_doc "${doc_targets[$idx]}" "${doc_outputs[$idx]}"
      ) 2>"$OUT/doc-logs/$idx.err" &
      p=$!
      set +m
      : > "$OUT/active-pgids/$p"
      pids+=("$p")
      pid_idx+=("$idx")
      running=$((running + 1))
    done
    done_pid=""
    rc=0
    wait -n -p done_pid "${pids[@]}" || rc=$?
    rm -f "$OUT/active-pgids/$done_pid"
    new_pids=()
    new_idx=()
    finished_i=-1
    for ((k = 0; k < ${#pids[@]}; k++)); do
      if [ "${pids[$k]}" = "$done_pid" ]; then
        finished_i=${pid_idx[$k]}
      else
        new_pids+=("${pids[$k]}")
        new_idx+=("${pid_idx[$k]}")
      fi
    done
    if [ "${#new_pids[@]}" -gt 0 ]; then
      pids=("${new_pids[@]}")
      pid_idx=("${new_idx[@]}")
    else
      pids=()
      pid_idx=()
    fi
    running=${#pids[@]}
    if [ "$rc" -ne 0 ]; then
      if [ "${#pids[@]}" -gt 0 ]; then
        for p in "${pids[@]}"; do
          terminate_pgid "$p"
          rm -f "$OUT/active-pgids/$p"
        done
        wait "${pids[@]}" 2>/dev/null || true
      fi
      if [ "$finished_i" -ge 0 ] && [ -s "$OUT/doc-logs/$finished_i.err" ]; then
        cat "$OUT/doc-logs/$finished_i.err" >&2
      fi
      exit "$rc"
    fi
  done
fi
docs_rc=0
{ diff "$OUT/docs-jvm/stdlib.json" "$SNAP/site/build/doc-inputs/stdlib.json" &&
  diff -r "$OUT/docs-jvm/packages" "$SNAP/site/build/doc-inputs/packages"; } > "$OUT/docs.diff" 2>&1 || docs_rc=1

# The full JVM page oracle uses its own JSON as well as its own renderer.
cp "$OUT/docs-jvm/stdlib.json" "$SNAP/site/build/doc-inputs/stdlib.json"
cp "$OUT/docs-jvm/packages/"*.json "$SNAP/site/build/doc-inputs/packages/"
echo "== JVM =="
(cd "$SNAP" && DAWN_STD="$ROOT/std" "$HEAD_JAVA" "${JVM_DOC_OPTS[@]}" -jar "$HEAD_JAR" run site) > "$OUT/jvm.log" 2>&1 || {
  echo "FAIL: the JVM generator did not finish"; tail -20 "$OUT/jvm.log"; exit 1
}
mv "$SNAP/site/dist" "$OUT/dist-jvm"

# ---- SourcePlan input manifests: native producers vs the JVM ----
# The site's receipts bind input trees through these manifests. Their only JVM
# comparison on real projects used to sit in the cold branch of
# `site/inputs.py prepare`, which D12-3 removes (docs/site-prepare-native-design.md,
# section 3), so it is held here, in the explicit oracle, before the helper can
# go. Queried on the working tree like prepare does; the fingerprint below and
# the oracle's own before/after native queries separate a moved input from a
# producer disagreement. The comparator first proves it can fail.
echo "== SourcePlan: native producers vs JVM =="
python3 site/source-plan-oracle.py selftest
python3 site/source-plan-oracle.py compare --dawn "$ROOT/bin/dawn" --dawnc "$DAWNC_BIN" \
  --bundle site/build/doc-inputs/receipt.json

# ---- the toolchain has to have held still ----
FP_AFTER=$(toolchain_fingerprint)
if [ "$FP_BEFORE" != "$FP_AFTER" ]; then
  echo "ABORT: the toolchain moved while this ran ($FP_BEFORE -> $FP_AFTER)."
  echo "       The two legs were built by two different compilers, so a"
  echo "       difference between them would prove nothing. Re-run on a"
  echo "       quiet tree; this is not a backend divergence."
  exit 2
fi

# ---- the comparison ----
if [ "$docs_rc" != 0 ]; then
  echo "FAIL: the documents differ between dawnc doc and the JVM dawn doc"
  head -40 "$OUT/docs.diff"
  exit 1
fi
echo "OK: stdlib.json and $(find "$OUT/docs-jvm/packages" -type f | wc -l) package documents identical on both drivers"
if diff -r "$OUT/dist-jvm" "$OUT/dist-native" > "$OUT/dist.diff" 2>&1; then
  echo "OK: $(find "$OUT/dist-jvm" -type f | wc -l) generated file(s) identical on both backends"
else
  echo "FAIL: site/dist differs between the native generator and the JVM baseline"
  head -40 "$OUT/dist.diff"
  exit 1
fi
