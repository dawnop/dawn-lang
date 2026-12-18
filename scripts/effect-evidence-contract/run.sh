#!/usr/bin/env bash
# The end-to-end evidence gate: run the effect corpus on the JVM and hold every
# program to its written answer.
#
#   ./scripts/effect-evidence-contract/run.sh
#   ./scripts/effect-evidence-contract/run.sh --self-test
#   ./scripts/effect-evidence-contract/run.sh --dawnc <native dawnc> [--self-test]
#
# The golden files are not here: this script runs the programs named in
# roster.txt out of scripts/spike-native/ and holds each to that directory's
# `<name>.expect`. So there is nothing to re-record here either, and the
# hand-written expectation is the one in spike-native. Adding a program to the
# gate is a line in roster.txt.
#
# ## What this owns that nothing else did
#
# Three defects landed on 2026-08-25 (#335, #345, #346) with the same shape:
# `dawn check` accepts the program, and the run panics with `effect evidence
# missing`. A checker corpus cannot see any of them -- the checker is the thing
# that said yes. Only running the program can.
#
# The programs that catch them live in scripts/spike-native/, and until this
# script the *only* gate that ran them was the native differential: a job that
# needs a C compiler and AddressSanitizer, whose own note records observations
# of 281s, 365s, 533s and 557s for an unchanged script, and whose subject is
# whether two backends agree rather than whether the answer is right. An
# evidence regression was therefore visible in exactly one place, late, behind
# a toolchain that has nothing to do with evidence.
#
# This runs the same corpus on the JVM alone: no `cc`, no sanitizer, no second
# backend, about twenty seconds. It is not a replacement for the differential
# -- that gate still owns "the two backends agree", and it is the only one that
# compiles the C -- it is the fast lane for "the answer is right", which is the
# property the three defects broke.
#
# ## And the roster
#
# roster.txt names every entry and says which lane it is in. It is a ratchet in
# both directions: a listed entry that has been deleted fails, and an
# `effect_*.dawn` that is not listed fails. Before it, deleting a corpus file
# was green -- the differential globs its directory, so a corpus that shrinks
# and a corpus that never had the case look exactly alike from inside it.
#
# ## The two lanes
#
# `dawn run` against `<name>.expect` is byte comparison of a transcript, and it
# is the only thing here that can see the *order* two closures ran in: a
# `bracket` release that reads an operation on the way out prints between the
# use closure's line and the value, and no assertion on a returned value can
# tell that apart from a release that never ran.
#
# `dawn test` runs the inline `test` blocks, where an `assert` says what a
# number means. A transcript is a wall of integers whose only witness is the
# transcript it was recorded from; an assertion is written down by a person.
#
# ## Negative controls
#
# `--self-test` puts a synthetic corpus in a temp directory and checks that
# each judgement below can actually go red. The production mutants -- the
# compiler edits that must red this gate, measured -- are in README.md, because
# they change files this script is not allowed to touch.
set -euo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/effect-evidence-contract"
dawn="$root/bin/dawn"

dawnc="${DAWNC_BIN:-}"
run_selftest=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: $0 [--dawnc <native dawnc>] [--self-test]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --self-test)
      run_selftest=1
      shift
      ;;
    *)
      echo "usage: $0 [--dawnc <native dawnc>] [--self-test]" >&2
      exit 2
      ;;
  esac
done

if [ -n "$dawnc" ]; then
  dawnc="$(dawn_resolve_native_driver "$root" "$dawnc")"
  unset DAWN_SEED_CHAIN DAWN_SEED
fi

# The self-test points these at a synthetic tree; nothing else should.
corpus="${EV_CORPUS_DIR:-$root/scripts/spike-native}"
roster="${EV_ROSTER:-$here/roster.txt}"

detect_jobs() {
  local raw="${DAWN_EFFECT_EVIDENCE_JOBS:-}"
  if [ -n "$raw" ]; then
    case "$raw" in
      ''|*[!0-9]*) echo "error: DAWN_EFFECT_EVIDENCE_JOBS must be a positive integer: $raw" >&2; exit 2 ;;
    esac
    [ "$raw" -ge 1 ] || { echo "error: DAWN_EFFECT_EVIDENCE_JOBS must be >= 1: $raw" >&2; exit 2; }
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

ev_jobs="$(detect_jobs)"
ev_tmp="$(mktemp -d "${TMPDIR:-/tmp}/effect-evidence-cli.XXXXXX")"
st_tmp=""
cleanup_all() {
  if [ -n "$ev_tmp" ]; then rm -rf "$ev_tmp"; fi
  if [ -n "$st_tmp" ]; then rm -rf "$st_tmp"; fi
}
trap cleanup_all EXIT

if [ -n "$dawnc" ]; then
  dawn="$ev_tmp/head-cli"
  cat > "$dawn" <<EOF
#!/bin/sh
cmd="\$1"
shift
case "\$cmd" in
  run|test) exec "$dawnc" "\$cmd" -O0 "\$@" ;;
  *) exec "$dawnc" "\$cmd" "\$@" ;;
esac
EOF
  chmod +x "$dawn"
else
  "$dawn" --version > /dev/null
  ev_head_java="$(DAWN_LAUNCHER_PRINT_JAVA=1 "$dawn")"
  ev_head_jar="$root/build/dawn-selfhost.jar"
  dawn="$ev_tmp/head-cli"
  printf '#!/bin/sh\nDAWN_STD="${DAWN_STD:-%s}" exec "%s" -XX:-UsePerfData -XX:TieredStopAtLevel=1 -Xss512m -Xmx2g -XX:+UseSerialGC -jar "%s" "$@"\n' \
    "$root/std" "$ev_head_java" "$ev_head_jar" > "$dawn"
  chmod +x "$dawn"
fi

fail=0
jvm_only_verified=0

say_fail() {
  printf '  %-34s FAIL\n' "$1"
  shift
  if [ "$#" -gt 0 ]; then printf '%s\n' "$@" | sed -n '1,30p'; fi
  fail=1
}

# Run the corpus once. Returns non-zero if anything failed; prints only
# failures, so a green run is quiet.
check_corpus() {
  local work names kinds n name kind prog expect out rc listed f base

  [ -f "$roster" ] || {
    say_fail "roster:present" "no roster at $roster"
    return 1
  }

  work="$(mktemp -d)"
  # shellcheck disable=SC2064 -- $work is wanted at trap-setting time
  trap "rm -rf '$work'" RETURN

  names=()
  kinds=()
  while read -r name kind rest; do
    case "$name" in '' | '#'*) continue ;; esac
    if [ -n "$rest" ]; then
      say_fail "roster:$name" "a roster line is two fields, got: $name $kind $rest"
      continue
    fi
    case "$kind" in
      assertions | transcript) ;;
      *)
        say_fail "roster:$name" "unknown lane \`$kind\` (want assertions or transcript)"
        continue
        ;;
    esac
    for n in ${names[@]+"${names[@]}"}; do
      if [ "$n" = "$name" ]; then say_fail "roster:$name" "listed twice"; fi
    done
    names+=("$name")
    kinds+=("$kind")
  done < "$roster"

  if [ "${#names[@]}" -lt 1 ]; then
    say_fail "roster:nonempty" "the roster names no entries"
    return 1
  fi

  # Every `effect_*.dawn` in the corpus is on the roster. The differential
  # globs this directory, so without this a new evidence program joins it
  # unclassified -- and the point of the roster is that somebody said which
  # lane each case is in.
  for f in "$corpus"/effect_*.dawn; do
    [ -e "$f" ] || continue
    base="$(basename "$f" .dawn)"
    listed=0
    for n in "${names[@]}"; do
      if [ "$n" = "$base" ]; then listed=1; fi
    done
    if [ "$listed" -eq 0 ]; then
      say_fail "roster:$base" "$f is not on the roster; add it as assertions or transcript"
    fi
  done

  local -a present_ok=() has_tests=() is_java_only=() run_pids=()
  local pool_running=0 pid
  n=0
  while [ "$n" -lt "${#names[@]}" ]; do
    name="${names[$n]}"
    kind="${kinds[$n]}"
    prog="$corpus/$name.dawn"
    expect="$corpus/$name.expect"
    present_ok[$n]=1
    has_tests[$n]=0
    is_java_only[$n]=0
    if [ ! -f "$prog" ]; then
      present_ok[$n]=0
    elif [ ! -f "$expect" ]; then
      present_ok[$n]=0
    else
      if [ -n "$dawnc" ] && grep -qE '^[[:space:]]*use[[:space:]]+java([[:space:]]|$)' "$prog"; then
        is_java_only[$n]=1
      elif grep -qE '^test[[:space:]]' "$prog"; then
        has_tests[$n]=1
      fi
    fi
    n=$((n + 1))
  done

  ev_pool_launch() {
    if [ "$ev_jobs" -le 1 ]; then
      "$@" || true
      return
    fi
    while [ "$pool_running" -ge "$ev_jobs" ]; do
      wait -n || true
      pool_running=$((pool_running - 1))
    done
    "$@" &
    run_pids+=("$!")
    pool_running=$((pool_running + 1))
  }

  run_entry_main() { # name prog
    local ename="$1" eprog="$2" erc=0
    "$dawn" run "$eprog" > "$work/$ename.out" 2> "$work/$ename.err" < /dev/null || erc=$?
    printf '%s\n' "$erc" > "$work/$ename.run.rc"
  }

  run_entry_test() { # name prog
    local ename="$1" eprog="$2" erc=0
    "$dawn" test "$eprog" > "$work/$ename.test" 2>&1 < /dev/null || erc=$?
    printf '%s\n' "$erc" > "$work/$ename.test.rc"
  }

  run_entry_java_refusal() { # name prog
    local ename="$1" eprog="$2" erc=0
    "$dawn" check "$eprog" > "$work/$ename.jchk" 2>&1 < /dev/null || erc=$?
    printf '%s\n' "$erc" > "$work/$ename.jchk.rc"
  }

  n=0
  while [ "$n" -lt "${#names[@]}" ]; do
    if [ "${present_ok[$n]}" -eq 1 ]; then
      name="${names[$n]}"
      prog="$corpus/$name.dawn"
      if [ "${is_java_only[$n]}" -eq 1 ]; then
        ev_pool_launch run_entry_java_refusal "$name" "$prog"
      else
        ev_pool_launch run_entry_main "$name" "$prog"
        if [ "${has_tests[$n]}" -eq 1 ]; then
          ev_pool_launch run_entry_test "$name" "$prog"
        fi
      fi
    fi
    n=$((n + 1))
  done
  for pid in ${run_pids[@]+"${run_pids[@]}"}; do
    wait "$pid" || true
  done

  n=0
  while [ "$n" -lt "${#names[@]}" ]; do
    name="${names[$n]}"
    kind="${kinds[$n]}"
    prog="$corpus/$name.dawn"
    expect="$corpus/$name.expect"

    if [ ! -f "$prog" ]; then
      say_fail "$name:present" "$prog is on the roster and does not exist"
      n=$((n + 1))
      continue
    fi
    if [ ! -f "$expect" ]; then
      say_fail "$name:expect-file" "$expect does not exist"
      n=$((n + 1))
      continue
    fi

    if [ "${is_java_only[$n]}" -eq 1 ]; then
      rc="$(cat "$work/$name.jchk.rc")"
      if [ "$rc" -eq 0 ]; then
        say_fail "$name:use-java" "use-java entry unexpectedly succeeded under --dawnc"
      elif ! grep -Fq '`use java` is not available in this compiler' "$work/$name.jchk"; then
        say_fail "$name:use-java" "$(head -20 "$work/$name.jchk")"
      else
        jvm_only_verified=$((jvm_only_verified + 1))
      fi
      n=$((n + 1))
      continue
    fi

    # The transcript. stdin is /dev/null for the reason the differential gives:
    # a program that reads the terminal hangs a developer's shell and reads
    # something else in CI.
    out="$work/$name.out"
    rc="$(cat "$work/$name.run.rc")"
    if [ "$rc" -ne 0 ]; then
      say_fail "$name:run" "exit $rc" "$(head -20 "$work/$name.err")"
    elif ! diff -q "$expect" "$out" > /dev/null; then
      say_fail "$name:transcript" \
        "$(diff -u --label expect "$expect" --label actual "$out" | sed -n '1,25p')"
    fi
    # A failed `main` blocks only the transcript, which is the thing that reads
    # its output; the assertions below are a separate program run and answer
    # for themselves. The differential learned this the hard way -- blocking
    # every check on one failed stage hid a whole backend defect behind a JVM
    # crash (#51) -- and the two lanes here are worth keeping independent for
    # the same reason: an evidence hole that panics in `main` and an evidence
    # hole that answers the wrong number are different reports.

    # The assertion lane, and the roster's claim about it. A file that grew
    # `test` blocks while the roster still calls it `transcript` is the roster
    # going stale, which is the one thing a roster may not do.
    if [ "${has_tests[$n]}" -eq 1 ]; then
      if [ "$kind" != assertions ]; then
        say_fail "$name:lane" "carries test blocks but the roster calls it $kind"
      fi
      if [ "$(cat "$work/$name.test.rc")" -ne 0 ]; then
        say_fail "$name:assertions" "$(tail -20 "$work/$name.test")"
      fi
    elif [ "$kind" = assertions ]; then
      say_fail "$name:lane" "the roster calls it assertions and it has no test block"
    fi
    n=$((n + 1))
  done

  return 0
}

# ------------------------------------------------------------------ self-test
#
# Each probe below is one judgement in check_corpus, broken on purpose in a
# synthetic corpus. A gate whose checks cannot be shown to fire is a gate that
# reports "I looked" and "there was nothing there" with the same output.
self_test() {
  local probe_fail probes tmp idx p_running pid
  local -a probe_names=() probe_wants=() probe_pids=()
  st_tmp="$(mktemp -d)"
  tmp="$st_tmp"
  probe_fail=0
  probes=0
  p_running=0

  seed_corpus() {
    local d="$1"
    mkdir -p "$d/corpus"
    cat > "$d/corpus/effect_probe.dawn" <<'EOF'
effect Ask {
  fn ask() -> Int
}

fn thru(f: fn() -> Int !e) -> Int !e = f()

pub fn main() -> Unit !io = {
  with handle Ask { ask() => 41 }
  println(to_string(thru(() => ask() + 1)))
}

test "the probe answers through the slot" {
  with handle Ask { ask() => 41 }
  assert thru(() => ask() + 1) == 42
}
EOF
    printf '42\n' > "$d/corpus/effect_probe.expect"
    printf 'effect_probe assertions\n' > "$d/roster.txt"
  }

  run_probe_worker() { # name d cmd...
    local name="$1" d="$2" rc=0
    shift 2
    mkdir -p "$d"
    seed_corpus "$d"
    ( cd "$d" && "$@" )
    (
      corpus="$d/corpus"
      roster="$d/roster.txt"
      ev_jobs=1
      fail=0
      check_corpus > "$d/log" 2>&1
      exit "$fail"
    ) || rc=$?
    printf '%s\n' "$rc" > "$d/rc"
  }

  # probe <name> <expected: green|red> <mutation command...>
  probe() {
    local name="$1" want="$2" d
    shift 2
    probes=$((probes + 1))
    d="$tmp/$name"
    probe_names+=("$name")
    probe_wants+=("$want")
    if [ "$ev_jobs" -le 1 ]; then
      run_probe_worker "$name" "$d" "$@"
    else
      while [ "$p_running" -ge "$ev_jobs" ]; do
        wait -n || true
        p_running=$((p_running - 1))
      done
      run_probe_worker "$name" "$d" "$@" &
      probe_pids+=("$!")
      p_running=$((p_running + 1))
    fi
  }

  # The positive control. Without it every probe below could be passing for
  # the wrong reason -- a harness that reds on everything reds on mutants too.
  probe clean green true

  probe deleted-entry red rm corpus/effect_probe.dawn
  probe deleted-expect red rm corpus/effect_probe.expect
  probe wrong-answer red sh -c 'printf "43\n" > corpus/effect_probe.expect'
  probe unrostered-file red sh -c 'cp corpus/effect_probe.dawn corpus/effect_other.dawn'
  probe lane-downgraded red sh -c 'printf "effect_probe transcript\n" > roster.txt'
  probe unknown-lane red sh -c 'printf "effect_probe maybe\n" > roster.txt'
  probe assertions-without-tests red \
    sh -c 'sed "/^test /,\$d" corpus/effect_probe.dawn > t && mv t corpus/effect_probe.dawn'

  # The two lanes' own verdicts, each broken where the other cannot see it: an
  # `assert` that is false while the transcript still matches, and a `main`
  # that dies while every assertion still passes. If either lane could be
  # deleted without this self-test noticing, the roster's two words would mean
  # nothing.
  probe failing-assertion red \
    sh -c 'sed "s/== 42/== 43/" corpus/effect_probe.dawn > t && mv t corpus/effect_probe.dawn'
  probe dying-main red \
    sh -c 'sed "s/println(to_string(thru(() => ask() + 1)))/panic(\"gone\")/" corpus/effect_probe.dawn > t && mv t corpus/effect_probe.dawn'

  for pid in ${probe_pids[@]+"${probe_pids[@]}"}; do
    wait "$pid" || true
  done

  for idx in "${!probe_names[@]}"; do
    local pname="${probe_names[$idx]}" pwant="${probe_wants[$idx]}" d prc
    d="$tmp/$pname"
    prc="$(cat "$d/rc")"
    if [ "$pwant" = green ] && [ "$prc" -ne 0 ]; then
      printf '  %-34s SELF-TEST FAIL (wanted green, got red)\n' "$pname"
      head -20 "$d/log"
      probe_fail=1
    elif [ "$pwant" = red ] && [ "$prc" -eq 0 ]; then
      printf '  %-34s SELF-TEST FAIL (wanted red, stayed green)\n' "$pname"
      probe_fail=1
    fi
  done

  if [ "$probe_fail" -ne 0 ]; then
    echo "effect evidence self-test FAILED"
    return 1
  fi
  echo "effect evidence self-test ok ($probes probes)"
  return 0
}

if [ "$run_selftest" -eq 1 ]; then
  self_test
  exit $?
fi

check_corpus || true

if [ "$fail" -ne 0 ]; then
  echo "effect evidence contract FAILED"
  exit 1
fi
if [ -n "$dawnc" ] && [ "$jvm_only_verified" -gt 0 ]; then
  echo "effect evidence contract ok (--dawnc; $jvm_only_verified jvm-only use-java entry parse/refusal-verified)"
else
  echo "effect evidence contract ok"
fi
