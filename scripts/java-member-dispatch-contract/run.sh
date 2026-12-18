#!/usr/bin/env bash
# What `recv.member(args)` means when the member is a Java one (SYN-09).
#
# The parser cannot tell a member read from a member call: after `.` an
# UPPERCASE word became an `EFieldAcc` and a lowercase one an `EMethod`, which
# made a Java member reachable or not according to its host's naming style.
# `check_apply` now dispatches the call-shaped field access instead, so the call
# suffix decides, and the fixture below is the subject that can ask every
# question -- the JDK has no public uppercase INSTANCE method and no exported
# class with a public field and a public method of the same name, so a JDK-only
# subject can only reach half the rules. It is compiled here with
# `javac --release 21` and handed over with `--cp`, the same way a user's own
# classes arrive.
#
# Ten source mutants then compile private selfhost copies and each turns its own
# assertion red. The one asymmetry is deliberate and named where it happens:
# `java-first` breaks the Dawn qualified rules wholesale, so it reds the module
# assertion too; the constructor assertion is the one only it reds.
#
# shellcheck disable=SC2016  # the assertion sentences quote member names in
# backticks; they are diagnostics text, never command substitution.
set -euo pipefail

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dawn=${DAWN_BIN:-"$root/bin/dawn"}
here="$root/scripts/java-member-dispatch-contract"
work=$(mktemp -d "${TMPDIR:-/tmp}/java-member-dispatch-contract.XXXXXX")
trap 'rm -rf "$work"' EXIT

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

jobs="${DAWN_JAVA_MEMBER_DISPATCH_JOBS:-$(default_jobs)}"
case "$jobs" in
  ''|*[!0-9]*|0) fail "invalid DAWN_JAVA_MEMBER_DISPATCH_JOBS: $jobs (must be a positive integer)" ;;
esac

for command in javac python3; do
  command -v "$command" > /dev/null || fail "missing required command: $command"
done

"$dawn" --version > /dev/null

# Warm the selfhost JAR once and reuse the exact JDK resolved by the launcher
# with C1/SerialGC for short-lived compiler invocations so concurrent workers
# do not contend on C2 JIT/G1 threads (emitted bytecode is identical).
java_bin=""
use_direct_jar=0
if [ -z "${DAWN_BIN:-}" ] && [ -f "$root/build/dawn-selfhost.jar" ]; then
  java_bin=$(DAWN_LAUNCHER_PRINT_JAVA=1 "$dawn" --version 2>/dev/null || true)
  if [ -n "$java_bin" ] && [ -x "$java_bin" ]; then
    use_direct_jar=1
  fi
fi
if [ -z "$java_bin" ]; then
  java_bin="${JAVA_HOME:+$JAVA_HOME/bin/}java"
  command -v "$java_bin" > /dev/null || java_bin=java
fi

builder_cli="$dawn"
subject_cli="$dawn"
if [ "$use_direct_jar" -eq 1 ]; then
  builder_cli="$work/builder-cli"
  cat > "$builder_cli" <<EOF
#!/bin/sh
exec "$java_bin" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "$root/build/dawn-selfhost.jar" "\$@"
EOF
  chmod +x "$builder_cli"
  subject_cli="$builder_cli"
fi

classes="$work/classes"
mkdir -p "$classes"
javac --release 21 -d "$classes" "$here/fixture/fixture/Syn09.java"

# ---- assertions -------------------------------------------------------------
#
# Every assertion prints exactly one `ASSERT: <sentence>` line when it fails and
# nothing when it holds, so a mutant can be attributed to the sentence it broke
# rather than to "the contract went red".

ASSERT_STATIC='uppercase Java static methods are callable'
ASSERT_INSTANCE='uppercase Java instance methods are callable'
ASSERT_SAME_NAME='a call suffix selects the method over the same-named field'
ASSERT_READ='a bare member reference is still a static field read'
ASSERT_CTOR='a qualified Dawn constructor outranks the Java lookup'
ASSERT_MODULE='a module alias receiver keeps the Dawn qualified rules'
ASSERT_EXACT='Java member names match the JVM declaration exactly'
ASSERT_STATICNESS='staticness is part of the Java member match'
ASSERT_INSTANCE_FIELD='instance fields stay unreadable'
ASSERT_PARSER='an uppercase member after `.` stays a field access in the AST'
ASSERT_LSP='a Java call maps its arguments for the language server'

# `dawn run <subject>` must print exactly `ok`: each accept subject panics with
# the leg's own name when a call resolves to the wrong member, so a wrong answer
# that still type-checks is caught by its value.
assert_runs() {
  local cli=$1 subject=$2 sentence=$3 label=$4
  shift 4
  set +e
  "$cli" run "$@" "$here/$subject" > "$work/$label.out" 2> "$work/$label.err"
  local status=$?
  set -e
  if [ "$status" -ne 0 ] || [ "$(cat "$work/$label.out")" != "ok" ]; then
    printf 'ASSERT: %s\n' "$sentence"
    return 1
  fi
  return 0
}

# The reject subject reports every line in one pass, so one changed sentence
# leaves the others intact and each group can own its own assertion.
reject_diagnostics() {
  local cli=$1 label=$2
  set +e
  "$cli" run --cp "$classes" "$here/reject" > "$work/$label.out" 2> "$work/$label.err"
  set -e
  cat "$work/$label.out" "$work/$label.err"
}

assert_messages() {
  local haystack=$1 sentence=$2
  shift 2
  local needle
  for needle in "$@"; do
    if ! grep -Fq "$needle" "$haystack"; then
      printf 'ASSERT: %s\n' "$sentence"
      return 1
    fi
  done
  return 0
}

assert_parser_shape() {
  local cli=$1 label=$2
  "$cli" __parse "$here/shape.dawn" > "$work/$label.parse"
  if ! grep -Eq '^ *Apply nargs=2 ' "$work/$label.parse" ||
      ! grep -Eq '^ *FieldAccess IEEEremainder ' "$work/$label.parse"; then
    printf 'ASSERT: %s\n' "$ASSERT_PARSER"
    return 1
  fi
  return 0
}

# Hover inside the arguments of `Class.Member(args)`. The walk reaches the
# argument either way; what it cannot do without the XJava child mapping is
# carry the typed node, and a local's hover is rendered from that node alone.
assert_lsp_children() {
  local cli=$1 label=$2
  if ! python3 "$here/hover.py" "$cli" "$root" > "$work/$label.hover" 2>&1 ||
      ! grep -Fq 'let scale: Float' "$work/$label.hover"; then
    printf 'ASSERT: %s\n' "$ASSERT_LSP"
    return 1
  fi
  return 0
}

# Run a single named assertion against one toolchain CLI and write any
# `ASSERT: <sentence>` line(s) to `$out`.
run_one_assertion() {
  local cli=$1 label=$2 kind=$3 out=$4
  : > "$out"
  case "$kind" in
    static)
      assert_runs "$cli" accept/static_call.dawn "$ASSERT_STATIC" "$label-static" --cp "$classes" > "$out" || true
      ;;
    instance)
      assert_runs "$cli" accept/instance_call.dawn "$ASSERT_INSTANCE" "$label-instance" --cp "$classes" > "$out" || true
      ;;
    same)
      assert_runs "$cli" accept/same_name.dawn "$ASSERT_SAME_NAME" "$label-same" --cp "$classes" > "$out" || true
      ;;
    read)
      assert_runs "$cli" accept/member_read.dawn "$ASSERT_READ" "$label-read" --cp "$classes" > "$out" || true
      ;;
    qualified)
      assert_runs "$cli" qualified "$ASSERT_CTOR" "$label-qualified" > "$out" || true
      ;;
    reject)
      reject_diagnostics "$cli" "$label-reject" > "$work/$label-reject.all"
      {
        assert_messages "$work/$label-reject.all" "$ASSERT_EXACT" \
          '`fixture.Syn09` has no static method `upperstatic`' \
          '`fixture.Syn09` has no static method `LOWERSTATIC`' || true
        assert_messages "$work/$label-reject.all" "$ASSERT_STATICNESS" \
          '`fixture.Syn09` has no static method `UpperInstance`' \
          '`fixture.Syn09` has no method `UpperStatic`' || true
        assert_messages "$work/$label-reject.all" "$ASSERT_INSTANCE_FIELD" \
          '`fixture.Syn09` has no static field `inst`' || true
        assert_messages "$work/$label-reject.all" "$ASSERT_MODULE" \
          'cannot call a value of type Int' \
          'module `lib` has no exported value `NOPE`' || true
      } > "$out"
      ;;
    parse)
      assert_parser_shape "$cli" "$label" > "$out" || true
      ;;
    lsp)
      assert_lsp_children "$cli" "$label" > "$out" || true
      ;;
    *)
      fail "unknown assertion kind: $kind"
      ;;
  esac
}

# The whole public surface, run against one toolchain. Returns the assertion
# sentences that failed, one per line, so both the real gate and every mutant
# are judged by the same code.
run_all_assertions() {
  local cli=$1 label=$2
  local adir="$work/assert-$label"
  mkdir -p "$adir"
  local k
  for k in static instance same read qualified reject parse lsp; do
    run_one_assertion "$cli" "$label" "$k" "$adir/$k.out"
    cat "$adir/$k.out"
  done
}

# Build one private mutant compiler JAR and its CLI wrapper.
build_mutant_cli() {
  local name=$1
  local dir="$work/mutant-$name"
  mkdir -p "$dir"
  cp -R "$root/selfhost" "$dir/selfhost"
  cp -R "$root/compiler-plan" "$dir/compiler-plan"
  ln -s "$root/packages" "$dir/packages"
  mutate "$name" "$dir/selfhost"

  if ! "$builder_cli" build "$dir/selfhost" -o "$dir/compiler.jar" \
      > "$dir/build.out" 2>&1; then
    cat "$dir/build.out" >&2
    fail "$name mutant did not compile"
  fi

  printf '#!/bin/sh\nexec "%s" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -jar "%s" "$@"\n' "$java_bin" "$dir/compiler.jar" \
    > "$dir/cli"
  chmod +x "$dir/cli"
}

if [ "$jobs" -le 1 ]; then
  run_all_assertions "$subject_cli" subject > "$work/subject.assert"
  if [ -s "$work/subject.assert" ]; then
    cat "$work/subject.assert" >&2
    cat "$work"/subject-*.err 2>/dev/null >&2 || true
    fail "the Java member dispatch does not hold"
  fi
  echo "PASS  Java member dispatch: name, call suffix and receiver decide; case does not"
fi

# ---- mutants ----------------------------------------------------------------

mutate() {
  local name=$1 dir=$2
  python3 - "$name" "$dir/src/check/checker.dawn" "$dir/src/front/parser.dawn" \
      "$dir/src/lsp/lspq.dawn" <<'PY'
from pathlib import Path
import sys

name, checker_name, parser_name, lspq_name = sys.argv[1:]
paths = {
    "checker": Path(checker_name),
    "parser": Path(parser_name),
    "lspq": Path(lspq_name),
}
text = {key: path.read_text() for key, path in paths.items()}


def replace_once(key: str, old: str, new: str) -> None:
    if text[key].count(old) != 1:
        raise SystemExit(f"{name}: mutation anchor drifted in {key}: {old!r}")
    text[key] = text[key].replace(old, new)


DISPATCH_ARM = """        None -> {
          if not module_alias_receiver(cx, recv) {
            return check_method_call(cx, recv, fname, args0, expected, true, flo, fhi, lo, hi)
          }
        }"""

if name == "drop-dispatch":
    replace_once("checker", DISPATCH_ARM, "        None -> ()")
elif name == "static-only":
    replace_once(
        "checker",
        "          if not module_alias_receiver(cx, recv) {",
        "          if not module_alias_receiver(cx, recv) && static_field_target(cx, recv) != None {",
    )
elif name == "java-first":
    replace_once(
        "checker",
        DISPATCH_ARM,
        "        None -> ()",
    )
    replace_once(
        "checker",
        "    EFieldAcc(recv, fname, flo, fhi, _, _) -> {\n"
        "      match qual_ctor(cx, recv, fname) {",
        "    EFieldAcc(recv, fname, flo, fhi, _, _) -> {\n"
        "      return check_method_call(cx, recv, fname, args0, expected, true, flo, fhi, lo, hi)\n"
        "      match qual_ctor(cx, recv, fname) {",
    )
elif name == "drop-module-guard":
    replace_once(
        "checker",
        "          if not module_alias_receiver(cx, recv) {",
        "          if true {",
    )
elif name == "field-wins":
    replace_once(
        "checker",
        DISPATCH_ARM,
        """        None -> {
          var field_first = false
          match static_field_target(cx, recv) {
            Some(fq) -> {
              for f in cx.jsig.static_fields_of(fq) {
                if f.name == fname { field_first = true }
              }
            }
            None -> ()
          }
          if not module_alias_receiver(cx, recv) && not field_first {
            return check_method_call(cx, recv, fname, args0, expected, true, flo, fhi, lo, hi)
          }
        }""",
    )
elif name == "case-fold":
    replace_once(
        "checker",
        "    if m0.name == name && m0.is_static == is_static { matching = matching ++ [m0] }",
        "    if str.to_lower(m0.name) == str.to_lower(name) && m0.is_static == is_static {\n"
        "      matching = matching ++ [m0]\n"
        "    }",
    )
elif name == "drop-staticness":
    replace_once(
        "checker",
        "    if m0.name == name && m0.is_static == is_static { matching = matching ++ [m0] }",
        "    if m0.name == name { matching = matching ++ [m0] }",
    )
elif name == "bare-member-calls":
    replace_once(
        "checker",
        "            Some(fq) -> check_java_static_field(cx, fq, fname, flo, fhi, lo, hi)",
        "            Some(_) -> {\n"
        "              let no_args: List[Arg] = []\n"
        "              check_method_call(cx, target, fname, no_args, expected, false, flo, fhi, lo, hi)\n"
        "            }",
    )
elif name == "parser-uppercase-method":
    replace_once(
        "parser",
        "        let st3 = adv1(p, st2)\n"
        "        e = EFieldAcc(e, nt.text, nt.lo, nt.hi, e_lo(e), nt.hi)\n"
        "        st1 = st3",
        "        let st3 = adv1(p, st2)\n"
        "        if at_kind(p, st3, LPAREN) {\n"
        "          let (st6, args, close) = call_args(p, st3)?\n"
        "          e = EMethod(e, nt.text, args, nt.lo, nt.hi, e_lo(e), close.hi)\n"
        "          st1 = st6\n"
        "        } else {\n"
        "          e = EFieldAcc(e, nt.text, nt.lo, nt.hi, e_lo(e), nt.hi)\n"
        "          st1 = st3\n"
        "        }",
    )
elif name == "drop-lsp-children":
    replace_once(
        "lspq",
        # Only the Java arm, not the whole EFieldAcc match: SYN-05 gave the
        # same match an XCtor arm, and deleting all of it would break the
        # qualified-constructor sentence too -- a mutant two assertions redden
        # is a mutant neither of them owns. Without this arm an XJava call
        # falls through to walk_apply_value, whose shapes do not match, and
        # every type inside the call is dropped.
        """            Some(XJava(call, _, _, _, _)) -> {
              match call.target {
                Some(tt) -> { q = walk_e(qc, q, recv, Some(tt)) }
                None -> { q = walk_e(qc, q, recv, None) }
              }
              q = walk_list(qc, q, args, opt_list(call.args))
            }
""",
        "",
    )
else:
    raise SystemExit(f"unknown mutation: {name}")

for key, path in paths.items():
    path.write_text(text[key])
PY
}

# Each mutant: build a private compiler, then judge it by the same assertion set
# the subject went through. `owns` is the sentence only this mutant breaks;
# `keeps` is a sentence that must survive, which is what makes the mutant a
# discriminator rather than a way of breaking everything at once.
check_mutant() {
  local name=$1 owns=$2 keeps=$3
  local dir="$work/mutant-$name"
  build_mutant_cli "$name"
  run_all_assertions "$dir/cli" "$name" > "$dir/assert"
  if ! grep -Fxq "ASSERT: $owns" "$dir/assert"; then
    cat "$dir/assert" >&2
    fail "$name mutant did not turn its owning assertion red: $owns"
  fi
  if grep -Fxq "ASSERT: $keeps" "$dir/assert"; then
    cat "$dir/assert" >&2
    fail "$name mutant also broke the control assertion: $keeps"
  fi
  echo "PASS  $name compiles, then reds: $owns"
}

mutant_specs=(
  "drop-dispatch|$ASSERT_STATIC|$ASSERT_READ"
  "static-only|$ASSERT_INSTANCE|$ASSERT_STATIC"
  "java-first|$ASSERT_CTOR|$ASSERT_STATIC"
  "drop-module-guard|$ASSERT_MODULE|$ASSERT_CTOR"
  "field-wins|$ASSERT_SAME_NAME|$ASSERT_STATIC"
  "case-fold|$ASSERT_EXACT|$ASSERT_STATIC"
  "drop-staticness|$ASSERT_STATICNESS|$ASSERT_STATIC"
  "bare-member-calls|$ASSERT_READ|$ASSERT_STATIC"
  "parser-uppercase-method|$ASSERT_PARSER|$ASSERT_STATIC"
  "drop-lsp-children|$ASSERT_LSP|$ASSERT_STATIC"
)

if [ "$jobs" -le 1 ]; then
  for spec in "${mutant_specs[@]}"; do
    IFS='|' read -r m_name m_owns m_keeps <<< "$spec"
    check_mutant "$m_name" "$m_owns" "$m_keeps"
  done
else
  # Unified LPT work-stealing pool across all 10 mutant builds plus all 88
  # independent assertion checks (subject + 10 mutants): heavy mutant builds
  # launch first, and as builds finish their 8 assertions backfill free slots
  # immediately via `wait -n` so all workers stay busy with zero wave stalls.
  declare -A pid_kind=()
  declare -A pid_name=()
  pending_builds=()
  for spec in "${mutant_specs[@]}"; do
    IFS='|' read -r m_name _ _ <<< "$spec"
    pending_builds+=("$m_name")
  done
  pending_asserts=()
  mkdir -p "$work/assert-subject"
  for k in static instance same read qualified reject parse lsp; do
    pending_asserts+=("subject|$subject_cli|$k")
  done

  running=0
  launch_next() {
    if [ "${#pending_builds[@]}" -gt 0 ]; then
      local bn="${pending_builds[0]}"
      pending_builds=("${pending_builds[@]:1}")
      (
        set +e
        build_mutant_cli "$bn" > "$work/build-$bn.out" 2> "$work/build-$bn.err"
        echo "$?" > "$work/build-$bn.rc"
      ) &
      local pid=$!
      pid_kind[$pid]="build"
      pid_name[$pid]="$bn"
      running=$((running + 1))
      return 0
    fi
    if [ "${#pending_asserts[@]}" -gt 0 ]; then
      local item="${pending_asserts[0]}"
      pending_asserts=("${pending_asserts[@]:1}")
      local alabel acli akind
      IFS='|' read -r alabel acli akind <<< "$item"
      mkdir -p "$work/assert-$alabel"
      (
        set +e
        run_one_assertion "$acli" "$alabel" "$akind" "$work/assert-$alabel/$akind.out" \
          2> "$work/assert-$alabel/$akind.err"
        echo "$?" > "$work/assert-$alabel/$akind.rc"
      ) &
      local pid=$!
      pid_kind[$pid]="assert"
      pid_name[$pid]="$alabel:$akind"
      running=$((running + 1))
      return 0
    fi
    return 1
  }

  reap_one() {
    local done_pid=""
    wait -n -p done_pid || true
    running=$((running - 1))
    if [ -n "$done_pid" ] && [ "${pid_kind[$done_pid]:-}" = "build" ]; then
      local bn="${pid_name[$done_pid]}"
      local brc
      brc=$(cat "$work/build-$bn.rc" 2>/dev/null || echo 1)
      if [ "$brc" -eq 0 ]; then
        local k
        for k in static instance same read qualified reject parse lsp; do
          pending_asserts+=("$bn|$work/mutant-$bn/cli|$k")
        done
      fi
    fi
    if [ -n "$done_pid" ]; then
      unset 'pid_kind[$done_pid]'
      unset 'pid_name[$done_pid]'
    fi
  }

  while [ "${#pending_builds[@]}" -gt 0 ] || [ "${#pending_asserts[@]}" -gt 0 ] || [ "$running" -gt 0 ]; do
    while [ "$running" -lt "$jobs" ] && launch_next; do :; done
    if [ "$running" -gt 0 ]; then
      reap_one
    fi
  done

  # Verify subject first in exact original order.
  : > "$work/subject.assert"
  for k in static instance same read qualified reject parse lsp; do
    rc=$(cat "$work/assert-subject/$k.rc" 2>/dev/null || echo 1)
    if [ "$rc" -ne 0 ]; then
      cat "$work/assert-subject/$k.err" >&2 || true
      exit "$rc"
    fi
    cat "$work/assert-subject/$k.out" >> "$work/subject.assert"
  done
  if [ -s "$work/subject.assert" ]; then
    cat "$work/subject.assert" >&2
    cat "$work"/subject-*.err 2>/dev/null >&2 || true
    fail "the Java member dispatch does not hold"
  fi
  echo "PASS  Java member dispatch: name, call suffix and receiver decide; case does not"

  # Verify each mutant in exact original declaration order.
  for spec in "${mutant_specs[@]}"; do
    IFS='|' read -r m_name m_owns m_keeps <<< "$spec"
    brc=$(cat "$work/build-$m_name.rc" 2>/dev/null || echo 1)
    if [ "$brc" -ne 0 ]; then
      cat "$work/build-$m_name.err" >&2 || true
      exit "$brc"
    fi
    dir="$work/mutant-$m_name"
    : > "$dir/assert"
    for k in static instance same read qualified reject parse lsp; do
      rc=$(cat "$work/assert-$m_name/$k.rc" 2>/dev/null || echo 1)
      if [ "$rc" -ne 0 ]; then
        cat "$work/assert-$m_name/$k.err" >&2 || true
        exit "$rc"
      fi
      cat "$work/assert-$m_name/$k.out" >> "$dir/assert"
    done
    if ! grep -Fxq "ASSERT: $m_owns" "$dir/assert"; then
      cat "$dir/assert" >&2
      fail "$m_name mutant did not turn its owning assertion red: $m_owns"
    fi
    if grep -Fxq "ASSERT: $m_keeps" "$dir/assert"; then
      cat "$dir/assert" >&2
      fail "$m_name mutant also broke the control assertion: $m_keeps"
    fi
    echo "PASS  $m_name compiles, then reds: $m_owns"
  done
fi

echo "java-member-dispatch-contract: OK"
