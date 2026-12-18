#!/usr/bin/env bash
# The alias twin: spec 2.6 says `opaque type N = T` and `alias N = T` differ in
# exactly one thing -- 「谁被允许看穿它」 -- and 2.7 says that at run time an
# opaque type *is* its target: same representation, same equality, hash and
# order. So the two spellings must produce the same output, and that is a
# property a script can check.
#
# Rendering left the property on 2026-09-24: an opaque type inherits no `Show`
# from its target (docs/builtin-privileges-design.md 4), so `to_string` of one
# with no impl of its own is a compile error where the alias prints. The cases
# render through the target explicitly; the refusal itself is pinned by
# scripts/checker-corpus/cases/opaque_show.dawn.
# Since 2026-10-07 the same holds for every trait outside `Eq`/`Hash`/`Ord`
# (spec 2.7); the fourth verdict below pins that.
#
#   ./scripts/opaque-twin/run.sh              # every case
#   ./scripts/opaque-twin/run.sh str bytes    # just these
#   ./scripts/opaque-twin/run.sh --self-check # prove the liveness checks fire
#
# Each <case>.dawn is compiled and run twice: once as written, and once with
# `opaque type` textually replaced by `alias`. The two runs must agree.
#
# A compile *error* counts as output, so "rejected both ways" passes -- which
# is the point for the cases that must stay rejected (a Float key, say). The
# one thing allowed to differ is a type *name* inside a diagnostic, since which
# name to print is the identity question opacity exists to answer; those cases
# carry a `# twin-normalise: <opaque name>=<target name>` line.
#
# ## Liveness, and why the comparison alone is not a check
#
# Both sides capture stderr, so *any* failure that lands identically on both is
# an empty diff and an `ok`. That is deliberate for a rejection, and it was also
# true of a missing compiler: `DAWN_BIN=/bin/false ./run.sh` printed `ok` five
# times and exited 0. The same hole swallowed a case -- `generic.dawn` called a
# `list.head` that RD-06 removed, so from that rename onwards it compared two
# copies of the same "no exported function" error and reported success.
#
# So agreement is only evidence once the toolchain is known to work, and a case
# is only evidence once its own verdict is known:
#
#   1. `--version` must answer. Catches an absent or unrunnable toolchain.
#   2. A canary program must compile, run and print what it was written to
#      print. Catches a toolchain that answers `--version` and nothing else --
#      the first check is a probe, this one is the thing under test.
#   3. Every case declares whether it runs or is rejected: a case that must stay
#      rejected carries `# twin-rejected: <why>`, and every other case must exit
#      0 on the opaque side. A ratchet both ways, so a case cannot quietly stop
#      compiling *or* quietly start.
#
# ## The third verdict: a phantom parameter
#
# `opaque type DeviceBuffer[D] = (Int, Int)` has a parameter its target drops. spec
# 2.7 says the instances are still distinct types, and the way that shows is
# the one place the twin cannot follow: `fn handle_of[D](t: DeviceBuffer[D])` binds
# `D` from the argument on the opaque side, while on the alias side the
# argument is a bare `(Int, Int)` and `D` has nothing to bind from, so every
# call is refused with "cannot infer type parameter(s)". That is spec 2.7's
# "unification" in the list of five things allowed to see the wrapper, and it
# is legitimate -- but neither verdict above spells it: the case is not
# rejected on the opaque side, and the two sides cannot agree. So a case whose
# only alias-side difference is inference carries `# twin-infer-only: <why>`,
# which means: the opaque side must compile and run, the alias side must be
# refused, and every error it is refused with must be that one. A wrapper that
# started *unlocking* inference (the alias side compiling), or a checker that
# started refusing the alias side for some other reason, both fail the case.
# The opaque side still runs in full, so the identity claims it makes (`==`,
# hash, rendering are the tuple's) are still checked, against the target,
# inside one run, the way char.dawn does it.
#
# ## The fourth verdict: the alias side compiles, the opaque side is refused
#
# spec 2.7 lets an opaque type inherit only `Eq`, `Hash` and `Ord` from its
# target. For every other trait the two spellings are *supposed* to differ: the
# alias answers with the target's impl, the opaque type with its own, and with
# none that is an error. A case that pins this carries
# `# twin-refused-alias-ok: <text>`, and means: the alias twin must compile and
# run, the opaque side must be refused, and every error the opaque side gives
# must contain <text>. A fallback that came back (the opaque side compiling), a
# twin that stopped compiling (the alias side failing), and a refusal for some
# other reason (an error without <text>) each fail the case.
#
# `--self-check` drives 1 and 2 with deliberately broken toolchains and requires
# a non-zero exit, since a liveness check nobody has seen fail is a comment.
#
# Why this exists: eleven defects were found on 2026-07-27 by doing this by
# hand, including an `opaque type D = Bytes` whose `==` answered `false` where
# the dictionary answered `true`, and an `opaque type N = String` that rendered
# `"bob"` where a String renders `bob`. Every one of them was a function that
# asked a question about the representation and got the wrapper's answer. The
# rule is easy to state and was demonstrably not transferring: `gen_equality`
# repeated the mistake thirty lines below a comment describing it.
set -uo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar
cd "$(dirname "$0")/../.." || exit 2
ROOT=$(pwd)
DAWN=${DAWN_BIN:-./bin/dawn}
DIR=scripts/opaque-twin
OUT=${TMPDIR:-/tmp}/opaque-twin.$$
mkdir -p "$OUT"
trap 'rm -rf "$OUT"' EXIT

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

JOBS="${DAWN_OPAQUE_TWIN_JOBS:-$(default_jobs)}"
case "$JOBS" in
  ''|*[!0-9]*|0)
    echo "FAIL: invalid DAWN_OPAQUE_TWIN_JOBS: $JOBS (must be a positive integer)" >&2
    exit 1
    ;;
esac

# ## --self-check: the broken toolchains this script must refuse
#
# Each stub is a compiler that fails one layer later than the last, so passing
# one stub is not passing the next. No case runs a real compilation here, so
# this costs milliseconds and can sit in the gate list beside the real run.
if [ "${1:-}" = "--self-check" ]; then
  sc_fail=0
  mkdir -p "$OUT/stubs"

  # dead: no output, just a failing exit -- what a missing jar looks like
  cat > "$OUT/stubs/dead" <<'STUB'
#!/bin/sh
exit 1
STUB
  # mute: answers --version, cannot compile anything
  cat > "$OUT/stubs/mute" <<'STUB'
#!/bin/sh
case "$1" in --version) echo "dawn 0.0.0 (stub)" ;; *) echo boom >&2; exit 1 ;; esac
STUB
  # hollow: answers --version, and every run "succeeds" printing nothing --
  # the shape that defeats a liveness check made of exit codes alone
  cat > "$OUT/stubs/hollow" <<'STUB'
#!/bin/sh
case "$1" in --version) echo "dawn 0.0.0 (stub)" ;; *) exit 0 ;; esac
STUB
  chmod +x "$OUT/stubs"/*

  for stub in dead mute hollow; do
    DAWN_BIN="$OUT/stubs/$stub" "$0" > "$OUT/sc.$stub" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
      printf 'FAIL self-check: a %s toolchain passed opaque-twin (exit 0)\n' "$stub"
      sed 's/^/       /' "$OUT/sc.$stub" | sed -n '1,10p'
      sc_fail=1
    else
      printf 'ok   self-check: a %s toolchain is refused (exit %d)\n' "$stub" "$rc"
    fi
  done

  if [ "$sc_fail" -eq 0 ]; then
    echo "OK: opaque-twin refuses a toolchain that cannot compile and run"
  else
    echo "opaque-twin --self-check FAILED"
  fi
  exit "$sc_fail"
fi

# ## Liveness, before any comparison is allowed to mean anything (see header)
if ! "$DAWN" --version > "$OUT/version" 2>&1 || [ ! -s "$OUT/version" ]; then
  echo "opaque-twin: ABORT -- \`$DAWN --version\` did not answer; nothing below would notice" >&2
  sed 's/^/  /' "$OUT/version" >&2
  exit 2
fi

cat > "$OUT/canary.dawn" <<'CANARY'
pub fn main() -> Unit !io = println("twin-canary")
CANARY
"$DAWN" run "$OUT/canary.dawn" > "$OUT/canary.out" 2>&1
if [ "$(cat "$OUT/canary.out")" != "twin-canary" ]; then
  echo "opaque-twin: ABORT -- the toolchain cannot compile and run a trivial program," >&2
  echo "  so two identical failures below would read as agreement:" >&2
  sed 's/^/  /' "$OUT/canary.out" >&2
  exit 2
fi

# Reuse the warmed selfhost JAR and exact JDK resolved by the launcher when
# running against the default toolchain; explicit DAWN_BIN overrides stay raw.
RUNNER="$DAWN"
if [ -z "${DAWN_BIN:-}" ] && [ -f "$ROOT/build/dawn-selfhost.jar" ]; then
  JAVA_BIN=$(DAWN_LAUNCHER_PRINT_JAVA=1 "$DAWN" --version 2>/dev/null || true)
  if [ -n "$JAVA_BIN" ] && [ -x "$JAVA_BIN" ]; then
    RUNNER="$OUT/dawn-runner"
    cat > "$RUNNER" <<EOF
#!/bin/sh
exec "$JAVA_BIN" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$ROOT/build/dawn-selfhost.jar" "\$@"
EOF
    chmod +x "$RUNNER"
  fi
fi

if [ $# -gt 0 ]; then
  cases=("$@")
else
  cases=()
  for f in "$DIR"/*.dawn; do
    [ -f "$f" ] || continue
    cases+=("$(basename "$f" .dawn)")
  done
  if [ ${#cases[@]} -eq 0 ]; then
    echo "opaque-twin: no cases in $DIR"
    exit 1
  fi
fi

# Execute all independent (case, opaque/alias) runs in a bounded worker pool,
# then evaluate verdicts and print output in the exact original case order.
running=0
launch_run() { # src out-file rc-file
  local src="$1" out="$2" rcfile="$3"
  while [ "$running" -ge "$JOBS" ]; do
    wait -n || true
    running=$((running - 1))
  done
  (
    "$RUNNER" run "$src" > "$out" 2>&1
    printf '%d\n' "$?" > "$rcfile"
  ) &
  running=$((running + 1))
}

for c in "${cases[@]}"; do
  src="$DIR/$c.dawn"
  [ -f "$src" ] || continue
  # the twin, by textual substitution so the two can never drift apart.
  # `_twin`, not `.twin`: a source file's name is its module path, and a module
  # path segment is [a-z_][a-z0-9_]* -- a dot in it is a compile error.
  sed 's/^opaque type /alias /' "$src" > "$OUT/${c}_twin.dawn"
  launch_run "$src" "$OUT/$c.opaque" "$OUT/$c.opaque.rc"
  launch_run "$OUT/${c}_twin.dawn" "$OUT/$c.alias" "$OUT/$c.alias.rc"
done

while [ "$running" -gt 0 ]; do
  wait -n || true
  running=$((running - 1))
done

fail=0
for c in "${cases[@]}"; do
  src="$DIR/$c.dawn"
  if [ ! -f "$src" ]; then
    echo "FAIL $c: no such case ($src)"
    fail=1
    continue
  fi

  opaque_rc=$(cat "$OUT/$c.opaque.rc" 2>/dev/null || echo 1)
  alias_rc=$(cat "$OUT/$c.alias.rc" 2>/dev/null || echo 1)

  # The refusal verdict (see header): opaque refused, alias twin runs.
  if grep -q '^# twin-refused-alias-ok' "$src"; then
    want=$(sed -n 's/^# twin-refused-alias-ok: *//p' "$src" | head -n 1)
    if [ -z "$want" ]; then
      printf 'FAIL %s -- twin-refused-alias-ok needs the expected error text after the colon\n' "$c"
      fail=1
    elif [ "$opaque_rc" -eq 0 ]; then
      printf 'FAIL %s -- declares twin-refused-alias-ok, but the opaque side compiles and runs now:\n' "$c"
      printf '       the type inherits something outside Eq, Hash and Ord again\n'
      fail=1
    elif [ "$alias_rc" -ne 0 ]; then
      printf 'FAIL %s -- its alias twin does not compile and run (exit %d), so the refusal proves nothing\n' "$c" "$alias_rc"
      sed 's/^/       /' "$OUT/$c.alias" | sed -n '1,10p'
      fail=1
    elif ! grep -q '^error:' "$OUT/$c.opaque"; then
      printf 'FAIL %s -- the opaque side failed (exit %d) without a diagnostic\n' "$c" "$opaque_rc"
      sed 's/^/       /' "$OUT/$c.opaque" | sed -n '1,10p'
      fail=1
    elif grep '^error:' "$OUT/$c.opaque" | grep -vF -- "$want" >/dev/null; then
      printf 'FAIL %s -- the opaque side is refused for something other than "%s"\n' "$c" "$want"
      grep '^error:' "$OUT/$c.opaque" | grep -vF -- "$want" | sed 's/^/       /' | sed -n '1,10p'
      fail=1
    else
      printf 'ok   %s (opaque side refused, alias twin runs)\n' "$c"
    fi
    continue
  fi

  # The case's own verdict, declared in the case. Without this a case that
  # stops compiling keeps agreeing with itself forever; with it, "rejected" is
  # something a case claims rather than something it drifts into.
  if grep -q '^# twin-rejected' "$src"; then
    if [ "$opaque_rc" -eq 0 ]; then
      printf 'FAIL %s -- declares twin-rejected, but it compiles and runs now\n' "$c"
      printf '       (drop the declaration if that is the intent)\n'
      fail=1
      continue
    fi
  elif [ "$opaque_rc" -ne 0 ]; then
    printf 'FAIL %s -- does not compile and run (exit %d), so its twin proves nothing\n' "$c" "$opaque_rc"
    printf '       (a case that must stay rejected declares: # twin-rejected: <why>)\n'
    sed 's/^/       /' "$OUT/$c.opaque" | sed -n '1,10p'
    fail=1
    continue
  fi

  # The phantom verdict (see header): the alias twin must be refused, and only
  # for inference. No diff is taken, because the two sides are declared to
  # differ; what is checked instead is *how* they differ.
  if grep -q '^# twin-infer-only' "$src"; then
    if [ "$alias_rc" -eq 0 ]; then
      printf 'FAIL %s -- declares twin-infer-only, but its alias twin compiles and runs now:\n' "$c"
      printf '       the parameter is no longer a phantom, or the checker infers it from nothing\n'
      fail=1
    elif grep '^error:' "$OUT/$c.alias" | grep -v 'cannot infer type parameter' >/dev/null; then
      printf 'FAIL %s -- its alias twin is refused for something other than inference\n' "$c"
      grep '^error:' "$OUT/$c.alias" | grep -v 'cannot infer type parameter' | sed 's/^/       /' | sed -n '1,10p'
      fail=1
    elif ! grep -q '^error:' "$OUT/$c.alias"; then
      printf 'FAIL %s -- its alias twin failed (exit %d) without a diagnostic\n' "$c" "$alias_rc"
      sed 's/^/       /' "$OUT/$c.alias" | sed -n '1,10p'
      fail=1
    else
      printf 'ok   %s (alias twin refused, inference only)\n' "$c"
    fi
    continue
  fi

  # paths differ between the two runs, and a diagnostic may legitimately name
  # the opaque type where the twin names its target
  norm() {
    local f=$1
    sed -e "s#$OUT/##g" -e "s#$DIR/##g" -e "s#${c}_twin#$c#g" "$f" > "$f.n"
    while read -r line; do
      case "$line" in
        *"# twin-normalise:"*)
          local pair=${line##*# twin-normalise: }
          sed -i "s/\b${pair%%=*}\b/${pair##*=}/g" "$f.n"
          ;;
      esac
    done < "$src"
  }
  norm "$OUT/$c.opaque"
  norm "$OUT/$c.alias"

  if diff -q "$OUT/$c.opaque.n" "$OUT/$c.alias.n" > /dev/null; then
    printf 'ok   %s\n' "$c"
  else
    printf 'FAIL %s -- the opaque and its alias twin disagree\n' "$c"
    diff -u "$OUT/$c.alias.n" "$OUT/$c.opaque.n" | sed 's/^/       /' | sed -n '1,20p'
    fail=1
  fi
done

if [ "$fail" -eq 0 ]; then
  echo "OK: every opaque type behaves as its target (${#cases[@]} case(s))"
else
  echo "opaque-twin FAILED"
fi
exit "$fail"
