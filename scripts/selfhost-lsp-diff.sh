#!/usr/bin/env bash
# Differential for the language server against the previous release (the N-1
# oracle since kotlin-final): a scripted LSP session (initialize,
# open/change/close, hover, definition, completion and its resolve (std names not yet imported among them), symbols, signature help,
# constant and comptime values on hover, literals on hover, `##` doc comments
# on hover and on `use` lines, inlay hints (left-out defaults among them, with their folded values), semantic tokens (full and a range), references (in one file and across files), rename (prepared and applied across files) and document highlights, handler arms' operation names, folded values of closed pure
# expressions on hover, ranges in a for head, formatting over a two-module project + a standalone buffer) runs
# against both toolchains and every JSON message must agree after normalization (parsed and re-serialized with sorted keys — key order and
# whitespace are transport detail, values and message order are not).
#
# Two knobs, and they are not the same knob:
#
#   DAWN_BIN   the *oracle* -- what this session is compared against. Defaults
#              to the N-1 release, unpacked into a seed_root.
#   DAWN_SELF  the *subject* -- the toolchain under test. Defaults to
#              ./bin/dawn, the JVM one.
#
# The subject used to be hardcoded, which meant that wiring `lsp` into the
# native driver would have left this gate green while executing not one native
# byte -- the same shape scripts/classfile-verify was caught in. K-B3 made it
# switchable; scripts/native-cli-diff.sh sets it to the native binary.
set -euo pipefail

# JVM LSP regression and Java resolution oracle; keep this consumer independent of the default chain.
export DAWN_SEED_CHAIN=jar
cd "$(dirname "$0")/.."

ROOT=$(pwd)
. scripts/seedjar.sh
# EMITCHANGE_MODE=range turns "the seed" into the change's base toolchain
# (scripts/emitrange.sh); the rest of the script is unchanged.
. scripts/emitrange.sh
range_enter
SELF=${DAWN_SELF:-./bin/dawn}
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
OUT=${TMPDIR:-/tmp}/selfhost-lsp-diff.$$
mkdir -p "$OUT/proj/src"
# The wrapper runs from a seed_root: the repo with std/ swapped for the
# seed's own released std (seedjar.sh). Session documents are absolute paths
# under $OUT, unaffected by the cwd move.
#
# And it names that std in DAWN_STD, the spelling the cwd-relative `std`
# resolved to. Older seeds found it off the cwd; a seed from #291 on never
# reads the cwd, and with no DAWN_STD would answer from its embedded copy,
# whose definitions name no file -- every definition into std would then
# differ from the subject's for a reason that is not the subject's. Set in the
# wrapper, not inherited, because the caller's DAWN_STD (native-cli-diff
# exports the checkout's) is HEAD's std, which a seed cannot check.
SEEDJAR="$(seed_jar)"
SEEDJAVA="$(seed_java)"
seed_root "$OUT/seed-root"
printf '#!/bin/sh\ncd "%s" && DAWN_STD="%s" exec "%s" -XX:-UsePerfData -Xss512m -XX:+UseSerialGC -jar "%s" "$@"\n' \
  "$OUT/seed-root" "$OUT/seed-root/std" "$SEEDJAVA" "$SEEDJAR" > "$OUT/seed-cli"
chmod +x "$OUT/seed-cli"
REF=${DAWN_BIN:-"$OUT/seed-cli"}
SELF_RUN="$SELF"
if [ -z "${DAWN_SELF:-}" ]; then
  ./bin/dawn --version > /dev/null
  HEAD_JAVA="$(DAWN_LAUNCHER_PRINT_JAVA=1 ./bin/dawn)"
  HEAD_JAR="$ROOT/build/dawn-selfhost.jar"
  printf '#!/bin/sh\nDAWN_STD="${DAWN_STD:-%s}" exec "%s" -XX:-UsePerfData -Xss512m -Xmx2g -XX:+UseSerialGC -jar "%s" "$@"\n' \
    "$ROOT/std" "$HEAD_JAVA" "$HEAD_JAR" > "$OUT/head-cli"
  chmod +x "$OUT/head-cli"
  SELF_RUN="$OUT/head-cli"
fi
if [ -z "${KEEP:-}" ]; then trap 'rm -rf "$OUT"' EXIT; fi

cat > "$OUT/proj/src/util.dawn" <<'EOF'
pub type Shape =
  | Circle(radius: Float)
  | Rect(w: Float, h: Float)

pub type Point = { x: Int, y: Int }

pub type Combine = Op(f: fn(Int, Int) -> Int)

pub const LIMIT: Int = 42

pub opaque type Only = Float
pub alias Label = String
pub opaque type DUAL = Float
pub const DUAL: Int = 7

pub fn area(s: Shape) -> Float =
  match s {
    Circle(r) -> 3.14 * r * r
    Rect(w, h) -> w * h
  }

## `n` past the limit.
##
## Two lines of doc, so the hover shows one comment, not one line.
pub fn helper(n: Int) -> Int = n + LIMIT

pub fn pad_to(s: String, width: Int, fill: String = " ",
  why: String = "a default far wider than any signature shows") -> String =
  if width > 0 { s ++ fill } else { why }
EOF

# The same import spelling can name both a type and a witness constant.
cat > "$OUT/proj/src/selective.dawn" <<'EOF'
use util.{Only as O, Label as Text, DUAL as D, LIMIT as CAP}
fn identity(x: O, label: Text) -> O = x
fn dual(x: D) -> D = x
fn value() -> Int = D + CAP
EOF

# Calls into a function with defaults: what hover renders for one, and the
# signature help a client asks for while an argument list is open -- by
# position, by name, after a pipe, and mid-edit, where the buffer no longer
# parses and the callee is resolved by name.
cat > "$OUT/proj/src/calls.dawn" <<'EOF'
use util.{pad_to}
use util as u

pub fn calls() -> String = {
  let a = pad_to("x", 4)
  let b = u.pad_to("y", 3, fill = "-")
  let c = "z" |> pad_to(2)
  a ++ b ++ c
}
EOF

# Constants and comptime blocks, whose values hover reads from the analysis
# (docs/lsp-hover-design.md): declared here, imported from util by name and
# through an alias, taken from std, a table long enough to be cut, and one
# comptime refuses -- plus, after a change, a module whose errors mean comptime
# never ran.
cat > "$OUT/proj/src/consts.dawn" <<'EOF'
use std/memfs
use util.{LIMIT}
use util as u

const MASK: Int = comptime { 1 << 20 }
const SQUARES: List[Int] = comptime { squares(100) }
const GREETING: String = "hi\tthere"
const SEED: Int = hash(1)

fn squares(n: Int) -> List[Int] = {
  var out: List[Int] = []
  var i = 0
  while i < n {
    out = out ++ [i * i]
    i = i + 1
  }
  out
}

pub fn total() -> Int = LIMIT + u.LIMIT + MASK

pub fn root() -> String = memfs.BASE
EOF

# Literals, whose hover adds a value line under the type
# (docs/lsp-hover-design.md §4): an Int in decimal, with underscores, in 0x
# and 0b; a Char written plainly, as an escape and as a \u{...}; a Float that
# is exactly a double and one that is not; a string with escapes, and one
# with an interpolation, which is an expression: closed and pure here, so hover
# folds it (§C5).
cat > "$OUT/proj/src/literals.dawn" <<'EOF'
const MASK: Int = 0xFF

pub fn ints() -> List[Int] = [255, 0b1010, 1_000_000]

pub fn chars() -> List[Char] = ['é', '\n', '\u{1F600}']

pub fn floats() -> List[Float] = [1.5, 1.1]

pub fn strings() -> List[String] = ["héllo\n", "n = ${MASK}"]
EOF

# Ranges in a for head (docs/lsp-hover-design.md §R1): the `..` and the gap
# around it name the loop, a bound keeps its own answer, a count is claimed
# only when both bounds are known (literals, a signed one, a constant), and a
# range inside a staged `for` body is still a host loop.
cat > "$OUT/proj/src/ranges.dawn" <<'EOF'
const N: Int = 5

type Val = { name: String }
type Slot = { tag: String }
type Span = { n: Int }

fn span(n: Int) -> Span = Span { n = n }

impl StagedIter[Span, ^{}] {
  type Item = Val
  effect StagedIter = !io
  fn staged_for(r: Span, body: fn(Val) -> Unit !io ^{}, at: Loc) -> Unit !io = body(Val { name = "i" })
}

impl StagedVar[Val, ^{}] {
  type Cell = Slot
  effect StagedVar = !io
  fn var_open(v: Val) -> Slot !io = Slot { tag = v.name }
  fn var_get(c: Slot) -> Val !io = Val { name = c.tag }
  fn var_set(c: Slot, v: Val) -> Unit !io = ()
}

pub fn loops(xs: List[Int]) -> Unit !io = {
  for a in 1..7 { println("${a}") }
  for b in 0..len(xs) { println("${b}") }
  for c in 9..3 { println("${c}") }
  for d in 2..N { println("${d}") }
  for e in 4..5 { println("${e}") }
  for f in -3..3 { println("${f}") }
  var acc = Val { name = "a" }
  for v in span(4) {
    for g in 2..6 { println("${g}") }
    acc = v
  }
}
EOF

# This is a valid range-hover fixture, so a protocol header refusal must not
# silently turn the staged-body queries into recovery-only coverage.
# Checked in parallel with the two read-only LSP sessions below.

# A std opaque type written in a signature: hover names it, and definition
# names the declaration's own name in std's file (#589).
cat > "$OUT/proj/src/stdtype.dawn" <<'EOF'
use std/cursor.{Cursor}

pub fn keep(c: Cursor) -> Cursor = c
EOF

# Operators and typed literals on hover (docs/lsp-hover-design.md §O1, §L2):
# an operator over a type's own impl (here and in std), over a primitive and
# folded; a literal taken at Float and at library types, signed and not.
cat > "$OUT/proj/src/optypes.dawn" <<'EOF'
use std/narrow.{F32}

type V = { n: Int }

impl Add[V] {
  fn add(a: V, b: V) -> V = V { n = a.n + b.n }
}

fn sum(p: V, q: V) -> V = p + q

fn neg(x: F32) -> F32 = -x

fn plus(x: F32, y: F32) -> F32 = x + y

fn prim(a: Int, b: Int) -> Bool = a + 1 < b

fn total[T: Add](a: T, b: T) -> T = a + b

fn less[T: Ord](a: T, b: T) -> Bool = a < b

fn folded() -> Int = 6 * 7

fn lits() -> Unit = {
  let a: Float = 7
  let b: F32 = 0.1
  let c: F32 = -0.0
  let d: Int = 200
  let e: Float = -1.5
  let f: Float = 1.0 / 2
  let g: Int = -0xFF
  let _ = (a, b, c, d, e, f, g)
}
EOF

# Folded values on hover (docs/lsp-hover-design.md §C5): a closed, pure
# expression shows its value after the type; one that names an outer local,
# calls something with an effect, runs past the editor's fuel or depth, only
# repeats its source, is Unit, or may `return` out of itself shows the type
# alone. scripts/native-cli-diff.sh runs this session on the native server too.
cat > "$OUT/proj/src/evals.dawn" <<'EOF'
const LIMIT: Int = 10

fn fib(n: Int) -> Int = if n < 2 { n } else { fib(n - 1) + fib(n - 2) }

fn down(n: Int) -> Int = if n == 0 { 0 } else { 1 + down(n - 1) }

fn spin(n: Int) -> Int = {
  var i = 0
  var acc = 0
  while i < n {
    acc = acc + i
    i = i + 1
  }
  acc
}

fn noisy(n: Int) -> Int !io = n + 1

pub fn probe(k: Int) -> Int !io = {
  let a = fib(15) + 1
  let b = "n=${fib(10)} limit=${LIMIT}"
  let c = map([1, 2, 3], x => x * x)
  let e = k + 1
  let f = noisy(1) + 2
  let h = spin(60000) + 3
  let i = down(1600) + 4
  let j = down(1400) + 5
  let l = [1, 2, 3]
  let m = if 1 > 2 { () } else { () }
  let n = if 1 > 3 { return 0 } else { 5 * 2 }
  println("${a}${b}${c}${e}${f}${h}${i}${l}${m}${n}")
  a + j
}
EOF

# Inlay hints (docs/lsp-hover-design.md §A4): inferred let types, one per
# destructured name, none where a type is written or too long; lambda
# parameters; the named effects of a call -- an operation, a std function, a
# local function value, a trailing-block call -- and none for a pure call or an
# effect-polymorphic one; parameter names, which the session turns on in
# `initializationOptions`, hidden for a same-named variable and a single
# argument. Asked for over the whole file, then over two lines of it.
cat > "$OUT/proj/src/inlays.dawn" <<'EOF'
use std/io
use std/io.{Fs}
use util.{pad_to}

pub effect Ask {
  fn ask() -> Int
}

fn twice[!e](f: fn() -> Int !e) -> Int !e = f() + f()

fn each(xs: List[Int], f: fn(Int) -> Unit) -> Unit !Fs = {
  let _ = io.exists("each")
  for x in xs { f(x) }
}

pub fn answered() -> Int = {
  with handle Ask {
    ask() => 21
  }
  ask() + ask()
}

pub fn load(p: String) -> String !Fs !Ask = {
  let text = io.read_file(p)
  let (n, tag) = (ask(), "x")
  let width: Int = n
  let xs = map([1, 2], x => x + width)
  let long = [[(1, "a", 1.5, true)]]
  let padded = pad_to(tag, width, "-")
  let got = twice(() => n)
  let peek = () => io.exists(p)
  each(xs) { k =>
    let _ = k
  }
  match text {
    Ok(t) -> "${t}${padded}${got}${len(long)}${peek()}"
    Err(_) -> ""
  }
}
EOF

# Left-out default arguments (docs/lsp-hover-design.md §B1): by position,
# named out of order, a trailing block, UFCS, a pipe, a std default that reads an earlier parameter, a text past the
# bound, and a module-qualified call that leaves out its first parameter --
# whose default fill starts where the alias does and must not be taken for a
# UFCS receiver. On by default; the session does not mention the key.
cat > "$OUT/proj/src/dflt.dawn" <<'EOF'
pub fn span(lo: Int = 0, hi: Int = 9) -> Int = hi - lo
EOF

cat > "$OUT/proj/src/defaults.dawn" <<'EOF'
use std/cursor
use dflt as df
use util.{pad_to}

fn each(xs: List[Int], step: Int = 1, f: fn(Int) -> Unit) -> Unit = {
  for x in xs { f(x + step) }
}

pub fn run(s: String) -> Int = {
  let a = pad_to(s, 4)
  let b = pad_to(width = 2, s = "x", why = "w")
  each([1]) { n =>
    let _ = n
  }
  let c = s.pad_to(3)
  let d = "x" |> pad_to(2)
  let e = df.span()
  let f = df.span(hi = 3)
  let g = cursor.find(s, "a")
  len(a ++ b ++ c ++ d) + e + f + (if g == None { 0 } else { 1 })
}
EOF

# Left-out defaults with values (docs/lsp-hover-design.md §C4): a constant,
# an expression over a call, an interpolation, a default that reads an earlier
# parameter (folded with the call's value of it, or its text when that value
# is an outer local's), a fold past the depth budget, a value that repeats its
# text, and a default of another module that reads that module's constant.
cat > "$OUT/proj/src/dvdep.dawn" <<'EOF'
const BASE: Int = 3
pub fn gap(n: Int, w: Int = 2 * BASE) -> Int = n + w
EOF

cat > "$OUT/proj/src/dvalues.dawn" <<'EOF'
use dvdep as dv

const GAP: Int = 4
fn twice(n: Int) -> Int = n * 2
fn spin(n: Int) -> Int = if n == 0 { 0 } else { spin(n - 1) + 1 }
fn sep(s: String, gap: Int = GAP, wide: Int = twice(GAP) + 1, tag: String = "<${GAP}>") -> String = s
fn span(lo: Int = 1, hi: Int = lo + 9) -> Int = hi - lo
fn slow(n: Int, k: Int = spin(5000)) -> Int = n + k
fn listed(n: Int, xs: List[Int] = [1, 2, 3]) -> Int = n

pub fn run(s: String) -> Int = {
  let a = sep(s)
  let b = sep(s, wide = 2)
  let c = span()
  let d = span(lo = 5)
  let e = span(lo = len(s))
  let f = slow(1)
  let g = listed(1)
  let h = dv.gap(s |> len)
  len(a ++ b) + c + d + e + f + g + h
}
EOF

cat > "$OUT/proj/src/app.dawn" <<'EOF'
use std/str
use std/list
use util as u
use util.{Shape, Circle, Rect, area, helper, LIMIT, Point}

trait Greet[T] {
  fn hi(x: T) -> String
}

impl Greet[Point] {
  fn hi(x: Point) -> String = "p"
}

## Exercises every resolution class the hovers below probe.
fn compute(n: Int) -> Int = {
  fn double(k: Int) -> Int = k * 2
  let s = Circle(1.5)
  let a = area(s)
  let p = Point { x = n, y = helper(n) }
  let t = str.trim("  hi  ")
  let xs = [1, 2, 3]
  let total = fold(xs, 0, (acc, x) => acc + x)
  let mapped = list.map(xs, y => y + 1)
  let op = u.Op((lhs, rhs) => lhs + rhs)
  # a comment line
  let msg = "sum ${total} of ${p.x}"
  match s {
    Circle(r) -> p.x + to_int(r) + double(n)
    Rect(w, h) -> to_int(w * h)
  }
}

pub fn destructured(ps: (Int, Int)) -> Int = {
  let (lo, hi) = ps
  let mid = lo + hi
  match ps {
    (a, b) -> a + b + mid
  }
}

fn main() -> Unit !io = {
  println(to_string(compute(LIMIT)))
}

test "adds" {
  assert compute(1) > 0
}
EOF

# Handler arms (docs/lsp-hover-design.md §H1): the operation name an arm
# answers hovers as the operation and goes to its declaration, for an effect
# of the project and for a std effect under a renamed import, whose
# declaration is in std's own file.
cat > "$OUT/proj/src/arms.dawn" <<'EOF'
use std/io.{Console as Out}

pub effect Ask {
  fn ask(n: Int) -> Int
}

fn twice(n: Int) -> Int !Ask = ask(n) + ask(n)

pub fn quiet() -> Int = {
  with handle Ask { ask(n) => n + 1 }
  with handle Out {
    console_print(s) => ()
    console_println(s) => ()
    console_eprint(s) => ()
    console_eprintln(s) => ()
  }
  twice(2)
}
EOF

cat > "$OUT/proj/src/messy.dawn" <<'EOF'
fn   messy( a : Int )  ->  Int =  a  +  1
EOF

run_session() { # server-cmd... > transcript
  python3 - "$OUT" "$@" <<'PYEOF'
import json, subprocess, sys

out_dir = sys.argv[1]
server = sys.argv[2:]

app_path = f"{out_dir}/proj/src/app.dawn"
messy_path = f"{out_dir}/proj/src/messy.dawn"
app_uri = "file://" + app_path
messy_uri = "file://" + messy_path
app_text = open(app_path).read()
messy_text = open(messy_path).read()

def pos(text, needle, occ=1, delta=0):
    i = -1
    for _ in range(occ):
        i = text.index(needle, i + 1)
    i += delta
    line = text.count("\n", 0, i)
    col = i - (text.rfind("\n", 0, i) + 1)
    return {"line": line, "character": col}

msgs = []
_id = [0]
def req(method, params):
    _id[0] += 1
    msgs.append({"jsonrpc": "2.0", "id": _id[0], "method": method, "params": params})
def note(method, params):
    msgs.append({"jsonrpc": "2.0", "method": method, "params": params})
def tdoc(uri):
    return {"textDocument": {"uri": uri}}
def at(uri, text, needle, occ=1, delta=0):
    return {"textDocument": {"uri": uri}, "position": pos(text, needle, occ, delta)}

req("initialize", {"processId": None, "rootUri": None, "capabilities": {},
    "initializationOptions": {"inlayHints": {"parameterNames": True}}})
note("initialized", {})
note("textDocument/didOpen", {"textDocument": {
    "uri": app_uri, "languageId": "dawn", "version": 1, "text": app_text}})

# hover: decls, params, locals, calls across every resolution class. `compute`
# and util's `helper` carry `##` docs, which hover puts under the fence
# (docs/lsp-hover-design.md §A3), as do the std functions called here.
for needle, occ, delta in [
    ("compute", 1, 1),      # own fn decl name
    ("n: Int) -> Int = {", 1, 0),   # parameter
    ("Circle(1.5)", 1, 1),  # ctor call (imported)
    ("area(s)", 1, 1),      # cross-module call
    ("helper(n)", 1, 1),    # cross-module call in ctor arg
    ("trim", 1, 1),         # std module-qualified call
    ("fold(xs", 1, 1),      # prelude call
    ("to_int(r)", 1, 1),    # builtin call
    ("LIMIT))", 1, 1),      # imported const use
    ("p.x + to_int", 1, 2), # field access
    ("area(s)", 1, 6),      # local var use
    ("Shape", 1, 1),        # selective import name (use line)
    ("use util", 1, 5),     # module path on use line
    ("use std/list", 1, 6), # a std module path: its module doc (§D7)
    ("total} of", 1, 1),    # interpolated var
    ("acc + x", 1, 1),      # lambda param use
    ("Circle(r) -> p.x", 1, 8),  # match binder
    ("Greet[T]", 1, 1),     # trait decl name
    ("hi(x: Point)", 1, 0), # impl method name
    ("double(n)", 1, 1),    # local fn call
    ("Point { x =", 1, 1),   # record ctor
    ("y => y + 1", 1, 0),   # lambda param inside a module-qualified call
    ("u.Op", 1, 2),         # qualified constructor name
    ("(lhs, rhs) =>", 1, 1), # lambda param inside a qualified construction
]:
    req("textDocument/hover", at(app_uri, app_text, needle, occ, delta))

# definition: same-file, cross-file, std-quirk, builtin (empty)
for needle, occ, delta in [
    ("compute(LIMIT)", 1, 1),
    ("helper(n)", 1, 1),
    ("Circle(1.5)", 1, 1),
    ("LIMIT))", 1, 1),
    ("area(s)", 1, 6),
    ("trim", 1, 1),
    ("fold(xs", 1, 1),
    ("to_int(r)", 1, 1),
    ("use util", 1, 5),
]:
    req("textDocument/definition", at(app_uri, app_text, needle, occ, delta))

# completion: code, effect row, dot, comment, string, interpolation, fresh
# name, use line, mid-word
req("textDocument/completion", at(app_uri, app_text, "acc + x", 1, 7))
req("textDocument/completion", at(app_uri, app_text, "!io", 1, 1))
req("textDocument/completion", at(app_uri, app_text, "str.trim", 1, 4))
req("textDocument/completion", at(app_uri, app_text, "a comment line", 1, 3))
req("textDocument/completion", at(app_uri, app_text, "  hi  ", 1, 2))
req("textDocument/completion", at(app_uri, app_text, "total} of", 1, 3))
req("textDocument/completion", at(app_uri, app_text, "fn main", 1, 3))
req("textDocument/completion", at(app_uri, app_text, "use util.{Shape", 1, 4))
req("textDocument/completion", at(app_uri, app_text, "compute(LIMIT)", 1, 4))
# the two positions where a binding arrives by pattern rather than by name:
# after a destructuring let, and inside a match arm
req("textDocument/completion", at(app_uri, app_text, "lo + hi", 1, 0))
req("textDocument/completion", at(app_uri, app_text, "a + b + mid", 1, 0))
# resolve: the doc of a completion item, fetched apart from the list
# (docs/lsp-hover-design.md §D7); util's `helper` has a two-line `##`
req("completionItem/resolve", {"label": "helper", "kind": 3, "data": {"uri": app_uri}})

# auto-import (docs/lsp-auto-import-design.md): std names a buffer has not
# imported, bare and after `alias.`, each with the `use` line it needs; an
# empty word gets a list marked incomplete; a qualified item resolves to std's doc
auto_text = "# Head.\n\npub fn main() -> Unit !io = {\n  let a = tri\n  let b = list.\n  let c = 1\n}\n"
auto_uri = "untitled:Untitled-auto"
note("textDocument/didOpen", {"textDocument": {
    "uri": auto_uri, "languageId": "dawn", "version": 1, "text": auto_text}})
req("textDocument/completion", at(auto_uri, auto_text, "tri\n", 1, 3))
req("textDocument/completion", at(auto_uri, auto_text, "list.\n", 1, 5))
req("textDocument/completion", at(auto_uri, auto_text, "1\n}", 1, 0))
req("completionItem/resolve", {"label": "str.trim", "kind": 3,
    "data": {"uri": auto_uri, "module": "std/str"}})
note("textDocument/didClose", tdoc(auto_uri))

# dot completion over std (lspdot.dawn): after `value.` the functions in scope,
# then those of std modules the buffer has not imported, each with the
# selective `use` that brings it in
dot_text = "# Head.\n\npub fn shout(s: String) -> String = s\n\npub fn main(s: String) -> Unit !io = {\n  s.\n  println(s)\n}\n"
dot_uri = "untitled:Untitled-dot"
note("textDocument/didOpen", {"textDocument": {
    "uri": dot_uri, "languageId": "dawn", "version": 1, "text": dot_text}})
req("textDocument/completion", at(dot_uri, dot_text, "s.\n", 1, 2))
note("textDocument/didClose", tdoc(dot_uri))

req("textDocument/documentSymbol", tdoc(app_uri))

# didChange: introduce a type error, diagnostics update
bad_text = app_text.replace('let t = str.trim("  hi  ")', 'let t: Int = str.trim("  hi  ")')
note("textDocument/didChange", {"textDocument": {"uri": app_uri, "version": 2},
    "contentChanges": [{"text": bad_text}]})
req("textDocument/hover", at(app_uri, bad_text, "area(s)", 1, 1))

# a standalone buffer (no file behind the uri): the analyze(text) path
solo_text = "fn twice(v: Int) -> Int = v + v\n\nfn go() -> Int = twice(21)\n"
solo_uri = "untitled:Untitled-1"
note("textDocument/didOpen", {"textDocument": {
    "uri": solo_uri, "languageId": "dawn", "version": 1, "text": solo_text}})
req("textDocument/hover", at(solo_uri, solo_text, "twice(21)", 1, 1))
req("textDocument/definition", at(solo_uri, solo_text, "twice(21)", 1, 1))

# signature help, and hover over a callee with defaults
calls_path = f"{out_dir}/proj/src/calls.dawn"
calls_uri = "file://" + calls_path
calls_text = open(calls_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": calls_uri, "languageId": "dawn", "version": 1, "text": calls_text}})
req("textDocument/hover", at(calls_uri, calls_text, 'pad_to("x"', 1, 1))
for needle, occ, delta in [
    ('pad_to("x", 4)', 1, 7),   # first argument
    ('pad_to("x", 4)', 1, 12),  # second, by position
    ('fill = "-"', 1, 6),        # named, after a module alias
    ("pad_to(2)", 1, 7),        # the right side of |>
    ("calls()", 1, 6),          # a declaration's own list: no help
]:
    req("textDocument/signatureHelp", at(calls_uri, calls_text, needle, occ, delta))
open_text = calls_text.replace('let a = pad_to("x", 4)', 'let a = pad_to("x", ')
note("textDocument/didChange", {"textDocument": {"uri": calls_uri, "version": 2},
    "contentChanges": [{"text": open_text}]})
req("textDocument/signatureHelp", at(calls_uri, open_text, 'pad_to("x", ', 1, 12))
note("textDocument/didClose", tdoc(calls_uri))

# constant and comptime values on hover
consts_path = f"{out_dir}/proj/src/consts.dawn"
consts_uri = "file://" + consts_path
consts_text = open(consts_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": consts_uri, "languageId": "dawn", "version": 1, "text": consts_text}})
for needle, occ, delta in [
    ("MASK: Int", 1, 1),        # declaration, value from a comptime block
    ("comptime { 1", 1, 2),     # the comptime keyword
    ("SQUARES", 1, 1),          # a table cut at the line's end
    ("GREETING", 1, 1),         # a string, escaped
    ("SEED", 1, 1),             # comptime refused: not evaluated, and why
    ("LIMIT}", 1, 1),           # selective import of another module's const
    ("LIMIT + u", 1, 1),        # that const, used
    ("u.LIMIT", 1, 3),          # the same const through a module alias
    ("BASE", 1, 1),             # a std const
]:
    req("textDocument/hover", at(consts_uri, consts_text, needle, occ, delta))
broken_text = consts_text.replace("pub fn root() -> String = memfs.BASE",
    "pub fn root() -> Int = memfs.BASE")
note("textDocument/didChange", {"textDocument": {"uri": consts_uri, "version": 2},
    "contentChanges": [{"text": broken_text}]})
req("textDocument/hover", at(consts_uri, broken_text, "MASK: Int", 1, 1))
note("textDocument/didClose", tdoc(consts_uri))

# literals: a value line under the type, and a constant's name still
# answering with the constant
lits_path = f"{out_dir}/proj/src/literals.dawn"
lits_uri = "file://" + lits_path
lits_text = open(lits_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": lits_uri, "languageId": "dawn", "version": 1, "text": lits_text}})
for needle, occ, delta in [
    ("MASK: Int", 1, 1),        # the constant's name: the constant
    ("0xFF", 1, 1),             # its literal: the literal, spelling echoed
    ("255,", 1, 1),             # decimal, with its hexadecimal
    ("0b1010", 1, 1),           # binary, spelling echoed
    ("1_000_000", 1, 1),        # underscores are not value
    ("'é'", 1, 1),              # a Char: code point and UTF-8
    ("'\\n'", 1, 1),           # an escape
    ("'\\u{1F600}'", 1, 3),    # a \u{...} escape past the BMP
    ("1.5", 1, 1),              # exactly a double
    ("1.1", 1, 1),              # not exactly a double
    ('"héllo', 1, 2),           # a string: code points and UTF-8 bytes
    ('"n = ', 1, 1),            # interpolated: an expression, folded (§C5)
]:
    req("textDocument/hover", at(lits_uri, lits_text, needle, occ, delta))
note("textDocument/didClose", tdoc(lits_uri))

# ranges in a for head
rng_path = f"{out_dir}/proj/src/ranges.dawn"
rng_uri = "file://" + rng_path
rng_text = open(rng_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": rng_uri, "languageId": "dawn", "version": 1, "text": rng_text}})
for needle, occ, delta in [
    ("1..7", 1, 1),             # the `..`: the range, with its count
    ("1..7", 1, 2),
    ("1..7", 1, 0),             # a bound: an Int, as before
    ("1..7", 1, 3),
    ("0..len(xs)", 1, 1),       # a non-constant bound: no count
    ("0..len(xs)", 1, 4),       # inside the call: the call keeps its answer
    ("9..3", 1, 1),             # start past the end: no iterations
    ("2..N", 1, 1),             # a constant bound: counted
    ("2..N", 1, 3),             # the constant keeps its own answer
    ("4..5", 1, 1),             # one iteration
    ("-3..3", 1, 2),            # a signed bound
    ("2..6", 1, 1),             # inside a staged for's body
    ("span(4) {", 1, 1),        # a staged head is no range
]:
    req("textDocument/hover", at(rng_uri, rng_text, needle, occ, delta))
note("textDocument/didClose", tdoc(rng_uri))

# a std opaque type: hover, then definition into std's file
stdt_path = f"{out_dir}/proj/src/stdtype.dawn"
stdt_uri = "file://" + stdt_path
stdt_text = open(stdt_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": stdt_uri, "languageId": "dawn", "version": 1, "text": stdt_text}})
req("textDocument/hover", at(stdt_uri, stdt_text, "c: Cursor", 1, 3))
req("textDocument/definition", at(stdt_uri, stdt_text, "c: Cursor", 1, 3))
note("textDocument/didClose", tdoc(stdt_uri))

# operators and typed literals
opt_path = f"{out_dir}/proj/src/optypes.dawn"
opt_uri = "file://" + opt_path
opt_text = open(opt_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": opt_uri, "languageId": "dawn", "version": 1, "text": opt_text}})
for needle, occ, delta in [
    ("p + q", 1, 2),            # an impl of the module's own type
    ("x + y", 1, 2),            # an impl in std
    ("-x", 1, 0),               # a unary operator over a library type
    ("a + 1 < b", 1, 2),        # a primitive
    ("a + 1 < b", 1, 6),        # a comparison
    ("a + b", 1, 2),            # under a bound: the bound is the target
    ("a < b", 1, 2),            # a comparison under a bound
    ("6 * 7", 1, 2),            # folded, the value on the type line
    ("= 7", 1, 2),              # an integer taken at Float
    ("0.1", 1, 1),              # a Float literal at F32, rounded
    ("-0.0", 1, 0),             # a negated literal is one literal
    ("-0.0", 1, 1),
    ("200", 1, 1),              # an integer, unchanged
    ("-1.5", 1, 2),
    ("1.0 / 2", 1, 6),          # an integer taken at Float by the mixed rule
    ("-0xFF", 1, 3),
]:
    req("textDocument/hover", at(opt_uri, opt_text, needle, occ, delta))
    req("textDocument/definition", at(opt_uri, opt_text, needle, occ, delta))
note("textDocument/didClose", tdoc(opt_uri))

# folded values on hover
evals_path = f"{out_dir}/proj/src/evals.dawn"
evals_uri = "file://" + evals_path
evals_text = open(evals_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": evals_uri, "languageId": "dawn", "version": 1, "text": evals_text}})
for needle, occ, delta in [
    ("fib(15) + 1", 1, 7),      # a call of the module's own function
    ('"n=', 1, 0),              # interpolation reading a constant
    ("map([1, 2, 3]", 1, 3),    # effect-polymorphic callee, pure lambda
    ("k + 1", 1, 1),            # an outer local: the type alone
    ("noisy(1) + 2", 1, 8),     # a callee declared !io: the type alone
    ("spin(60000) + 3", 1, 11), # past the fuel: the type alone
    ("down(1600) + 4", 1, 10),  # past the depth: the type alone
    ("down(1400) + 5", 1, 10),  # under the depth: folded
    ("[1, 2, 3]\n", 1, 0),      # only repeats its source: the type alone
    ("if 1 > 2", 1, 0),         # Unit: the type alone
    ("if 1 > 3", 1, 0),         # may return out of itself: the type alone
]:
    req("textDocument/hover", at(evals_uri, evals_text, needle, occ, delta))
note("textDocument/didClose", tdoc(evals_uri))

# inlay hints: the whole file, then two lines of it
inlays_path = f"{out_dir}/proj/src/inlays.dawn"
inlays_uri = "file://" + inlays_path
inlays_text = open(inlays_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": inlays_uri, "languageId": "dawn", "version": 1, "text": inlays_text}})
req("textDocument/inlayHint", {"textDocument": {"uri": inlays_uri}, "range": {
    "start": {"line": 0, "character": 0},
    "end": {"line": inlays_text.count("\n") + 1, "character": 0}}})
xs_line = pos(inlays_text, "let xs")["line"]
req("textDocument/inlayHint", {"textDocument": {"uri": inlays_uri}, "range": {
    "start": {"line": xs_line, "character": 0},
    "end": {"line": xs_line + 1, "character": 0}}})
# semantic tokens over the same file: all of it, then the same two lines
req("textDocument/semanticTokens/full", {"textDocument": {"uri": inlays_uri}})
req("textDocument/semanticTokens/range", {"textDocument": {"uri": inlays_uri}, "range": {
    "start": {"line": xs_line, "character": 0},
    "end": {"line": xs_line + 1, "character": 0}}})
# references and highlights in the same file: a let used across two lines,
# and a pattern-bound local
req("textDocument/references", {**at(inlays_uri, inlays_text, "let width", 1, 4),
    "context": {"includeDeclaration": True}})
req("textDocument/documentHighlight", at(inlays_uri, inlays_text, "(n, tag)", 1, 1))
# references across files: util's `pad_to` from its call here, which finds
# its import, the call and its declaration in util.dawn, a file not open
req("textDocument/references", {**at(inlays_uri, inlays_text, "pad_to(tag", 1, 0),
    "context": {"includeDeclaration": True}})
# rename (docs/lsp-references-design.md §R3): the same `pad_to`, prepared and
# then renamed in both files
req("textDocument/prepareRename", at(inlays_uri, inlays_text, "pad_to(tag", 1, 0))
req("textDocument/rename", {**at(inlays_uri, inlays_text, "pad_to(tag", 1, 0), "newName": "pad_out"})
note("textDocument/didClose", tdoc(inlays_uri))

# handler arms: hover and definition on each arm's operation name, the call
# site's hover beside them, and the references of the arm's operation
arms_path = f"{out_dir}/proj/src/arms.dawn"
arms_uri = "file://" + arms_path
arms_text = open(arms_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": arms_uri, "languageId": "dawn", "version": 1, "text": arms_text}})
for needle, occ, delta in [
    ("ask(n) =>", 1, 1),             # an arm of the project's effect
    ("ask(n) + ask", 1, 1),          # the call site of the same operation
    ("console_println(s) =>", 1, 3), # an arm of a std effect, renamed
]:
    req("textDocument/hover", at(arms_uri, arms_text, needle, occ, delta))
    req("textDocument/definition", at(arms_uri, arms_text, needle, occ, delta))
req("textDocument/references", {**at(arms_uri, arms_text, "ask(n) =>", 1, 1),
    "context": {"includeDeclaration": True}})
note("textDocument/didClose", tdoc(arms_uri))

# left-out defaults: the whole file, with the session's default options
defaults_path = f"{out_dir}/proj/src/defaults.dawn"
defaults_uri = "file://" + defaults_path
defaults_text = open(defaults_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": defaults_uri, "languageId": "dawn", "version": 1, "text": defaults_text}})
req("textDocument/inlayHint", {"textDocument": {"uri": defaults_uri}, "range": {
    "start": {"line": 0, "character": 0},
    "end": {"line": defaults_text.count("\n") + 1, "character": 0}}})
note("textDocument/didClose", tdoc(defaults_uri))

# left-out defaults with values, folded under hover's budget
dvalues_path = f"{out_dir}/proj/src/dvalues.dawn"
dvalues_uri = "file://" + dvalues_path
dvalues_text = open(dvalues_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": dvalues_uri, "languageId": "dawn", "version": 1, "text": dvalues_text}})
req("textDocument/inlayHint", {"textDocument": {"uri": dvalues_uri}, "range": {
    "start": {"line": 0, "character": 0},
    "end": {"line": dvalues_text.count("\n") + 1, "character": 0}}})
note("textDocument/didClose", tdoc(dvalues_uri))

# formatting: a lexable but unformatted file
note("textDocument/didOpen", {"textDocument": {
    "uri": messy_uri, "languageId": "dawn", "version": 1, "text": messy_text}})
req("textDocument/formatting", {"textDocument": {"uri": messy_uri},
    "options": {"tabSize": 2, "insertSpaces": True}})
note("textDocument/didClose", tdoc(messy_uri))

selective_path = f"{out_dir}/proj/src/selective.dawn"
selective_uri = "file://" + selective_path
selective_text = open(selective_path).read()
note("textDocument/didOpen", {"textDocument": {
    "uri": selective_uri, "languageId": "dawn", "version": 1, "text": selective_text}})
for needle, delta in [("Only as O", 0), ("Only as O", 8),
                      ("Label as Text", 0), ("Label as Text", 9),
                      ("DUAL as D", 0), ("DUAL as D", 8), ("D + CAP", 0)]:
    for method in ["hover", "definition", "references"]:
        params = at(selective_uri, selective_text, needle, delta=delta)
        if method == "references":
            params["context"] = {"includeDeclaration": True}
        req("textDocument/" + method, params)
req("textDocument/semanticTokens/full", tdoc(selective_uri))
note("textDocument/didClose", tdoc(selective_uri))

req("shutdown", None)
note("exit", {})

payload = b""
for m in msgs:
    body = json.dumps(m).encode()
    payload += b"Content-Length: %d\r\n\r\n%s" % (len(body), body)

proc = subprocess.run(server, input=payload, stdout=subprocess.PIPE,
                      stderr=subprocess.DEVNULL, timeout=300)
data = proc.stdout
frames = []
i = 0
while True:
    j = data.find(b"\r\n\r\n", i)
    if j < 0:
        break
    headers = data[i:j].decode("utf-8", "replace")
    clen = None
    for line in headers.split("\r\n"):
        if line.lower().startswith("content-length:"):
            clen = int(line.split(":", 1)[1].strip())
    body = data[j + 4:j + 4 + clen]
    frames.append(json.loads(body.decode()))
    i = j + 4 + clen

# Completion arrays (and a CompletionList's items): the Kotlin tables are HashMaps, so item order inside one
# rank is JVM hash-bucket order — semantically void (clients sort by
# sortText). Normalize by (sortText, label); everything else keeps its order.
# An inlay hint has a label too, but its order is the server's (by position)
# and is compared as is.
# serverInfo.version is the build's own VERSION, which the oracle (N-1) never
# shares with the subject; whether the field is there and what it is called
# is still compared.
for f in frames:
    r = f.get("result")
    if isinstance(r, dict) and isinstance(r.get("serverInfo"), dict) \
            and isinstance(r["serverInfo"].get("version"), str):
        r["serverInfo"]["version"] = "<version>"
    if isinstance(r, list) and r and all(isinstance(x, dict) and "label" in x and "position" not in x
                                         for x in r):
        f["result"] = sorted(r, key=lambda x: (x.get("sortText", ""), x["label"]))
    # the same list in the CompletionList shape (`isIncomplete` needs it)
    if isinstance(r, dict) and isinstance(r.get("items"), list) and \
            all(isinstance(x, dict) and "label" in x for x in r["items"]):
        r["items"] = sorted(r["items"], key=lambda x: (x.get("sortText", ""), x["label"]))
    print(json.dumps(f, sort_keys=True, ensure_ascii=False))
PYEOF
}

# Run the reference session, the subject session, and the ranges.dawn check
# in parallel when >= 2 cores are available; all three only read $OUT/proj.
if [ "$JOBS" -ge 2 ]; then
  (
    rc=0
    DAWN_STD="${DAWN_STD:-$ROOT/std}" "$SELF_RUN" check "$OUT/proj/src/ranges.dawn" > "$OUT/ranges-check.out" 2>&1 || rc=$?
    printf '%s\n' "$rc" > "$OUT/ranges-check.status"
  ) &
  chk_pid=$!
  (
    rc=0
    run_session "$REF" lsp > "$OUT/kotlin.txt" || rc=$?
    printf '%s\n' "$rc" > "$OUT/ref.status"
  ) &
  ref_pid=$!
  (
    rc=0
    DAWN_STD="${DAWN_STD:-$ROOT/std}" run_session "$SELF_RUN" lsp > "$OUT/self.txt" || rc=$?
    printf '%s\n' "$rc" > "$OUT/self.status"
  ) &
  self_pid=$!
  wait "$chk_pid" || true
  wait "$ref_pid" || true
  wait "$self_pid" || true
  cat "$OUT/ranges-check.out"
  [ "$(cat "$OUT/ranges-check.status")" = 0 ] || exit "$(cat "$OUT/ranges-check.status")"
  [ "$(cat "$OUT/ref.status")" = 0 ] || exit "$(cat "$OUT/ref.status")"
  [ "$(cat "$OUT/self.status")" = 0 ] || exit "$(cat "$OUT/self.status")"
else
  DAWN_STD="${DAWN_STD:-$ROOT/std}" "$SELF_RUN" check "$OUT/proj/src/ranges.dawn"
  run_session "$REF" lsp > "$OUT/kotlin.txt"
  # The subject on the checkout's std. ./bin/dawn exports exactly this itself;
  # a subject without a launcher (DAWN_SELF=dawnc) never reads the cwd's `std`
  # (#291), so it is told here, unless the caller already chose one.
  DAWN_STD="${DAWN_STD:-$ROOT/std}" run_session "$SELF_RUN" lsp > "$OUT/self.txt"
fi

# Definition answers can point into a server's own std tree, and the two
# servers run from different roots (the reference from its seed_root, the
# subject from the repo). The root prefix is transport detail the same way
# key order is; the file under std/ and the range are not, so only the
# prefix collapses.
#
# Since v0.82.0 the reference leg resolves links (#314, canon_identity /
# Fs.real_path), so it names the seed std by the real directory behind the
# seed_root's std symlink, not by the link. Both spellings must normalize, so
# the resolved seed std directory collapses to the same prefix.
SEED_STD_REAL=$(realpath "$(seed_std_dir)")
for f in "$OUT/kotlin.txt" "$OUT/self.txt"; do
  sed -i -e "s|file://$OUT/seed-root/std/|file://<root>/std/|g" \
         -e "s|file://$SEED_STD_REAL/|file://<root>/std/|g" \
         -e "s|file://$ROOT/std/|file://<root>/std/|g" "$f"
done

. scripts/emitchange.sh
emitchange_load
if diff "$OUT/kotlin.txt" "$OUT/self.txt" > "$OUT/diff.txt" 2>&1; then
  emit_gate "lsp" 0
else
  emit_gate "lsp" 1 "$(grep -c '^[<>]' "$OUT/diff.txt") lines" \
    || { head -${DIFF_HEAD:-30} "$OUT/diff.txt"; exit 1; }
fi
n=$(wc -l < "$OUT/kotlin.txt")
echo "OK: $SELF agrees with the previous release over $n lsp messages"
