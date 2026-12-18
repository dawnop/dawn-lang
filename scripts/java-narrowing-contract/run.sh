#!/usr/bin/env bash
# Java Object may widen to Object, but it may narrow only through checked cast.
#
# The public legs pin checker rejection and the interop paths that remain. Two
# source mutants then compile and execute private selfhost copies: restoring
# the checker exception fails its unit test, while restoring an unreachable
# backend CHECKCAST is caught by the structural half of this contract.
#
#   ./scripts/java-narrowing-contract/run.sh
#
# `rejected.expected` is one `D` line: the diagnostic the checker must produce,
# span and candidate list included. No `--record`; when the wording moves on
# purpose, copy the line the failure prints into the file.
set -euo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dawn=${DAWN_BIN:-"$root/bin/dawn"}
here="$root/scripts/java-narrowing-contract"
work=$(mktemp -d "${TMPDIR:-/tmp}/java-narrowing-contract.XXXXXX")
priv_root=$(mktemp -d "${TMPDIR:-/tmp}/java-narrowing-priv.XXXXXX")
trap 'rm -rf "$work" "$priv_root"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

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

jobs="${DAWN_JAVA_NARROWING_JOBS:-$(default_jobs)}"
case "$jobs" in
  ''|*[!0-9]*|0) fail "invalid DAWN_JAVA_NARROWING_JOBS: $jobs (must be a positive integer)" ;;
esac

"$dawn" --version > /dev/null

# Warm the selfhost JAR once and reuse the exact JDK resolved by the launcher
# with C1/SerialGC for the short-lived compiler driver JVM so concurrent
# mutant test runs avoid C2/G1 thread contention; compiled test JARs run in
# their own JVM with default runtime flags.
compiler_cli="$dawn"
if [ -z "${DAWN_BIN:-}" ] && [ -f "$root/build/dawn-selfhost.jar" ]; then
  java_bin=$(DAWN_LAUNCHER_PRINT_JAVA=1 "$dawn" --version 2>/dev/null || true)
  if [ -n "$java_bin" ] && [ -x "$java_bin" ]; then
    real_jar=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$root/build/dawn-selfhost.jar")
    compiler_cli="$work/compiler-cli"
    cat > "$compiler_cli" <<EOF
#!/bin/sh
exec "$java_bin" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$real_jar" "\$@"
EOF
    chmod +x "$compiler_cli"
  fi
fi

run_public_checks() {
  "$compiler_cli" __check "$here/rejected.dawn" > "$work/rejected.raw"
  grep '^D' "$work/rejected.raw" |
    sed 's|\t[^\t]*/\([^\t/]*\)\t|\t\1\t|' > "$work/rejected.got" || true
  diff -u "$here/rejected.expected" "$work/rejected.got" ||
    fail "Object-to-reference rejection changed"

  local accepted
  accepted=$("$compiler_cli" run "$here/accepted.dawn")
  [ "$accepted" = "ok" ] || fail "accepted interop paths printed: $accepted"

  check_backend_shape "$root/selfhost/src/jvm/help.dawn"
  echo "PASS  Object narrowing is rejected; checked cast and safe bridges run"
}

check_backend_shape() {
  python3 - "$1" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
start = text.index("pub fn adapt_java_arg(")
end = text.index("\n}\n\n## `new C[n]`", start) + 2
body = text[start:end]
forbidden = ("TyJava", "OP_CHECKCAST", "visitTypeInsn", "is_assignable", "internal_of")
found = [token for token in forbidden if token in body]
if found:
    raise SystemExit("hidden reference cast in adapt_java_arg: " + ", ".join(found))
PY
}

# The anchors live in mutate.py, one registered mutation per private copy, so
# mutation-anchor-preflight.py proves each one matches exactly once before any
# build, not only when this contract runs.
mutate() { # mutation, selfhost-copy
  python3 "$here/mutate.py" "$1" "$2"
}

run_checker_mutant() {
  local dir="$work/checker-work"
  mkdir -p "$dir"
  ln -s "$root/packages" "$dir/packages"
  cp -R "$root/compiler-plan" "$dir/compiler-plan"
  local checker_mutant="$dir/selfhost"
  cp -R "$root/selfhost" "$checker_mutant"
  mutate object-scorer-exception "$checker_mutant"
  if "$compiler_cli" test "$checker_mutant" > "$work/checker-mutant.out" 2>&1; then
    fail "restored Object scorer exception stayed green"
  fi
  grep -Fq 'Java Object arguments require checked narrowing' "$work/checker-mutant.out" || {
    cat "$work/checker-mutant.out" >&2
    fail "checker mutant missed its owning test"
  }
  echo "PASS  restored Object scorer exception turns its unit test red"
}

run_backend_mutant() {
  local dir="$work/backend-work"
  mkdir -p "$dir"
  ln -s "$root/packages" "$dir/packages"
  cp -R "$root/compiler-plan" "$dir/compiler-plan"
  local backend_mutant="$dir/selfhost"
  cp -R "$root/selfhost" "$backend_mutant"
  mutate backend-checkcast "$backend_mutant"
  if ! "$compiler_cli" test "$backend_mutant" > "$work/backend-mutant.out" 2>&1; then
    cat "$work/backend-mutant.out" >&2
    fail "backend CHECKCAST mutant did not compile and run"
  fi
  if check_backend_shape "$backend_mutant/src/jvm/help.dawn" > "$work/backend-shape.out" 2>&1; then
    fail "backend CHECKCAST mutant passed the structural gate"
  fi
  grep -Fq 'hidden reference cast in adapt_java_arg' "$work/backend-shape.out" || {
    cat "$work/backend-shape.out" >&2
    fail "backend mutant failed for the wrong structural reason"
  }
  echo "PASS  compilable backend CHECKCAST mutant turns the structure gate red"
}

# Two concurrent `dawn test selfhost` runs share hardcoded `/tmp/dawn-selfhost-*`
# scratch paths inside selfhost inline tests, so only run both mutant test
# suites concurrently when each can be placed in its own private `/tmp` mount
# namespace. Otherwise run `public` alongside `checker` and serialize `backend`.
can_private_tmp() {
  local probe="$priv_root/probe"
  mkdir -p "$probe"
  command -v unshare > /dev/null 2>&1 || return 1
  DAWN_JN_ROOT="$root" DAWN_JN_WORK="$work" DAWN_JN_CLI="$compiler_cli" unshare -r -m bash -c '
    set -euo pipefail
    for p in "$DAWN_JN_ROOT" "$DAWN_JN_WORK"; do
      case "$p" in
        /tmp/*)
          rel="${p#/tmp/}"
          if [ ! -e "$1/$rel" ]; then
            mkdir -p "$1/$rel"
            mount --bind "$p" "$1/$rel"
          fi
          ;;
      esac
    done
    mount --rbind "$1" /tmp
    [ -d "$DAWN_JN_WORK" ] && [ -d "$DAWN_JN_ROOT" ] && [ -x "$DAWN_JN_CLI" ]
  ' _ "$probe" > /dev/null 2>&1
}

run_in_private_tmp() { # priv-tmp-dir, fn-name
  local ptmp="$1" fn="$2"
  mkdir -p "$ptmp"
  export DAWN_JN_PRIV_TMP="$ptmp"
  export DAWN_JN_ROOT="$root"
  export DAWN_JN_WORK="$work"
  case "$fn" in
    checker)
      unshare -r -m bash -c '
        set -euo pipefail
        for p in "$DAWN_JN_ROOT" "$DAWN_JN_WORK"; do
          case "$p" in
            /tmp/*)
              rel="${p#/tmp/}"
              if [ ! -e "$DAWN_JN_PRIV_TMP/$rel" ]; then
                mkdir -p "$DAWN_JN_PRIV_TMP/$rel"
                mount --bind "$p" "$DAWN_JN_PRIV_TMP/$rel"
              fi
              ;;
          esac
        done
        mount --rbind "$DAWN_JN_PRIV_TMP" /tmp
        export TMPDIR=/tmp
        if "$1" test "$2" > "$3" 2>&1; then
          echo "FAIL: restored Object scorer exception stayed green" >&2
          exit 1
        fi
        grep -Fq "Java Object arguments require checked narrowing" "$3" || {
          cat "$3" >&2
          echo "FAIL: checker mutant missed its owning test" >&2
          exit 1
        }
        echo "PASS  restored Object scorer exception turns its unit test red"
      ' _ "$compiler_cli" "$work/checker-work/selfhost" "$work/checker-mutant.out"
      ;;
    backend)
      unshare -r -m bash -c '
        set -euo pipefail
        for p in "$DAWN_JN_ROOT" "$DAWN_JN_WORK"; do
          case "$p" in
            /tmp/*)
              rel="${p#/tmp/}"
              if [ ! -e "$DAWN_JN_PRIV_TMP/$rel" ]; then
                mkdir -p "$DAWN_JN_PRIV_TMP/$rel"
                mount --bind "$p" "$DAWN_JN_PRIV_TMP/$rel"
              fi
              ;;
          esac
        done
        mount --rbind "$DAWN_JN_PRIV_TMP" /tmp
        export TMPDIR=/tmp
        if ! "$1" test "$2" > "$3" 2>&1; then
          cat "$3" >&2
          echo "FAIL: backend CHECKCAST mutant did not compile and run" >&2
          exit 1
        fi
      ' _ "$compiler_cli" "$work/backend-work/selfhost" "$work/backend-mutant.out"
      if check_backend_shape "$work/backend-work/selfhost/src/jvm/help.dawn" > "$work/backend-shape.out" 2>&1; then
        fail "backend CHECKCAST mutant passed the structural gate"
      fi
      grep -Fq 'hidden reference cast in adapt_java_arg' "$work/backend-shape.out" || {
        cat "$work/backend-shape.out" >&2
        fail "backend mutant failed for the wrong structural reason"
      }
      echo "PASS  compilable backend CHECKCAST mutant turns the structure gate red"
      ;;
  esac
}

prep_mutant() { # subdir, mutation
  local dir="$work/$1" mut="$2"
  mkdir -p "$dir"
  ln -s "$root/packages" "$dir/packages"
  cp -R "$root/compiler-plan" "$dir/compiler-plan"
  cp -R "$root/selfhost" "$dir/selfhost"
  mutate "$mut" "$dir/selfhost"
}

if [ "$jobs" -le 1 ]; then
  run_public_checks
  run_checker_mutant
  run_backend_mutant
elif can_private_tmp; then
  # Both selfhost mutant test runs get isolated private `/tmp` mounts, so
  # `public`, `checker`, and `backend` execute concurrently with zero `/tmp`
  # races and replay stdout in exact original order.
  prep_mutant checker-work object-scorer-exception
  prep_mutant backend-work backend-checkcast
  pids=()
  running=0
  launch_priv() {
    local id=$1
    shift
    (
      set +e
      "$@" > "$work/res-$id.out" 2> "$work/res-$id.err"
      echo "$?" > "$work/res-$id.rc"
    ) &
    pids+=($!)
    running=$((running + 1))
    if [ "$running" -ge "$jobs" ]; then
      wait -n || true
      running=$((running - 1))
    fi
  }
  launch_priv checker run_in_private_tmp "$priv_root/checker" checker
  launch_priv backend run_in_private_tmp "$priv_root/backend" backend
  launch_priv public run_public_checks
  for pid in "${pids[@]}"; do wait "$pid" || true; done
  for id in public checker backend; do
    rc=$(cat "$work/res-$id.rc" 2>/dev/null || echo 1)
    if [ "$rc" -ne 0 ]; then
      cat "$work/res-$id.err" >&2 || true
      exit "$rc"
    fi
    cat "$work/res-$id.out"
  done
else
  # Host blocks unprivileged mount namespaces: run `public` alongside `checker`,
  # then run `backend` serially so the two selfhost test suites never race on
  # hardcoded `/tmp/dawn-selfhost-*` paths.
  (
    set +e
    run_public_checks > "$work/res-public.out" 2> "$work/res-public.err"
    echo "$?" > "$work/res-public.rc"
  ) &
  p_pub=$!
  (
    set +e
    run_checker_mutant > "$work/res-checker.out" 2> "$work/res-checker.err"
    echo "$?" > "$work/res-checker.rc"
  ) &
  p_chk=$!
  wait "$p_pub" || true
  wait "$p_chk" || true
  for id in public checker; do
    rc=$(cat "$work/res-$id.rc" 2>/dev/null || echo 1)
    if [ "$rc" -ne 0 ]; then
      cat "$work/res-$id.err" >&2 || true
      exit "$rc"
    fi
    cat "$work/res-$id.out"
  done
  run_backend_mutant
fi
