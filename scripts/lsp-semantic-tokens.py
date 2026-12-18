#!/usr/bin/env python3
"""Which kind `textDocument/semanticTokens` gives each name, asserted token by token.

The language server classifies every name its definition walk resolves
(selfhost/src/lsp/lsptok.dawn, docs/lsp-references-design.md §T1): a type, a
record, a constructor, a trait, an effect and its operations, a constant, a
parameter, a mutable local, a module alias. selfhost-lsp-diff.sh compares
against the previous release, which answered neither request, so it can say
that the reply changed and never whether it is right. This script says it.

Two programs, one per session, the ones scripts/lsp-resolution-coverage.py
probes (a single file, and a two-module project), a third with names in
other scripts (`中文`, `café`), plus a line whose string
holds characters outside the BMP ahead of names, so a column counted in code
points or bytes instead of UTF-16 units decodes to the wrong text. For each:
the full reply decoded to (text, type, modifiers) must equal the expected
sequence, and a range inside one declaration must answer exactly the tokens
starting in it. Where each token is, is held as well: decoded to an absolute
line and UTF-16 column, every token must cover one whole name, no two may
overlap, each must be the first occurrence of its text after the token
before it (so a token moved onto an earlier name, leaving a later one bare,
is red), and a range's tokens must start inside the range. The legend must be the one initialize declared, and a document
the server has no analysis for must answer with no tokens.

Then the project's main is edited so it no longer parses (#788): semantic
tokens, hover, definition, highlight, references and completion must each
answer with a result, and the server must still answer afterwards. Its
recovered `use helper.{..., Shape, ...}` names an id its own unchecked
context never received, and every one of those requests used to panic on it.
Since 2026-10-19 a module that fails to parse has its headers checked
(docs/lsp-module-memo-design.md §十三), so its context does receive the id
and these requests answer with or without the server's own graft; that graft
(`with_import_tables`) is now owned by a selfhost test that builds an
unchecked context directly, which the mutant below must turn red.

Usage:
  scripts/lsp-semantic-tokens.py [--dawnc PATH | --server CMD...]
                                                     positive run (default ./bin/dawn lsp)
  scripts/lsp-semantic-tokens.py --dump [--dawnc PATH]
                                                     print the decoded tokens and exit
  scripts/lsp-semantic-tokens.py --mutants [--dawnc PATH]
                                                     positive run, then compile each mutant
                                                     from a private selfhost copy and require
                                                     its owning case red

A mutant is accepted as red only when its owning assertion is among the
failures; a build failure is not a negative control and fails the run. An
owner spelled `test:<module> :: <name>` is a selfhost test instead, run with
`dawn test` in the mutant's tree, which must report that test as failed.
"""
import concurrent.futures
import json
import os

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
import shutil
import signal
import subprocess
import sys
import tempfile
import threading

_SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)
from native_driver_contract import verify_native_dawnc

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

SINGLE = """use std/str

effect Env {
  fn lookup(name: String) -> Int
}

type Expr =
  | Num(v: Int)
  | Var(name: String)
  | Add(l: Expr, r: Expr)

type Point = { x: Int, y: Int, label: String }

alias Name = String

trait Shown[T] {
  fn show_it(x: T) -> String
}

impl Shown[Int] {
  fn show_it(x: Int) -> String = "int"
}

const LIMIT: Int = 1024

fn eval(e: Expr) -> Int !Env =
  match e {
    Num(v) -> v
    Var(name) -> lookup(name)
    Add(l, r) -> eval(l) + eval(r)
  }

fn labelled[T: Shown](x: T, fallback: Name) -> String = show_it(x) ++ fallback

fn shift(p: Point, dx: Int, dy: Int = 0) -> Point = Point { ..p, x = p.x + dx, y = p.y + dy }

fn norm(p: Point) -> Int = {
  var acc = 0
  acc = acc + p.x * p.x + p.y * p.y
  if acc > LIMIT { LIMIT } else { acc }
}

fn run() -> Int = {
  let e = Add(Var("x"), Num(v = 3))
  with handle Env { lookup(n) => len(str.trim(n)) }
  fn local_eval() -> Int !Env = lookup("z")
  let first = eval(e) + local_eval() + [1].map(k => k + 1).len()
  let wide = "\U0001F388\U0001F388" ++ str.repeat(SEP, 2)
  let p = shift(Point { x = first, y = 2, label = wide }, 3, dy = 5)
  norm(p) + len(str.trim(labelled(7, "n")))
}

const SEP: String = "n"

pub fn main() -> Unit !io = {
  println("${run()}")
}
"""

HELPER = """## Doubles.
pub fn double(x: Int) -> Int = x * 2

pub type Shape = Circle(r: Int) | Square(side: Int)

pub const LIMIT: Int = 7

pub effect Ask {
  fn ask() -> Int
}
"""

MAIN = """use std/io
use helper
use helper.{double as twice, Shape, Circle}

fn apply(f: fn(Int) -> Int, x: Int) -> Int = f(x)

fn area(s: Shape) -> Int =
  match s {
    Circle(r) -> r * r
    helper.Square(side) -> side * side
  }

fn area2(s: helper.Shape) -> Int = area(s)

fn asked() -> Int !helper.Ask = helper.ask()

pub fn main() -> Unit !io = {
  let a = helper.double(3)
  let b = apply(helper.double, 4)
  let c = 5 |> helper.double
  let d = 6 |> twice
  let g = area2(Circle(2)) + area(helper.Square(3)) + helper.LIMIT
  with handle helper.Ask { ask() => 1 }
  io.println(show(a + b + c + d + g + asked()))
}
"""

# Import entries have a display identity even when they also import a value.
# Keep plain constants and value uses beside them to catch blanket retyping.
ALIAS_HELPER = """pub opaque type Only = Float
pub alias Label = String
pub opaque type DUAL = Float
pub const DUAL: Int = 7
pub type CHOICE = Chosen
pub const LIMIT: Int = 9
pub opaque type Bare = Float
"""

ALIASES = """use helper.{Only as O, Label as Text, DUAL as D, CHOICE as C, LIMIT as CAP, Bare}
fn identity(x: O, text: Text, bare: Bare) -> O = x
fn dual(x: D) -> D = x
fn choice(x: C) -> C = x
fn value() -> Int = D + CAP
"""

ALIAS_TOKENS = [
    ('helper', 'namespace', ''),
    ('Only', 'type', ''), ('O', 'type', ''),
    ('Label', 'type', ''), ('Text', 'type', ''),
    ('DUAL', 'type', ''), ('D', 'type', ''),
    ('CHOICE', 'enum', ''), ('C', 'enum', ''),
    ('LIMIT', 'variable', 'readonly'), ('CAP', 'variable', 'readonly'),
    ('Bare', 'type', ''),
    ('identity', 'function', 'declaration'),
    ('x', 'parameter', 'declaration'), ('O', 'type', ''),
    ('text', 'parameter', 'declaration'), ('Text', 'type', ''),
    ('bare', 'parameter', 'declaration'), ('Bare', 'type', ''),
    ('O', 'type', ''), ('x', 'parameter', ''),
    ('dual', 'function', 'declaration'),
    ('x', 'parameter', 'declaration'), ('D', 'type', ''),
    ('D', 'type', ''), ('x', 'parameter', ''),
    ('choice', 'function', 'declaration'),
    ('x', 'parameter', 'declaration'), ('C', 'enum', ''),
    ('C', 'enum', ''), ('x', 'parameter', ''),
    ('value', 'function', 'declaration'),
    ('D', 'variable', 'readonly'),
    ('CAP', 'variable', 'readonly'),
]

NARROW = """use std/narrow.{BF16 as B, F32}
fn identity(x: B) -> B = x
fn witness() -> Unit = {
  let b = B
  let f = F32
  ()
}
"""

NARROW_TOKENS = [
    ('std', 'namespace', 'defaultLibrary'),
    ('narrow', 'namespace', 'defaultLibrary'),
    ('BF16', 'type', 'defaultLibrary'), ('B', 'type', 'defaultLibrary'),
    ('F32', 'type', 'defaultLibrary'),
    ('identity', 'function', 'declaration'),
    ('x', 'parameter', 'declaration'), ('B', 'type', 'defaultLibrary'),
    ('B', 'type', 'defaultLibrary'), ('x', 'parameter', ''),
    ('witness', 'function', 'declaration'),
    ('b', 'variable', 'declaration'), ('B', 'variable', 'readonly+defaultLibrary'),
    ('f', 'variable', 'declaration'), ('F32', 'variable', 'readonly+defaultLibrary'),
]

# The expected tokens, (text, type, modifiers) in document order; modifiers
# joined with "+". Filled from --dump and read name by name against
# docs/lsp-references-design.md §T1's table.
SINGLE_TOKENS = [
    ('std', 'namespace', 'defaultLibrary'),
    ('str', 'namespace', 'defaultLibrary'),
    ('Env', 'interface', 'declaration'),
    ('lookup', 'method', 'declaration'),
    ('Expr', 'enum', 'declaration'),
    ('Num', 'enumMember', 'declaration'),
    ('v', 'property', 'declaration'),
    ('Var', 'enumMember', 'declaration'),
    ('name', 'property', 'declaration'),
    ('Add', 'enumMember', 'declaration'),
    ('l', 'property', 'declaration'),
    ('Expr', 'enum', ''),
    ('r', 'property', 'declaration'),
    ('Expr', 'enum', ''),
    ('Point', 'struct', 'declaration'),
    ('x', 'property', 'declaration'),
    ('y', 'property', 'declaration'),
    ('label', 'property', 'declaration'),
    ('Name', 'type', 'declaration'),
    ('Shown', 'interface', 'declaration'),
    ('T', 'typeParameter', 'declaration'),
    ('show_it', 'method', 'declaration'),
    ('T', 'typeParameter', ''),
    ('Shown', 'interface', ''),
    ('show_it', 'method', 'declaration'),
    ('x', 'parameter', 'declaration'),
    ('LIMIT', 'variable', 'declaration+readonly'),
    ('eval', 'function', 'declaration'),
    ('e', 'parameter', 'declaration'),
    ('Expr', 'enum', ''),
    ('Env', 'interface', ''),
    ('e', 'parameter', ''),
    ('Num', 'enumMember', ''),
    ('v', 'variable', 'declaration'),
    ('v', 'variable', ''),
    ('Var', 'enumMember', ''),
    ('name', 'variable', 'declaration'),
    ('lookup', 'method', ''),
    ('Add', 'enumMember', ''),
    ('l', 'variable', 'declaration'),
    ('r', 'variable', 'declaration'),
    ('eval', 'function', ''),
    ('l', 'variable', ''),
    ('eval', 'function', ''),
    ('r', 'variable', ''),
    ('labelled', 'function', 'declaration'),
    ('T', 'typeParameter', 'declaration'),
    ('Shown', 'interface', ''),
    ('x', 'parameter', 'declaration'),
    ('T', 'typeParameter', ''),
    ('fallback', 'parameter', 'declaration'),
    ('Name', 'type', ''),
    ('show_it', 'method', ''),
    ('x', 'parameter', ''),
    ('fallback', 'parameter', ''),
    ('shift', 'function', 'declaration'),
    ('p', 'parameter', 'declaration'),
    ('Point', 'struct', ''),
    ('dx', 'parameter', 'declaration'),
    ('dy', 'parameter', 'declaration'),
    ('Point', 'struct', ''),
    ('Point', 'struct', ''),
    ('p', 'parameter', ''),
    ('x', 'property', ''),
    ('p', 'parameter', ''),
    ('x', 'property', ''),
    ('dx', 'parameter', ''),
    ('y', 'property', ''),
    ('p', 'parameter', ''),
    ('y', 'property', ''),
    ('dy', 'parameter', ''),
    ('norm', 'function', 'declaration'),
    ('p', 'parameter', 'declaration'),
    ('Point', 'struct', ''),
    ('acc', 'variable', 'declaration+mutable'),
    ('acc', 'variable', 'mutable'),
    ('acc', 'variable', 'mutable'),
    ('p', 'parameter', ''),
    ('x', 'property', ''),
    ('p', 'parameter', ''),
    ('x', 'property', ''),
    ('p', 'parameter', ''),
    ('y', 'property', ''),
    ('p', 'parameter', ''),
    ('y', 'property', ''),
    ('acc', 'variable', 'mutable'),
    ('LIMIT', 'variable', 'readonly'),
    ('LIMIT', 'variable', 'readonly'),
    ('acc', 'variable', 'mutable'),
    ('run', 'function', 'declaration'),
    ('e', 'variable', 'declaration'),
    ('Add', 'enumMember', ''),
    ('Var', 'enumMember', ''),
    ('Num', 'enumMember', ''),
    ('v', 'property', ''),
    ('Env', 'interface', ''),
    ('lookup', 'method', ''),
    ('n', 'parameter', 'declaration'),
    ('str', 'namespace', 'defaultLibrary'),
    ('trim', 'function', 'defaultLibrary'),
    ('n', 'parameter', ''),
    ('local_eval', 'function', 'declaration'),
    ('Env', 'interface', ''),
    ('lookup', 'method', ''),
    ('first', 'variable', 'declaration'),
    ('eval', 'function', ''),
    ('e', 'variable', ''),
    ('local_eval', 'function', ''),
    ('map', 'function', 'defaultLibrary'),
    ('k', 'parameter', 'declaration'),
    ('k', 'parameter', ''),
    ('wide', 'variable', 'declaration'),
    ('str', 'namespace', 'defaultLibrary'),
    ('repeat', 'function', 'defaultLibrary'),
    ('SEP', 'variable', 'readonly'),
    ('p', 'variable', 'declaration'),
    ('shift', 'function', ''),
    ('Point', 'struct', ''),
    ('x', 'property', ''),
    ('first', 'variable', ''),
    ('y', 'property', ''),
    ('label', 'property', ''),
    ('wide', 'variable', ''),
    ('dy', 'parameter', ''),
    ('norm', 'function', ''),
    ('p', 'variable', ''),
    ('str', 'namespace', 'defaultLibrary'),
    ('trim', 'function', 'defaultLibrary'),
    ('labelled', 'function', ''),
    ('SEP', 'variable', 'declaration+readonly'),
    ('main', 'function', 'declaration'),
    ('println', 'function', 'defaultLibrary'),
    ('run', 'function', ''),
]
PROJECT_TOKENS = [
    ('std', 'namespace', 'defaultLibrary'),
    ('io', 'namespace', 'defaultLibrary'),
    ('helper', 'namespace', ''),
    ('helper', 'namespace', ''),
    ('double', 'function', ''),
    ('twice', 'function', ''),
    ('Shape', 'enum', ''),
    ('Circle', 'enumMember', ''),
    ('apply', 'function', 'declaration'),
    ('f', 'parameter', 'declaration'),
    ('x', 'parameter', 'declaration'),
    ('f', 'parameter', ''),
    ('x', 'parameter', ''),
    ('area', 'function', 'declaration'),
    ('s', 'parameter', 'declaration'),
    ('Shape', 'enum', ''),
    ('s', 'parameter', ''),
    ('Circle', 'enumMember', ''),
    ('r', 'variable', 'declaration'),
    ('r', 'variable', ''),
    ('r', 'variable', ''),
    ('helper', 'namespace', ''),
    ('Square', 'enumMember', ''),
    ('side', 'variable', 'declaration'),
    ('side', 'variable', ''),
    ('side', 'variable', ''),
    ('area2', 'function', 'declaration'),
    ('s', 'parameter', 'declaration'),
    ('helper', 'namespace', ''),
    ('Shape', 'enum', ''),
    ('area', 'function', ''),
    ('s', 'parameter', ''),
    ('asked', 'function', 'declaration'),
    ('helper', 'namespace', ''),
    ('Ask', 'interface', ''),
    ('helper', 'namespace', ''),
    ('ask', 'method', ''),
    ('main', 'function', 'declaration'),
    ('a', 'variable', 'declaration'),
    ('helper', 'namespace', ''),
    ('double', 'function', ''),
    ('b', 'variable', 'declaration'),
    ('apply', 'function', ''),
    ('helper', 'namespace', ''),
    ('double', 'function', ''),
    ('c', 'variable', 'declaration'),
    ('helper', 'namespace', ''),
    ('double', 'function', ''),
    ('d', 'variable', 'declaration'),
    ('twice', 'function', ''),
    ('g', 'variable', 'declaration'),
    ('area2', 'function', ''),
    ('Circle', 'enumMember', ''),
    ('area', 'function', ''),
    ('helper', 'namespace', ''),
    ('Square', 'enumMember', ''),
    ('helper', 'namespace', ''),
    ('LIMIT', 'variable', 'readonly'),
    ('helper', 'namespace', ''),
    ('Ask', 'interface', ''),
    ('ask', 'method', ''),
    ('io', 'namespace', 'defaultLibrary'),
    ('println', 'function', 'defaultLibrary'),
    ('a', 'variable', ''),
    ('b', 'variable', ''),
    ('c', 'variable', ''),
    ('d', 'variable', ''),
    ('g', 'variable', ''),
    ('asked', 'function', ''),
]

# A range inside one declaration: (label, start needle, end needle, expected
# texts). The range runs from the start of the first needle to the start of
# the second; only tokens starting inside it answer.
# names in other scripts: a token covers the whole name, as the lexer reads
# it, and a name starting with a non-ASCII letter has one at all
WIDE = """fn 中文(x: Int) -> Int = x + 1

fn café(éx: Int) -> Int = éx + 1

pub fn main() -> Unit !io = println(show(中文(2) + café(3)))
"""

WIDE_TOKENS = [
    ('中文', 'function', 'declaration'),
    ('x', 'parameter', 'declaration'),
    ('x', 'parameter', ''),
    ('café', 'function', 'declaration'),
    ('éx', 'parameter', 'declaration'),
    ('éx', 'parameter', ''),
    ('main', 'function', 'declaration'),
    ('println', 'function', 'defaultLibrary'),
    ('中文', 'function', ''),
    ('café', 'function', ''),
]

SINGLE_RANGES = [
    ("range inside norm", "  acc = acc + p.x", "  if acc > LIMIT", [
        ('acc', 'variable', 'mutable'),
        ('acc', 'variable', 'mutable'),
        ('p', 'parameter', ''),
        ('x', 'property', ''),
        ('p', 'parameter', ''),
        ('x', 'property', ''),
        ('p', 'parameter', ''),
        ('y', 'property', ''),
        ('p', 'parameter', ''),
        ('y', 'property', ''),
    ]),
    ("range after a wide string", "str.repeat(SEP", "\n  let p = shift", [
        ('str', 'namespace', 'defaultLibrary'),
        ('repeat', 'function', 'defaultLibrary'),
        ('SEP', 'variable', 'readonly'),
    ]),
]

failures = []


def ok(name):
    print("PASS  %s" % name)


def bad(name, detail):
    print("FAIL: %s\n      %s" % (name, detail))
    failures.append(name)


def frame(obj):
    body = json.dumps(obj).encode()
    return b"Content-Length: %d\r\n\r\n%s" % (len(body), body)


def read_msg(f):
    n = None
    while True:
        line = f.readline()
        if not line:
            return None
        line = line.strip()
        if not line:
            break
        k, _, v = line.decode().partition(":")
        if k.strip().lower() == "content-length":
            n = int(v.strip())
    if n is None:
        return None
    return json.loads(f.read(n))


def utf16_position(text, index):
    """LSP position of code-point index `index`: line, UTF-16 column."""
    line = text.count("\n", 0, index)
    start = text.rfind("\n", 0, index) + 1
    return {"line": line, "character": len(text[start:index].encode("utf-16-le")) // 2}


class Session:
    def __init__(self, cmd, cwd, env):
        self.p = subprocess.Popen(cmd, cwd=cwd, env=env, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.next_id = 0
        self.diagnostics = {}
        init = self.request("initialize", {"processId": None, "rootUri": None, "capabilities": {}})
        self.provider = (init or {}).get("capabilities", {}).get("semanticTokensProvider")
        self.notify("initialized", {})

    def send(self, obj):
        self.p.stdin.write(frame(obj))
        self.p.stdin.flush()

    def notify(self, method, params):
        self.send({"jsonrpc": "2.0", "method": method, "params": params})

    def request(self, method, params):
        return self.request_msg(method, params).get("result")

    def request_msg(self, method, params):
        """The whole response to one request, `result` or `error`."""
        self.next_id += 1
        mine = self.next_id
        self.send({"jsonrpc": "2.0", "id": mine, "method": method, "params": params})
        while True:
            msg = read_msg(self.p.stdout)
            if msg is None:
                raise RuntimeError("server closed while waiting for %s" % method)
            if msg.get("method") == "textDocument/publishDiagnostics":
                p = msg["params"]
                self.diagnostics[p["uri"]] = p.get("diagnostics", [])
            if msg.get("id") == mine and "method" not in msg:
                return msg

    def close(self):
        try:
            self.request("shutdown", None)
            self.notify("exit", None)
            self.p.stdin.close()
            self.p.wait(timeout=30)
        except Exception:
            self.p.kill()


def decode(text, data, legend):
    """The reply's integers as (text, type, modifiers), columns read as UTF-16,
    each with where it is: (line, UTF-16 column, length in UTF-16 units)."""
    types, mods = legend["tokenTypes"], legend["tokenModifiers"]
    lines = text.split("\n")
    out = []
    line = col = 0
    for i in range(0, len(data), 5):
        dl, dc, length, ty, bits = data[i:i + 5]
        line += dl
        col = col + dc if dl == 0 else dc
        units = lines[line].encode("utf-16-le") if line < len(lines) else b""
        name = units[2 * col:2 * (col + length)].decode("utf-16-le", errors="replace")
        names = [m for b, m in enumerate(mods) if bits & (1 << b)]
        out.append(((name, types[ty] if ty < len(types) else "?%d" % ty, "+".join(names)), (line, col, length)))
    return out


def code_point_at(text, line, col):
    """The code-point offset of UTF-16 column `col` of `line`, or None past the text."""
    lines = text.split("\n")
    if line >= len(lines):
        return None
    units = lines[line].encode("utf-16-le")
    if 2 * col > len(units):
        return None
    return sum(len(l) + 1 for l in lines[:line]) + len(units[:2 * col].decode("utf-16-le", errors="replace"))


def is_name_char(c):
    return c.isalnum() or c == "_"


def whole_name_at(text, at, name):
    """Is `name` spelled at `at` as a whole name, not part of a longer one?"""
    end = at + len(name)
    return (text[at:end] == name and (at == 0 or not is_name_char(text[at - 1]))
            and (end >= len(text) or not is_name_char(text[end])))


def next_name(text, name, start):
    """The first whole-name occurrence of `name` at or after `start`, or -1."""
    at = text.find(name, start)
    while at >= 0 and not whole_name_at(text, at, name):
        at = text.find(name, at + 1)
    return at


def placed(label, text, toks, lo=0, hi=None):
    """Every token sits on a whole name, in order, none overlapping another,
    each at the first occurrence of its text after the token before it, and
    inside `lo..hi` (code points)."""
    hi = len(text) if hi is None else hi
    at = lo
    for i, ((name, _, _), (line, col, length)) in enumerate(toks):
        start = code_point_at(text, line, col)
        where = "token %d %r at %d:%d" % (i, name, line + 1, col + 1)
        if start is None or not whole_name_at(text, start, name) or len(name.encode("utf-16-le")) // 2 != length:
            bad(label + ": positions", "%s does not cover one whole name" % where)
            return
        if start < at:
            bad(label + ": positions", "%s starts before the end of the token before it" % where)
            return
        want = next_name(text, name, at)
        if start != want:
            bad(label + ": positions", "%s is not the first `%s` after the token before it (that is at offset %d)"
                % (where, name, want))
            return
        if start >= hi:
            bad(label + ": positions", "%s starts past the range" % where)
            return
        at = start + len(name)
    ok("%s: positions (%d tokens)" % (label, len(toks)))


def tokens(s, uri, text, rng=None):
    """The reply decoded, each token with its position (`decode`)."""
    td = {"uri": uri}
    if rng is None:
        got = s.request("textDocument/semanticTokens/full", {"textDocument": td})
    else:
        got = s.request("textDocument/semanticTokens/range", {"textDocument": td, "range": rng})
    return decode(text, (got or {}).get("data", []), s.provider["legend"])


def kinds(toks):
    return [k for k, _ in toks]


def compare(label, want, got):
    if want == got:
        ok("%s (%d tokens)" % (label, len(got)))
        return
    first = next((i for i in range(min(len(want), len(got))) if want[i] != got[i]), min(len(want), len(got)))
    bad(label, "first difference at token %d: want %r, got %r (%d vs %d tokens)"
        % (first, want[first] if first < len(want) else None,
           got[first] if first < len(got) else None, len(want), len(got)))


def check_doc(s, uri, text, label, want, ranges, dump):
    s.notify("textDocument/didOpen", {"textDocument": {
        "uri": uri, "languageId": "dawn", "version": 1, "text": text}})
    got = tokens(s, uri, text)
    errors = [d for d in s.diagnostics.get(uri, []) if d.get("severity") == 1]
    if errors:
        bad(label + ": fixture", "unexpected diagnostics: %r" % errors)
    if dump:
        print("%s = [" % label)
        for t, _ in got:
            print("    %r," % (t,))
        print("]")
        return
    compare(label, want, kinds(got))
    placed(label, text, got)
    for rlabel, start, end, rwant in ranges:
        lo, hi = text.index(start), text.index(end)
        rng = {"start": utf16_position(text, lo), "end": utf16_position(text, hi)}
        rgot = tokens(s, uri, text, rng)
        compare(rlabel, rwant, kinds(rgot))
        placed(rlabel, text, rgot, lo, hi)


def check_alias_navigation(s, uri, helper_uri):
    """Both import spellings navigate as types and reference both identities."""
    for name, local, head, type_uses in [
            ("Only", "O", "opaque type Only", 4),
            ("Label", "Text", "alias Label = String", 3),
            ("DUAL", "D", "opaque type DUAL", 4),
            ("CHOICE", "C", "type CHOICE", 4),
            ("Bare", "Bare", "opaque type Bare", 2)]:
        entry = name if name == local else name + " as " + local
        start = ALIASES.index(entry)
        for at in sorted({start, start + len(entry) - len(local)}):
            label = "alias navigation: %s at %d" % (name, at)
            params = {"textDocument": {"uri": uri}, "position": utf16_position(ALIASES, at)}
            hover = s.request("textDocument/hover", params) or {}
            markdown = (hover.get("contents") or {}).get("value", "")
            if head not in markdown or (name == "DUAL" and "const " + name + ": Int" not in markdown):
                bad(label, "missing type or constant hover: %r" % markdown)
            else:
                ok(label + ": hover")
            kind = "alias " if name == "Label" else "type "
            decl = ALIAS_HELPER.index(kind + name) + len(kind)
            want_def = [{"uri": helper_uri, "range": {
                "start": utf16_position(ALIAS_HELPER, decl),
                "end": utf16_position(ALIAS_HELPER, decl + len(name))}}]
            got_def = s.request("textDocument/definition", params)
            if got_def != want_def:
                bad(label, "definition: want %r, got %r" % (want_def, got_def))
            else:
                ok(label + ": definition")
            refs = s.request("textDocument/references", dict(params, context={"includeDeclaration": False})) or []
            if len(refs) != type_uses or any(r["uri"] != uri for r in refs):
                bad(label, "type references: want %d local uses, got %r" % (type_uses, refs))
            else:
                ok(label + ": type references")
    for needle in ["D + CAP"]:
        params = {"textDocument": {"uri": uri}, "position": utf16_position(ALIASES, ALIASES.index(needle)),
                  "context": {"includeDeclaration": False}}
        refs = s.request("textDocument/references", params) or []
        if len(refs) != 3 or any(r["uri"] != uri for r in refs):
            bad("alias value references: " + needle, "want both import spellings and the value use, got %r" % refs)
        else:
            ok("alias value references: " + needle)


# An edit that leaves the importing module unparseable (#788). Its own
# analysis used to check nothing, so its context held no imported types, while
# its recovered `use helper.{..., Shape, ...}` still named the id helper's
# surface carries. Its headers are checked now (#789), but every request that
# walks that line must still answer, and the server must still be there
# afterwards.
BROKEN_TAIL = "\nfn broken() -> Int =\n"

FAILED_PARSE_REQUESTS = [
    ("semanticTokens/full", "textDocument/semanticTokens/full", None),
    ("hover", "textDocument/hover", "Shape, Circle}"),
    ("definition", "textDocument/definition", "Shape, Circle}"),
    ("documentHighlight", "textDocument/documentHighlight", "Shape, Circle}"),
    ("references", "textDocument/references", "Shape, Circle}"),
    ("completion", "textDocument/completion", BROKEN_TAIL),
]


def after_parse_failure(s, uri):
    text = MAIN + BROKEN_TAIL
    s.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2},
                                        "contentChanges": [{"text": text}]})
    for label, method, needle in FAILED_PARSE_REQUESTS:
        name = "after a parse failure: " + label
        params = {"textDocument": {"uri": uri}}
        if needle is not None:
            at = text.index(needle) + (len(needle) if needle == BROKEN_TAIL else 0)
            params["position"] = utf16_position(text, at)
        if method == "textDocument/references":
            params["context"] = {"includeDeclaration": True}
        try:
            msg = s.request_msg(method, params)
        except (RuntimeError, OSError) as e:
            bad(name, str(e))
            return
        if "error" in msg or "result" not in msg:
            bad(name, "want a result, got %r" % (msg,))
        else:
            ok(name)
    try:
        s.request_msg("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})
        ok("after a parse failure: server still answers")
    except (RuntimeError, OSError) as e:
        bad("after a parse failure: server still answers", str(e))


def contract(server, env, dump=False):
    work = tempfile.mkdtemp(prefix="lsp-semantic-tokens.")
    try:
        one = os.path.join(work, "one")
        os.makedirs(one)
        s = Session(server, one, env)
        try:
            legend = (s.provider or {}).get("legend")
            if not dump:
                if not s.provider or not s.provider.get("full") or not s.provider.get("range") or "delta" in s.provider:
                    bad("provider", "want full and range without delta, got %r" % s.provider)
                elif not legend or "enumMember" not in legend.get("tokenTypes", []):
                    bad("provider", "legend %r" % legend)
                else:
                    ok("provider: full + range, %d types, %d modifiers"
                       % (len(legend["tokenTypes"]), len(legend["tokenModifiers"])))
                # a document the server holds no analysis for: no tokens, no error
                missing = s.request("textDocument/semanticTokens/full",
                                    {"textDocument": {"uri": "file://" + os.path.join(one, "nowhere.dawn")}})
                if missing != {"data": []}:
                    bad("no analysis", "want {'data': []}, got %r" % (missing,))
                else:
                    ok("no analysis: empty data")
            check_doc(s, "file://" + os.path.join(one, "one.dawn"), SINGLE, "SINGLE_TOKENS",
                      SINGLE_TOKENS, SINGLE_RANGES, dump)
            check_doc(s, "file://" + os.path.join(one, "wide.dawn"), WIDE, "WIDE_TOKENS", WIDE_TOKENS, [], dump)
            check_doc(s, "file://" + os.path.join(one, "narrow.dawn"), NARROW,
                      "NARROW_TOKENS", NARROW_TOKENS, [], dump)
        finally:
            s.close()
        aliases = os.path.join(work, "aliases")
        os.makedirs(aliases)
        with open(os.path.join(aliases, "helper.dawn"), "w") as f:
            f.write(ALIAS_HELPER)
        alias_main = os.path.join(aliases, "main.dawn")
        with open(alias_main, "w") as f:
            f.write(ALIASES)
        s = Session(server, aliases, env)
        try:
            check_doc(s, "file://" + alias_main, ALIASES, "ALIAS_TOKENS", ALIAS_TOKENS,
                      [("alias import range", "Only as O", "}\n", ALIAS_TOKENS[1:12])], dump)
            if not dump:
                check_alias_navigation(s, "file://" + alias_main, "file://" + os.path.join(aliases, "helper.dawn"))
        finally:
            s.close()
        src = os.path.join(work, "proj", "src")
        os.makedirs(src)
        with open(os.path.join(src, "helper.dawn"), "w") as f:
            f.write(HELPER)
        main = os.path.join(src, "main.dawn")
        with open(main, "w") as f:
            f.write(MAIN)
        s = Session(server, src, env)
        try:
            check_doc(s, "file://" + main, MAIN, "PROJECT_TOKENS", PROJECT_TOKENS, [], dump)
            if not dump:
                after_parse_failure(s, "file://" + main)
        finally:
            s.close()
    finally:
        shutil.rmtree(work, ignore_errors=True)


# ---- mutants ---------------------------------------------------------------
#
# Each breaks one decision this contract exists for and must turn its owning
# case red. The anchors are in lsp-semantic-tokens/mutate.py, where the
# preflight proves them before any build; this is (mutant, owner).
#
# no-import-graft is owned by a selfhost test rather than by the parse
# failure case above: since a failed parse checks its headers, that case's
# context already holds what the graft adds, and the case stays green.

MUTATE = os.path.join(ROOT, "scripts", "lsp-semantic-tokens", "mutate.py")

MUTANTS = [
    ('no-selective-alias', 'ALIAS_TOKENS'),
    ('selective-value-priority', 'NARROW_TOKENS'),
    ('drop-selective-value-reference', 'test:lsp/server :: selective aliases resolve both spellings and keep type and value identities'),
    ('const-as-type', 'SINGLE_TOKENS'),
    ('drop-mutable', 'SINGLE_TOKENS'),
    ('range-unclipped', 'range inside norm'),
    ('columns-in-bytes', 'SINGLE_TOKENS'),
    ('no-import-graft', "test:lsp/server :: a query context grafts the tables an unchecked entry's imports name"),
]

TEST_OWNER = "test:"


_ACTIVE_LOCK = threading.Lock()
_ACTIVE_PROCS = set()


def _kill_process_group(proc):
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        pass


def _kill_all_active():
    with _ACTIVE_LOCK:
        procs = list(_ACTIVE_PROCS)
    for proc in procs:
        _kill_process_group(proc)


def detect_jobs(n_items):
    raw = os.environ.get("DAWN_LSP_CONTRACT_JOBS", "").strip()
    if raw:
        try:
            jobs = int(raw)
        except ValueError:
            raise RuntimeError("DAWN_LSP_CONTRACT_JOBS must be a positive integer: %s" % raw)
        if jobs < 1:
            raise RuntimeError("DAWN_LSP_CONTRACT_JOBS must be >= 1: %s" % raw)
    else:
        cpus = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
        jobs = min(cpus, 4)
    return max(1, min(jobs, max(1, n_items)))


def warm_builder(dawn):
    env = dict(os.environ)
    env["DAWN_SEED_CHAIN"] = "jar"
    ver = subprocess.run([dawn, "--version"], env=env, capture_output=True, text=True)
    if ver.returncode != 0:
        raise RuntimeError("%s --version failed\n%s%s" % (dawn, ver.stdout, ver.stderr))
    probe_env = dict(env)
    probe_env["DAWN_LAUNCHER_PRINT_JAVA"] = "1"
    jp = subprocess.run([dawn], env=probe_env, capture_output=True, text=True)
    if jp.returncode != 0 or not jp.stdout.strip():
        raise RuntimeError("could not resolve launcher java\n%s%s" % (jp.stdout, jp.stderr))
    head_java = jp.stdout.strip().splitlines()[-1].strip()
    head_jar = os.path.join(ROOT, "build", "dawn-selfhost.jar")
    base_env = dict(env)
    base_env.setdefault("DAWN_STD", os.path.join(ROOT, "std"))
    build_env = dict(base_env)
    build_env.setdefault("JDK_JAVA_OPTIONS", "-XX:TieredStopAtLevel=1")
    build_prefix = [
        head_java, "-XX:-UsePerfData", "-Xss512m", "-Xmx2g",
        "-XX:+UseSerialGC", "-XX:TieredStopAtLevel=1", "-jar", head_jar,
    ]
    test_prefix = [
        head_java, "-XX:-UsePerfData", "-Xss512m", "-Xmx2g",
        "-XX:+UseSerialGC", "-jar", head_jar,
    ]
    return build_prefix, build_env, test_prefix, base_env


def _run_managed(cmd, env, timeout=300):
    proc = subprocess.Popen(
        cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, start_new_session=True,
    )
    with _ACTIVE_LOCK:
        _ACTIVE_PROCS.add(proc)
    try:
        out, _ = proc.communicate(timeout=timeout)
    except BaseException:
        _kill_process_group(proc)
        raise
    finally:
        with _ACTIVE_LOCK:
            _ACTIVE_PROCS.discard(proc)
    return proc.returncode, out


def mutant_tree(work, name):
    d = os.path.join(work, name)
    os.makedirs(d)
    shutil.copytree(os.path.join(ROOT, "selfhost"), os.path.join(d, "selfhost"),
                    ignore=shutil.ignore_patterns("build", ".dawn"))
    os.symlink(os.path.join(ROOT, "packages"), os.path.join(d, "packages"))
    os.symlink(os.path.join(ROOT, "compiler-plan"), os.path.join(d, "compiler-plan"))
    subprocess.run([sys.executable, MUTATE, name, d], check=True)
    return d


def test_owner_red(builder, work, name, owner, stop):
    """Run the owning selfhost test's module in the mutant's tree; True when
    that very test is reported failed. A module that does not compile is
    not a negative control."""
    if stop.is_set():
        return False
    _, _, test_prefix, test_env = builder
    module, _, test = owner[len(TEST_OWNER):].partition(" :: ")
    d = mutant_tree(work, name)
    try:
        if stop.is_set():
            return False
        rc, out = _run_managed([*test_prefix, "test", os.path.join(d, "selfhost", "src", module + ".dawn")],
                               test_env)
        if "test(s)" not in out:
            if stop.is_set():
                return False
            sys.stderr.write(out)
            raise RuntimeError("%s: mutant's tests did not run" % name)
        return rc != 0 and ("FAIL  %s :: %s" % (module, test)) in out
    finally:
        shutil.rmtree(d, ignore_errors=True)


def build_mutant(builder, work, name, stop):
    if stop.is_set():
        return None, None
    build_prefix, build_env, _, _ = builder
    d = mutant_tree(work, name)
    if stop.is_set():
        return None, None
    jar = os.path.join(d, "compiler.jar")
    rc, out = _run_managed([*build_prefix, "build", os.path.join(d, "selfhost"), "-o", jar],
                           build_env)
    if rc != 0:
        if stop.is_set():
            return None, None
        sys.stderr.write(out)
        raise RuntimeError("%s: mutant did not compile" % name)
    return d, ["java", "-XX:-UsePerfData", "-Xss512m", "-Xmx2g", "-jar", jar, "lsp"]


def native_mutant_tree(work, name):
    d = os.path.join(work, name)
    os.makedirs(d)
    src_root = os.path.join(d, "src")
    res = subprocess.run(
        [sys.executable, "-B", os.path.join(ROOT, "scripts", "native-source-tree.py"), src_root],
        capture_output=True, text=True,
    )
    if res.returncode != 0:
        sys.stderr.write(res.stdout + res.stderr)
        raise RuntimeError("%s: native-source-tree failed" % name)
    entry = res.stdout.strip()
    subprocess.run([sys.executable, MUTATE, name, src_root], check=True)
    return d, src_root, entry


def test_owner_red_native(dawnc, work, name, owner, stop):
    if stop.is_set():
        return False
    module, _, test = owner[len(TEST_OWNER):].partition(" :: ")
    d, src_root, _entry = native_mutant_tree(work, name)
    try:
        if stop.is_set():
            return False
        test_env = dict(os.environ)
        test_env.pop("DAWN_SEED_CHAIN", None)
        test_env.pop("DAWN_SEED", None)
        test_env.setdefault("DAWN_STD", os.path.join(ROOT, "std"))
        rc, out = _run_managed(
            [dawnc, "test", os.path.join(src_root, "selfhost", "src", module + ".dawn")],
            test_env,
        )
        if "test(s)" not in out:
            if stop.is_set():
                return False
            sys.stderr.write(out)
            raise RuntimeError("%s: mutant's tests did not run" % name)
        return rc != 0 and ("FAIL  %s :: %s" % (module, test)) in out
    finally:
        shutil.rmtree(d, ignore_errors=True)


def build_native_mutant(dawnc, work, name, stop, workers):
    if stop.is_set():
        return None, None
    d, src_root, entry = native_mutant_tree(work, name)
    if stop.is_set():
        return None, None
    cdir = os.path.join(d, "c")
    out_bin = os.path.join(d, "dawnc")
    build_env = dict(os.environ)
    build_env.pop("DAWN_SEED_CHAIN", None)
    build_env.pop("DAWN_SEED", None)
    build_env.setdefault("DAWN_STD", os.path.join(ROOT, "std"))
    cpus = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
    build_env["CC_JOBS"] = str(max(1, min(8, cpus // max(1, workers))))
    for step_label, step_cmd in (
        ("emitc", [dawnc, "emitc", entry, "--split", cdir]),
        ("cc", [os.path.join(ROOT, "scripts", "cc-units.sh"), "-o", out_bin, cdir]),
    ):
        if stop.is_set():
            return None, None
        rc, out = _run_managed(step_cmd, build_env)
        if rc != 0:
            if stop.is_set():
                return None, None
            sys.stderr.write(out)
            raise RuntimeError("%s: native mutant %s failed" % (name, step_label))
    shutil.rmtree(src_root, ignore_errors=True)
    shutil.rmtree(cdir, ignore_errors=True)
    return d, [out_bin, "lsp"]


def parse_args(argv):
    dump = False
    mutants = False
    dawnc = None
    server = None
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--dump":
            dump = True
            i += 1
            continue
        if arg == "--mutants":
            mutants = True
            i += 1
            continue
        if arg == "--dawnc":
            if i + 1 >= len(argv):
                raise ValueError("--dawnc requires a path")
            if dawnc is not None:
                raise ValueError("--dawnc may be given only once")
            dawnc = argv[i + 1]
            i += 2
            continue
        if arg.startswith("--dawnc="):
            if dawnc is not None:
                raise ValueError("--dawnc may be given only once")
            dawnc = arg.split("=", 1)[1]
            i += 1
            continue
        if arg == "--server":
            server = argv[i + 1:]
            if not server:
                raise ValueError("--server requires a command")
            break
        raise ValueError("unknown argument: %s" % arg)
    if dawnc is not None and server is not None:
        raise ValueError("cannot combine --dawnc with --server")
    if dump and mutants:
        raise ValueError("cannot combine --dump with --mutants")
    if dawnc is None and server is None:
        dawnc = os.environ.get("DAWNC_BIN", "") or None
    if dawnc is not None:
        resolved, _banner = verify_native_dawnc(dawnc)
        os.environ.pop("DAWN_SEED_CHAIN", None)
        os.environ.pop("DAWN_SEED", None)
        return dump, mutants, resolved, [resolved, "lsp"]
    dawn = os.path.join(ROOT, "bin", "dawn")
    return dump, mutants, None, server or [dawn, "lsp"]


def main():
    try:
        dump, mutants, dawnc, server = parse_args(sys.argv[1:])
    except ValueError as exc:
        print("lsp-semantic-tokens: %s" % exc, file=sys.stderr)
        return 2
    dawn = os.path.join(ROOT, "bin", "dawn")
    env = dict(os.environ)
    env.setdefault("DAWN_STD", os.path.join(ROOT, "std"))
    if dump:
        contract(server, env, dump=True)
        return 0
    contract(server, env)
    if failures:
        print("\nlsp-semantic-tokens: %d assertion(s) failed" % len(failures), file=sys.stderr)
        return 1
    print("\nlsp-semantic-tokens: positive OK")
    if not mutants:
        return 0
    builder = None if dawnc else warm_builder(dawn)
    workers = detect_jobs(len(MUTANTS))
    work = tempfile.mkdtemp(prefix="lsp-semantic-tokens-mutants.")
    stop = threading.Event()
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=workers)
    try:
        # Schedule the longer selfhost module test mutants first (LPT) so they
        # overlap with the 6 mutant compiler builds on the remaining cores,
        # while collecting and reporting results in exact MUTANTS order.
        futs = {}
        for idx, (name, owner) in enumerate(MUTANTS):
            if owner.startswith(TEST_OWNER):
                if dawnc:
                    futs[idx] = pool.submit(test_owner_red_native, dawnc, work, name, owner, stop)
                else:
                    futs[idx] = pool.submit(test_owner_red, builder, work, name, owner, stop)
        for idx, (name, owner) in enumerate(MUTANTS):
            if not owner.startswith(TEST_OWNER):
                if dawnc:
                    futs[idx] = pool.submit(build_native_mutant, dawnc, work, name, stop, workers)
                else:
                    futs[idx] = pool.submit(build_mutant, builder, work, name, stop)
        for idx, (name, owner) in enumerate(MUTANTS):
            if owner.startswith(TEST_OWNER):
                if not futs[idx].result():
                    print("lsp-semantic-tokens: %s mutant left '%s' green" % (name, owner), file=sys.stderr)
                    stop.set()
                    _kill_all_active()
                    return 1
                print("PASS  %s mutant turns '%s' red" % (name, owner))
                continue
            d, cmd = futs[idx].result()
            print("PASS  %s mutant compiles" % name)
            del failures[:]
            contract(cmd, env)
            shutil.rmtree(d, ignore_errors=True)
            if owner not in failures:
                print("lsp-semantic-tokens: %s mutant left '%s' green (red: %r)"
                      % (name, owner, failures), file=sys.stderr)
                stop.set()
                _kill_all_active()
                return 1
            print("PASS  %s mutant turns '%s' red" % (name, owner))
    except BaseException:
        stop.set()
        _kill_all_active()
        raise
    finally:
        stop.set()
        pool.shutdown(wait=True, cancel_futures=True)
        shutil.rmtree(work, ignore_errors=True)
    print("\nlsp-semantic-tokens: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
