#!/usr/bin/env bash
# `selfhost/builtins.dawn` is the builtin table as declarations. This holds it
# level with the table itself, in both directions, on every push.
#
#   ./scripts/builtin-decl-contract/run.sh
#
# Three steps, in this order:
#
#   1. the checker's own judgements are made to fail, against a synthetic
#      table (`--self-test`). A judgement whose red has never been observed is
#      a judgement nobody can rely on.
#   2. the real comparison: dump the table out of the compiler, take what
#      `dawn doc --builtins` publishes, and compare.
#   3. nineteen mutants (matrix.txt), each a perturbation of the real inputs held
#      in memory. The self-test proves the judgements *can* be red; these
#      prove they are red about this repository, which a synthetic table
#      cannot show -- a checker reading the wrong file passes every synthetic
#      case. Nothing is written: the working tree never holds a mutant.
#
# The dump is an ordinary Dawn project (`dump/`) with a path dependency on
# `selfhost`; it prints what `driver/builtin_mirror.builtin_mirror_lines()`
# returns, which is data rather than checker state, and needs no subcommand.
set -euo pipefail

# JVM CLI regression oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$root/scripts/builtin-decl-contract"
# shellcheck source=scripts/native_driver_contract.sh
source "$root/scripts/native_driver_contract.sh"

dawnc="${DAWNC_BIN:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dawnc)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "usage: run.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      dawnc="$2"
      shift 2
      ;;
    --dawnc=*)
      dawnc="${1#--dawnc=}"
      [ -n "$dawnc" ] || { echo "usage: run.sh [--dawnc <native dawnc>]" >&2; exit 2; }
      shift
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
  dawn="$dawnc"
else
  dawn=${DAWN_BIN:-"$root/bin/dawn"}
  case "$dawn" in /*) ;; *) dawn="$root/$dawn" ;; esac
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/builtin-decl-contract.XXXXXX")
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# The executable mutant list, in run order. It lives in check.py, which is what
# runs them; this reads it back and holds it equal to matrix.txt in both
# directions, so a mutant added to one and not the other is named here rather
# than silently dropped.
python3 - "$here/check.py" > "$work/matrix.executable" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("check", sys.argv[1])
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)
for name, _, _ in check.MUTANTS:
    print(name)
PY
grep -v '^#' "$here/matrix.txt" | grep -v '^$' > "$work/matrix.recorded" || true
cmp -s "$work/matrix.executable" "$work/matrix.recorded" || {
  diff -u "$work/matrix.recorded" "$work/matrix.executable" >&2 || true
  fail "matrix.txt and check.py's executable mutant list disagree"
}

python3 "$here/check.py" --self-test

"$dawn" --version > /dev/null
if [ -n "$dawnc" ]; then
  # Stage a portable selfhost copy without [java-deps] so the native driver can
  # run the pure-Dawn builtin mirror dump with zero Java calls.
  cp -R "$root/selfhost" "$work/selfhost"
  cp -R "$root/compiler-plan" "$work/compiler-plan"
  ln -s "$root/packages" "$work/packages"
  cp -R "$here/dump" "$work/dump"
  python3 - "$work/selfhost/dawn.toml" "$work/dump/dawn.toml" <<'PY'
from pathlib import Path
import sys

selfhost_toml = Path(sys.argv[1])
out = []
skipping = False
for line in selfhost_toml.read_text(encoding="utf-8").splitlines(True):
    s = line.strip()
    if s.startswith("["):
        skipping = (s == "[java-deps]")
    if not skipping:
        out.append(line)
selfhost_toml.write_text("".join(out), encoding="utf-8")

dump_toml = Path(sys.argv[2])
lines = []
for line in dump_toml.read_text(encoding="utf-8").splitlines(True):
    if line.strip().startswith("selfhost ="):
        lines.append('selfhost = "../selfhost"\n')
    else:
        lines.append(line)
dump_toml.write_text("".join(lines), encoding="utf-8")
PY
  "$dawnc" run -O0 "$work/dump" > "$work/dump.tsv"
  # P9 reads the published comptime flag as the command prints it, not as
  # doc.dawn would compute it: the export is the thing spec 7.2 points at.
  "$dawnc" doc --builtins > "$work/builtins.json"
else
  "$dawn" run "$here/dump" > "$work/dump.tsv"
  # P9 reads the published comptime flag as the command prints it, not as
  # doc.dawn would compute it: the export is the thing spec 7.2 points at.
  "$dawn" doc --builtins > "$work/builtins.json"
fi

python3 "$here/check.py" --dump "$work/dump.tsv" --export "$work/builtins.json" --root "$root"
python3 "$here/check.py" --dump "$work/dump.tsv" --export "$work/builtins.json" --root "$root" --mutants

echo "PASS  the builtin mirror and the builtin table say the same thing"
