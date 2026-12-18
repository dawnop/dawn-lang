#!/usr/bin/env bash
# The gate for tea_core's reconciler: a corpus differential against the
# reconciler it replaced, plus the mutants that give the differential teeth.
#
#   ./scripts/tea-reconciler-contract/run.sh
#
# Nothing to re-record: this harness has no golden file. The expectation is
# oracle/, a program, and the corpus is compared against what it computes, so
# an intended change is a change to the oracle rather than to a transcript.
#
# Why a gate and not a consumer. `tea_core/diff` has no production caller and
# cannot get one on a terminal: the presenter's increment is a screen row, not a
# node (packages/tea-term/src/present.dawn says why in its own first lines), a
# row-mode layout shifts every line below a height change so partial repaint
# does not exist, and a driver deciding *whether* to repaint needs `==` rather
# than a patch list. The real consumer is a host with addressable nodes, which
# this tree does not have yet. So the tree diff would ship untested by anything
# that runs -- around 250 lines of a contract nobody exercises -- and this is
# what is put in its place instead: an oracle that says what the answers must
# be, and mutants that say the oracle is looking.
#
# oracle/ holds the pre-split reconciler verbatim, the corpus, and the
# translation between the two op sets. mutants.sh breaks one production line at
# a time and requires each break to be seen.
#
# What each half is worth, measured rather than assumed. Of the 32 mutants, the
# packages' own suites kill all 32 and the oracle project's command reds for 26
# (it never reaches the walk, which routing rather than reconciling uses, nor
# the DOM vocabulary, which it does not depend on). So the differential buys no
# mutant coverage, and that is not the claim being made for it: the package
# suites were written next to the implementation and could have been written to
# agree with a mistake in it, while the pre-split reconciler was written before
# any of this and cannot have been. The differential is the migration oracle;
# the mutants are the suites' oracle. Neither replaces the other, and the day
# the differential also kills something is the day it was doing two jobs.
#
# Read that 26 narrowly. `dawn test` on the oracle project runs `tea_core/diff`
# own blocks too, so the number counts commands that went red and not pairs
# that disagreed. Eleven of the 32 are about keyed pairing, which the
# differential cannot reach at all: mutants.sh says why.
set -euo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"
here="$root/scripts/tea-reconciler-contract"
cd "$root"

dawnc="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"
      shift 2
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
  if ! "$dawnc" test -O0 "$here/oracle"; then
    echo "FAIL: the differential is red before any mutant was applied" >&2
    exit 1
  fi
  exec "$here/mutants.sh" --dawnc "$dawnc"
fi

# warm the toolchain first: bin/dawn announces a rebuild on stderr
./bin/dawn --version > /dev/null
dawn_java="$(DAWN_LAUNCHER_PRINT_JAVA=1 ./bin/dawn)"
jar="$root/build/dawn-selfhost.jar"

# The positive control. A mutant run whose baseline was already red would
# report every mutant killed and mean nothing.
if ! "$dawn_java" -XX:-UsePerfData -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$jar" test "$here/oracle"; then
  echo "FAIL: the differential is red before any mutant was applied" >&2
  exit 1
fi

"$here/mutants.sh"
