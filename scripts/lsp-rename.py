#!/usr/bin/env python3
"""What `textDocument/prepareRename` and `textDocument/rename` answer, asserted case by case.

A rename edits every name the references index of the project resolves to
the declaration at the cursor, its doc links included, and nothing else
(selfhost/src/lsp/server.dawn `handle_rename`, selfhost/src/lsp/lsprename.dawn,
docs/lsp-references-design.md §R3). Before it hands the edit out it analyzes
the edited project and refuses when a module gains an error or when any name
resolves to another declaration than it did. selfhost-lsp-diff.sh compares
against the previous release, which has no rename, so it can say that a reply
changed and never whether it is right. This script says it, one case per
safety condition of the research report's §3.3 that a fixture can hold
(formatting, the fourteenth, is measured on selfhost instead; §R3.6):

  1 case class          an upper-case new name for a function is refused
  2 keyword             `match` is refused
  3 shadowing           a function renamed onto the builtin `len`, which the
                        module calls, is refused; so is one renamed onto a
                        local lambda a call would then capture
  4 module alias        a function renamed onto `str`, a module alias, is refused
  5 selective import    `use geo.{first as head}`: renaming `first` edits the
                        list's `first` and not `head`; renaming `head` edits
                        only `head`; a name already imported is refused
  6 importers           a public function's every importer is edited, through
                        the import list, a qualified call, a pipe and UFCS
  7 std and [deps]      a std function, a builtin and a [deps] package's
                        function are refused at prepareRename
  8 record puns         the field side spells `{ x }` out as `{ col = x }`, the
                        local side as `{ x = v }`, in a construction and a pattern
  9 named arguments     a parameter's `by = 3` at a call follows it
  10 trait methods      the trait's method, the impl's and the call
  11 operations         the declaration, the call and the handler arm
  12 pipes and UFCS     in 6
  13 doc links          [`scale`], [`geo.scale`] and [`Point.x`] follow
  15 self-check         3 and 4 are the compiler's and the resolution check's

plus the refusals of §3.2: a module name, `main`, and a module with errors.

Every accepted rename is then applied to a copy of the project, edit ranges
read whole, start line to end line, and the copy must run and print what the
original printed: an edit that compiles and calls another function (a
default argument's call left behind, now the builtin's) changes the output.
Two more projects hold what one session's fixture cannot:

  default argument  `fn f(n: Int = len([1]))` with a top-level `len`: the call
                    in the default is renamed with the declaration
  files on disk     a module no document holds is edited and another is
                    created on disk mid-session: references follows a
                    watched-file notification, and rename reads the files
                    again even when the client sent none

Usage:
  scripts/lsp-rename.py [--dawnc PATH | --server CMD...]
                                            positive run (default ./bin/dawn lsp)
  scripts/lsp-rename.py --dump [--dawnc PATH]
                                            print every case's reply and exit
  scripts/lsp-rename.py --mutants [--dawnc PATH]
                                            positive run, then compile each mutant
                                            from a private selfhost copy and require
                                            its owning case red

A mutant is accepted as red only when its owning assertion is among the
failures; a build failure is not a negative control and fails the run.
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

GEO = """## Shapes and their sizes; see [`scale`] and [`Point.x`].

## A point.
pub type Point = { x: Int, y: Int }

## Scales a number. Pairs with [`geo.scale`].
pub fn scale(n: Int, by: Int = 2) -> Int = n * by

pub fn shift(p: Point, dx: Int) -> Point = Point { x = p.x + dx, y = p.y }

pub fn origin(x: Int) -> Point = {
  let y = x + 1
  Point { x, y }
}

pub fn first(p: Point) -> Int =
  match p {
    Point { x, y = _ } -> x
  }

pub trait Area[T] {
  fn area(s: T) -> Int
}

impl Area[Point] {
  fn area(s: Point) -> Int = s.x * s.y
}

pub effect Ask {
  fn ask() -> Int
}

pub fn asked() -> Int !Ask = ask() + 1
"""

MAIN = """use std/str
use geo
use geo.{scale, area, asked, Ask, first as head}
use dep/lib.{triple}

fn count_of(xs: List[Int]) -> Int = 0

fn helper(n: Int) -> Int = {
  let twice = (k: Int) => k * 2
  scale(n) + twice(n) + len([n])
}

pub fn main() -> Unit !io = {
  with handle Ask { ask() => 4 }
  let a = scale(1, by = 3)
  let b = geo.scale(2)
  let c = 3 |> scale
  let d = 2.scale()
  let p = geo.origin(a)
  let q = geo.shift(p, 1)
  println("${a + b + c + d + head(p) + area(q) + asked() + triple(1) + unwrap_or(str.index_of("xy", "y"), 0) + count_of([]) + helper(1)}")
}
"""

# a module with an error, which nothing imports
BROKEN = """pub fn broken() -> Int = "not an int"

pub fn fine(n: Int) -> Int = n
"""

FILES = {"geo.dawn": GEO, "main.dawn": MAIN, "broken.dawn": BROKEN}

# a top-level `len` shadows the builtin, and a default argument calls it: a
# rename that misses the default leaves a call the builtin then answers, and
# the program prints 1 instead of 99 with no error anywhere
DEFAULTS = """fn len(xs: List[Int]) -> Int = 99

fn f(n: Int = len([1])) -> Int = n

const RESULT: Int = f()

pub fn main() -> Unit !io = println("${RESULT}")
"""

DEFAULT_CASES = [
    ("default argument: a call in a default follows its declaration", "main.dawn", "fn len", 3, "count", [
        "main.dawn 1:4 len -> count", "main.dawn 3:15 len -> count"]),
]

# names the references walk read wrongly or not at all (the 2026-10-04
# audit's findings 4 to 12 and 15): one project, a case per finding
COV_LIB = """pub fn first(n: Int) -> Int = n

pub fn scale(n: Int) -> Int = n * 2

pub const LIMIT: Int = 10

pub type Point = { x: Int }

pub fn at(x: Int) -> Point = Point { x }
"""

COV_MAIN = """use lib
use lib.{first as scale, LIMIT as CAP}

## See [`Pair.a`].
type Pair = { a: Int }

## ````dawn
## ```
## [`target`]
## ````
fn target() -> Int = 1

test target {
  assert target() == 1
}

fn café(éx: Int) -> Int = éx + 1

pub type Box[ # T is the element
  T] = { value: T }

trait Head[C] {
  type Item
  fn first_of(c: C) -> Option[C.Item]
}

impl[T] Head[List[T]] {
  type Item = T
  fn first_of(c: List[T]) -> Option[T] = get(c, 0)
}

fn head_or[C: Head](c: C, d: C.Item) -> C.Item =
  match first_of(c) {
    Some(x) -> x
    None -> d
  }

effect Ask {
  fn ask() -> Int
}

trait Reader[T] {
  effect E
  fn read(t: T) -> Int !T.E
}

impl Reader[Int] {
  effect E = !Ask
  fn read(t: Int) -> Int !Ask = ask() + t
}

trait Ident[T] {
  fn ident(x: T) -> T = x
}

impl Ident[Int] {}

fn touch(p: lib. Point) -> Int = p.x

pub fn main() -> Unit !io = {
  with handle Ask { ask() => 4 }
  let pr = Pair { a = 1 }
  let box = Box { value = 2 }
  let pt = lib.at(1)
  let total = lib.scale(1) + scale(1) + CAP + target() + café(1) + head_or([1], 0) + read(2) + ident(3) + touch(pt) + pr.a + box.value
  println("${total}")
}
"""

COV_CASES = [
    # a name in another script is renamed whole, not cut at its first
    # non-ASCII letter
    ("coverage: a name with a non-ASCII letter", "main.dawn", "café(1)", 0, "grow", [
        "main.dawn 17:4 café -> grow", "main.dawn 65:58 café -> grow"]),
    # `lib.scale` is lib's `scale`, whatever `scale` names on its own
    ("coverage: a qualified call beside an `as` import of its spelling", "main.dawn", "lib.scale(1)", 4,
     "grow", ["lib.dawn 3:8 scale -> grow", "main.dawn 65:19 scale -> grow"]),
    # the `as` name of a constant, from a use of it
    ("coverage: a constant's `as` name from its use", "main.dawn", "+ CAP +", 2, "MAX", [
        "main.dawn 2:35 CAP -> MAX", "main.dawn 65:41 CAP -> MAX"]),
    # a projection's subject is the type parameter
    ("coverage: a type parameter a projection names", "main.dawn", "[C: Head]", 1, "D", [
        "main.dawn 32:12 C -> D",
        "main.dawn 32:24 C -> D",
        "main.dawn 32:30 C -> D",
        "main.dawn 32:41 C -> D"]),
    # an impl's associated effect binding names the effect
    ("coverage: an effect an associated effect binds", "main.dawn", "effect Ask", 7, "Query", [
        "main.dawn 38:8 Ask -> Query",
        "main.dawn 48:15 Ask -> Query",
        "main.dawn 49:27 Ask -> Query",
        "main.dawn 61:15 Ask -> Query"]),
    # a test named by the function, and a link inside a four-backtick
    # fence that shows a three-backtick one, which is code and stays
    ("coverage: a test's title and a link inside a fence", "main.dawn", "fn target", 3, "changed", [
        "main.dawn 11:4 target -> changed",
        "main.dawn 13:6 target -> changed",
        "main.dawn 14:10 target -> changed",
        "main.dawn 65:47 target -> changed"]),
    # a trait default method's parameter, declared in its signature
    ("coverage: a parameter of a trait's default method", "main.dawn", "= x", 2, "y", [
        "main.dawn 53:12 x -> y", "main.dawn 53:25 x -> y"]),
    # `lib. Point`: the grammar allows a blank after the dot
    ("coverage: a qualified type with a blank after the dot", "lib.dawn", "type Point", 5, "Coord", [
        "lib.dawn 7:10 Point -> Coord",
        "lib.dawn 9:22 Point -> Coord",
        "lib.dawn 9:30 Point -> Coord",
        "main.dawn 58:18 Point -> Coord"]),
    # a comment inside a type's parameter list spells the parameter's name
    ("coverage: a comment in a parameter list is no binder", "main.dawn", "# T is", 2, None,
     "error: there is no name here to rename"),
    ("coverage: the binder after a comment in its list", "main.dawn", "  T] =", 2, "U", [
        "main.dawn 20:17 T -> U", "main.dawn 20:3 T -> U"]),
    # a doc link's owner: [`Pair.a`] when `Pair` is renamed
    ("coverage: the owner of a doc link's member", "main.dawn", "type Pair", 5, "Couple", [
        "main.dawn 4:10 Pair -> Couple",
        "main.dawn 5:6 Pair -> Couple",
        "main.dawn 62:12 Pair -> Couple"]),
]

DISK_BASE = "pub fn scale(n: Int) -> Int = n * 3\n"
DISK_MAIN = 'use base\n\npub fn main() -> Unit !io = println("${base.scale(1)}")\n'
DISK_LONE = "use base\n\npub fn lone() -> Int = base.scale(2)\n"
DISK_PAD = "# a comment added on disk\n"

DEP_LIB = "pub fn triple(n: Int) -> Int = n * 3\n"

SCALE_TO_GROW = [
    "geo.dawn 1:34 scale -> grow", "geo.dawn 6:38 scale -> grow", "geo.dawn 7:8 scale -> grow",
    "main.dawn 3:10 scale -> grow", "main.dawn 10:3 scale -> grow", "main.dawn 15:11 scale -> grow",
    "main.dawn 16:15 scale -> grow", "main.dawn 17:16 scale -> grow", "main.dawn 18:13 scale -> grow",
]

# (label, file, needle, delta, new name or None for prepareRename, expected).
# Expected is the sorted list of `file line:column old -> new` edits (line and
# column from 1, column in UTF-16 units, `old` the text the range covers), or
# for prepareRename `range line:column-line:column placeholder`, or
# `error: <message>` for a refusal, with the project's directory cut out.
CASES = [
    # a rename the editor asks about first
    ("prepare: a function at a call", "main.dawn", "scale(1, by", 0, None, "range 15:11-15:16 scale"),
    # 6, 12, 13: every importer, through every way a name crosses a module
    ("importers: a public function from a call", "main.dawn", "scale(1, by", 2, "grow", SCALE_TO_GROW),
    ("importers: the same from its declaration", "geo.dawn", "fn scale", 3, "grow", SCALE_TO_GROW),
    # 9
    ("named argument: the parameter follows to its call", "main.dawn", "by = 3", 0, "factor", [
        "geo.dawn 7:22 by -> factor", "geo.dawn 7:48 by -> factor", "main.dawn 15:20 by -> factor"]),
    # 8, 13
    ("record pun, field side: spelled out where it puns", "geo.dawn", "x: Int, y", 0, "col", [
        "geo.dawn 1:54 x -> col", "geo.dawn 4:20 x -> col", "geo.dawn 9:52 x -> col",
        "geo.dawn 9:58 x -> col", "geo.dawn 13:11 x -> col = x", "geo.dawn 18:13 x -> col = x",
        "geo.dawn 26:32 x -> col"]),
    ("record pun, local side: a let a construction puns", "geo.dawn", "let y", 4, "yy", [
        "geo.dawn 12:7 y -> yy", "geo.dawn 13:14 y -> y = yy"]),
    ("record pun, local side: a binder a pattern puns", "geo.dawn", "{ x, y = _ }", 2, "v", [
        "geo.dawn 18:13 x -> x = v", "geo.dawn 18:27 x -> v"]),
    # 10
    ("trait method: the trait's, the impl's and the call", "main.dawn", "area(q)", 0, "size", [
        "geo.dawn 22:6 area -> size", "geo.dawn 26:6 area -> size",
        "main.dawn 3:17 area -> size", "main.dawn 21:40 area -> size"]),
    # 11
    ("operation: the declaration, the call and the handler arm", "geo.dawn", "fn ask", 3, "query", [
        "geo.dawn 30:6 ask -> query", "geo.dawn 33:30 ask -> query", "main.dawn 14:21 ask -> query"]),
    # 5
    ("selective import: the declaration's name, not the `as` name", "geo.dawn", "fn first", 3, "lead", [
        "geo.dawn 16:8 first -> lead", "main.dawn 3:35 first -> lead"]),
    ("selective import: the `as` name, in its module only", "main.dawn", "head(p)", 0, "top", [
        "main.dawn 3:44 head -> top", "main.dawn 21:30 head -> top"]),
    ("selective import: a name the module already imports", "main.dawn", "fn helper", 3, "scale",
     "error: renaming `helper` to `scale` breaks the program: main.dawn:8:4: "
     "function `scale` conflicts with a name imported from `geo`"),
    # 1, 2
    ("case class: a value's new name is lower-case", "main.dawn", "scale(1, by", 0, "Grow",
     "error: `scale` names a value, so its new name must start with a lower-case letter"),
    ("keyword: never a new name", "main.dawn", "scale(1, by", 0, "match", "error: `match` is a keyword"),
    # 3: the builtin `len` would now be this function at its call
    ("shadowing: a builtin the module calls", "main.dawn", "fn count_of", 3, "len",
     "error: renaming `count_of` to `len` would change what the name at main.dawn:10:25 refers to"),
    # 3: the call would now be the local lambda's
    ("shadowing: a local a call would be captured by", "main.dawn", "scale(n)", 0, "twice",
     "error: renaming `scale` to `twice` would change what the name at main.dawn:10:3 refers to"),
    # 4
    ("module alias: one namespace with functions", "main.dawn", "fn helper", 3, "str",
     "error: renaming `helper` to `str` breaks the program: main.dawn:8:4: "
     "`str` shadows the imported module `std/str`"),
    # 7
    ("[deps]: a dependency's function", "main.dawn", "triple(1)", 0, None,
     "error: `triple` is declared outside this project's sources (in std, a builtin or a dependency); "
     "rename only changes the project's own declarations"),
    ("std: a std function", "main.dawn", "str.index_of", 4, None,
     "error: `index_of` is declared outside this project's sources (in std, a builtin or a dependency); "
     "rename only changes the project's own declarations"),
    ("builtin: no declaration in the project", "main.dawn", "len([n", 0, None,
     "error: this name is not declared in this project's sources"),
    # §3.2
    ("module: renamed by moving its file", "main.dawn", "geo.origin", 1, None,
     "error: `geo` names a module; a module is renamed by moving its file"),
    ("main: the entry point keeps its name", "main.dawn", "fn main", 3, None,
     "error: `main` is the program's entry point and keeps its name"),
    ("errors: a module with errors is not read", "broken.dawn", "fn fine", 3, None,
     "error: `broken` has errors; rename reads every name, so fix them first"),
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


def offset(text, pos):
    """The code point offset in `text` of an LSP position (UTF-16 column)."""
    lines = text.split("\n")
    if pos["line"] >= len(lines):
        return len(text)
    at = sum(len(l) + 1 for l in lines[:pos["line"]])
    units = lines[pos["line"]].encode("utf-16-le")[:2 * pos["character"]]
    return at + len(units.decode("utf-16-le", errors="replace"))


def run_copy(dawn, proj, texts):
    """Run a copy of `proj` whose sources are `texts`: (exit code, output)."""
    work = tempfile.mkdtemp(prefix="lsp-rename-run.")
    try:
        root = os.path.join(work, os.path.basename(proj.root))
        shutil.copytree(proj.root, root)
        if os.path.isdir(os.path.join(proj.root, "..", "dep")):
            shutil.copytree(os.path.join(proj.root, "..", "dep"), os.path.join(work, "dep"))
        for base, text in texts.items():
            with open(os.path.join(root, "src", base), "w") as f:
                f.write(text)
        r = subprocess.run([dawn, "run", root], capture_output=True, text=True)
        return r.returncode, (r.stdout + r.stderr).replace(root + "/", "")
    finally:
        shutil.rmtree(work, ignore_errors=True)


def position(text, needle, delta):
    i = text.index(needle) + delta
    line = text.count("\n", 0, i)
    start = text.rfind("\n", 0, i) + 1
    return {"line": line, "character": len(text[start:i].encode("utf-16-le")) // 2}


class Session:
    def __init__(self, cmd, cwd, env):
        self.p = subprocess.Popen(cmd, cwd=cwd, env=env, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.next_id = 0
        self.caps = self.request("initialize", {"processId": None, "rootUri": None, "capabilities": {}})
        self.notify("initialized", {})

    def send(self, obj):
        self.p.stdin.write(frame(obj))
        self.p.stdin.flush()

    def notify(self, method, params):
        self.send({"jsonrpc": "2.0", "method": method, "params": params})

    def request(self, method, params):
        """The result, or {"error": message} for an error reply."""
        self.next_id += 1
        mine = self.next_id
        self.send({"jsonrpc": "2.0", "id": mine, "method": method, "params": params})
        while True:
            msg = read_msg(self.p.stdout)
            if msg is None:
                raise RuntimeError("server closed while waiting for %s" % method)
            if msg.get("id") == mine and "method" not in msg:
                if "error" in msg:
                    return {"error": msg["error"].get("message", "")}
                return msg.get("result")

    def close(self):
        try:
            self.request("shutdown", None)
            self.notify("exit", None)
            self.p.stdin.close()
            self.p.wait(timeout=30)
        except Exception:
            self.p.kill()


class Project:
    """The project, its [deps] package beside it, and the texts the server reads."""

    def __init__(self, work, files=FILES, with_dep=True):
        manifest = 'schema = 1\nname = "ren"\n'
        if with_dep:
            dep = os.path.join(work, "dep")
            os.makedirs(os.path.join(dep, "src"))
            with open(os.path.join(dep, "dawn.toml"), "w") as f:
                f.write('schema = 1\nname = "dep"\nversion = "1.0.0"\n')
            with open(os.path.join(dep, "src", "lib.dawn"), "w") as f:
                f.write(DEP_LIB)
            manifest += '\n[deps]\ndep = "../dep"\n'
        self.root = os.path.join(work, "ren")
        self.src = os.path.join(self.root, "src")
        os.makedirs(self.src)
        with open(os.path.join(self.root, "dawn.toml"), "w") as f:
            f.write(manifest)
        self.texts = {}
        for base, text in files.items():
            self.put(base, text)

    def put(self, base, text):
        """Write a source file on disk, and remember it as the text edits read."""
        self.texts[base] = text
        with open(os.path.join(self.src, base), "w") as f:
            f.write(text)

    def uri(self, base):
        return "file://" + os.path.join(self.src, base)

    def base_of(self, uri):
        prefix = "file://" + self.src + "/"
        return uri[len(prefix):] if uri.startswith(prefix) else None

    def covered(self, base, rng):
        """Where an edit starts and the text it replaces, read from its start
        to its end on whichever line that is: an end on a later line covers
        the line break and shows as text that is not the old name."""
        a, b = rng["start"], rng["end"]
        text = self.texts[base]
        return "%d:%d" % (a["line"] + 1, a["character"] + 1), text[offset(text, a):offset(text, b)]

    def applied(self, reply):
        """The project's files with the edits of `reply` applied."""
        out = dict(self.texts)
        for uri, edits in reply["changes"].items():
            base = self.base_of(uri)
            text = out[base]
            spans = sorted(((offset(text, e["range"]["start"]), offset(text, e["range"]["end"]), e["newText"])
                            for e in edits), reverse=True)
            for lo, hi, new in spans:
                text = text[:lo] + new + text[hi:]
            out[base] = text
        return out

    def shown(self, reply):
        if isinstance(reply, dict) and "error" in reply:
            return "error: " + reply["error"].replace(self.src + "/", "")
        if isinstance(reply, dict) and "placeholder" in reply:
            r = reply["range"]
            return "range %d:%d-%d:%d %s" % (
                r["start"]["line"] + 1, r["start"]["character"] + 1,
                r["end"]["line"] + 1, r["end"]["character"] + 1, reply["placeholder"])
        if isinstance(reply, dict) and "changes" in reply:
            out = []
            for uri, edits in reply["changes"].items():
                base = self.base_of(uri)
                if base is None:
                    out.append("elsewhere:" + uri)
                    continue
                for e in edits:
                    at, old = self.covered(base, e["range"])
                    out.append("%s %s %s -> %s" % (base, at, old, e["newText"]))
            return sorted(out)
        return "unexpected reply: %r" % (reply,)


def want_of(want):
    return sorted(want) if isinstance(want, list) else want


# Each accepted rename's run is a compile of its own, so they run side by
# side while the session goes on; `settle` reads them in case order.
POOL = concurrent.futures.ThreadPoolExecutor(max_workers=4)


def check_runs(dawn, label, proj, reply, before, pending):
    """An accepted rename, applied to a copy of the project, must run and
    print what the project printed; queued on `pending`."""
    texts = proj.applied(reply)
    pending.append((label, before, POOL.submit(run_copy, dawn, proj, texts)))


def settle(pending):
    for label, before, fut in pending:
        after = fut.result()
        if after == before:
            ok("%s: the renamed project prints the same" % label)
        else:
            bad("%s: the renamed project prints the same" % label,
                "before %r\n      after  %r" % (before, after))
    del pending[:]


def ask(s, proj, base, needle, delta, new):
    params = {"textDocument": {"uri": proj.uri(base)},
              "position": position(proj.texts[base], needle, delta)}
    if new is None:
        return s.request("textDocument/prepareRename", params)
    params["newName"] = new
    return s.request("textDocument/rename", params)


def run_cases(s, proj, cases, dump, dawn, before, pending):
    for label, base, needle, delta, new, want in cases:
        reply = ask(s, proj, base, needle, delta, new)
        got = proj.shown(reply)
        if dump:
            print("%s: %r" % (label, got))
            continue
        if got == want_of(want):
            ok(label)
        else:
            bad(label, "want %r\n      got  %r" % (want, got))
        if before is not None and isinstance(reply, dict) and "changes" in reply:
            check_runs(dawn, label, proj, reply, before, pending)


def open_all(s, proj):
    for base in sorted(proj.texts):
        s.notify("textDocument/didOpen", {"textDocument": {
            "uri": proj.uri(base), "languageId": "dawn", "version": 1, "text": proj.texts[base]}})


def main_project(server, env, dump, dawn, applied):
    work = tempfile.mkdtemp(prefix="lsp-rename.")
    try:
        proj = Project(work)
        pending = []
        before = run_copy(dawn, proj, proj.texts) if applied else None
        s = Session(server, proj.root, env)
        try:
            caps = (s.caps or {}).get("capabilities", {})
            got = caps.get("renameProvider")
            if dump:
                print("renameProvider: %r" % got)
            elif got == {"prepareProvider": True}:
                ok("initialize declares renameProvider with prepareProvider")
            else:
                bad("initialize declares renameProvider with prepareProvider", "got %r" % got)
            open_all(s, proj)
            run_cases(s, proj, CASES, dump, dawn, before, pending)
            if dump:
                return
            # an edit whose range ends on the next line deletes the line break
            # and the next line's start; the comparison has to read the end line
            reply = ask(s, proj, "main.dawn", "scale(1, by", 2, "grow")
            if isinstance(reply, dict) and "changes" in reply:
                for edits in reply["changes"].values():
                    for e in edits:
                        e["range"]["end"]["line"] = e["range"]["start"]["line"] + 1
            label = "an edit range is read to its end line"
            if proj.shown(reply) != want_of(SCALE_TO_GROW):
                ok(label)
            else:
                bad(label, "an edit ending a line further down reads as the name it starts with")
        finally:
            s.close()
            settle(pending)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def defaults_project(server, env, dump, dawn, applied):
    work = tempfile.mkdtemp(prefix="lsp-rename-defaults.")
    try:
        proj = Project(work, {"main.dawn": DEFAULTS}, with_dep=False)
        pending = []
        before = run_copy(dawn, proj, proj.texts) if applied else None
        if before is not None and before != (0, "99\n"):
            bad("default argument: the project prints 99", "got %r" % (before,))
        s = Session(server, proj.root, env)
        try:
            open_all(s, proj)
            run_cases(s, proj, DEFAULT_CASES, dump, dawn, before, pending)
        finally:
            s.close()
            settle(pending)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def coverage_project(server, env, dump, dawn, applied):
    work = tempfile.mkdtemp(prefix="lsp-rename-coverage.")
    try:
        proj = Project(work, {"lib.dawn": COV_LIB, "main.dawn": COV_MAIN}, with_dep=False)
        pending = []
        before = run_copy(dawn, proj, proj.texts) if applied else None
        s = Session(server, proj.root, env)
        try:
            open_all(s, proj)
            run_cases(s, proj, COV_CASES, dump, dawn, before, pending)
        finally:
            s.close()
            settle(pending)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def watched(proj, base, kind):
    """A didChangeWatchedFiles notification: 1 created, 2 changed, 3 deleted."""
    return {"changes": [{"uri": proj.uri(base), "type": kind}]}


def disk_project(server, env, dump, dawn, applied, notify):
    """Only main.dawn is open. base.dawn gains a line on disk, lone.dawn is
    created beside it, and then `scale` is renamed. With `notify` the client
    reports both; without, it reports neither, and rename alone must notice."""
    how = "notified" if notify else "unreported"
    work = tempfile.mkdtemp(prefix="lsp-rename-disk.")
    try:
        proj = Project(work, {"base.dawn": DISK_BASE, "main.dawn": DISK_MAIN}, with_dep=False)
        pending = []
        s = Session(server, proj.root, env)
        try:
            s.notify("textDocument/didOpen", {"textDocument": {
                "uri": proj.uri("main.dawn"), "languageId": "dawn", "version": 1, "text": DISK_MAIN}})
            at = {"textDocument": {"uri": proj.uri("main.dawn")},
                  "position": position(DISK_MAIN, "scale(1", 0), "context": {"includeDeclaration": True}}
            s.request("textDocument/references", at)
            proj.put("base.dawn", DISK_PAD + DISK_BASE)
            if notify:
                s.notify("workspace/didChangeWatchedFiles", watched(proj, "base.dawn", 2))
                refs = s.request("textDocument/references", at)
                got = sorted("%s %d:%d" % (proj.base_of(r["uri"]), r["range"]["start"]["line"] + 1,
                                           r["range"]["start"]["character"] + 1) for r in refs or [])
                label = "files on disk (notified): references follows a module edited on disk"
                want = ["base.dawn 2:8", "main.dawn 3:45"]
                if dump:
                    print("%s: %r" % (label, got))
                elif got == want:
                    ok(label)
                else:
                    bad(label, "want %r\n      got  %r" % (want, got))
            proj.put("lone.dawn", DISK_LONE)
            if notify:
                s.notify("workspace/didChangeWatchedFiles", watched(proj, "lone.dawn", 1))
            before = run_copy(dawn, proj, proj.texts) if applied else None
            run_cases(s, proj, [
                ("files on disk (%s): rename reads the edited module and the created one" % how,
                 "main.dawn", "scale(1", 0, "grow", [
                     "base.dawn 2:8 scale -> grow", "lone.dawn 3:29 scale -> grow",
                     "main.dawn 3:45 scale -> grow"]),
            ], dump, dawn, before, pending)
        finally:
            s.close()
            settle(pending)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def project_of(label):
    """Which project's session holds the case `label`."""
    if label.startswith("default argument"):
        return "defaults"
    if label.startswith("files on disk"):
        return "disk"
    if label.startswith("coverage"):
        return "coverage"
    if label.startswith("untitled"):
        return "untitled"
    return "main"


UNTITLED = """use std/list

fn helper(n: Int) -> Int = n + 1

pub fn main() -> Unit !io = {
  let xs = list.reverse([1, 2, 3])
  if helper(xs[0]) > 0 { println("ok") }
}
"""


def untitled_project(server, env, dump):
    """A buffer with no file behind it (the Playground's) is its own rename
    boundary (docs/lsp-references-design.md R3.1): a local function is renamed
    across its uses inside the buffer, a std name is refused."""
    uri = "untitled:rename"
    work = tempfile.mkdtemp(prefix="lsp-rename-untitled.")
    try:
        s = Session(server, work, env)
        try:
            s.notify("textDocument/didOpen", {"textDocument": {
                "uri": uri, "languageId": "dawn", "version": 1, "text": UNTITLED}})

            def rename(needle, delta, new):
                params = {"textDocument": {"uri": uri}, "position": position(UNTITLED, needle, delta)}
                if new is None:
                    return s.request("textDocument/prepareRename", params)
                params["newName"] = new
                return s.request("textDocument/rename", params)

            reply = rename("helper(xs", 1, "bump")
            edits = (reply or {}).get("changes", {}).get(uri) if isinstance(reply, dict) else None
            label = "untitled: a local function is renamed across its uses in the buffer"
            if edits is not None and len(edits) == 2 and all(e["newText"] == "bump" for e in edits):
                ok(label)
            else:
                bad(label, "got %r" % (reply,))
            reply = rename("helper(xs", 1, None)
            label = "untitled: prepareRename answers the name's spelling"
            if isinstance(reply, dict) and reply.get("placeholder") == "helper":
                ok(label)
            else:
                bad(label, "got %r" % (reply,))
            for new in ("flip", None):
                reply = rename("list.reverse", 6, new)
                label = "untitled: a std name is refused (%s)" % ("rename" if new else "prepareRename")
                msg = reply.get("error", "") if isinstance(reply, dict) else ""
                if "declared outside this project's sources" in msg:
                    ok(label)
                else:
                    bad(label, "got %r" % (reply,))
        finally:
            s.close()
    finally:
        shutil.rmtree(work, ignore_errors=True)


def contract(server, env, dump=False, applied=True, only=None, dawn=None):
    """Every case against `server`, or the cases of project `only`. `applied`
    also runs each accepted rename's result; a mutant run skips that and
    every other project, since its owner is one edit set or refusal."""
    if dawn is None:
        dawn = os.path.join(ROOT, "bin", "dawn")
    if only in (None, "main"):
        main_project(server, env, dump, dawn, applied)
    if only in (None, "defaults"):
        defaults_project(server, env, dump, dawn, applied)
    if only in (None, "coverage"):
        coverage_project(server, env, dump, dawn, applied)
    if only in (None, "untitled"):
        untitled_project(server, env, dump)
    if only in (None, "disk"):
        disk_project(server, env, dump, dawn, applied, True)
        disk_project(server, env, dump, dawn, applied, False)


# ---- mutants ---------------------------------------------------------------
#
# Each breaks one decision this contract exists for and must turn its owning
# case red. The anchors are in lsp-rename/mutate.py, where the preflight
# proves them before any build; this is (mutant, owner).

MUTATE = os.path.join(ROOT, "scripts", "lsp-rename", "mutate.py")

MUTANTS = [
    ('case-class-unchecked', 'case class: a value\'s new name is lower-case'),
    ('resolutions-unchecked', 'shadowing: a builtin the module calls'),
    ('diagnostics-unchecked', 'module alias: one namespace with functions'),
    ('puns-not-spelled-out', 'record pun, field side: spelled out where it puns'),
    ('as-names-renamed', 'selective import: the declaration\'s name, not the `as` name'),
    ('doc-links-skipped', 'importers: a public function from a call'),
    ('dependencies-renamed', '[deps]: a dependency\'s function'),
    ('defaults-unread', 'default argument: a call in a default follows its declaration'),
    ('disk-unread', 'files on disk (unreported): rename reads the edited module and the created one'),
    ('tree-not-rewalked', 'files on disk (unreported): rename reads the edited module and the created one'),
    ('watch-ignored', 'files on disk (notified): references follows a module edited on disk'),
    ('names-ascii-only', 'coverage: a name with a non-ASCII letter'),
    ('as-name-by-spelling', 'coverage: a qualified call beside an `as` import of its spelling'),
    ('const-alias-unrenamed', 'coverage: a constant\'s `as` name from its use'),
    ('projection-subject-skipped', 'coverage: a type parameter a projection names'),
    ('effect-binding-skipped', 'coverage: an effect an associated effect binds'),
    ('example-title-skipped', 'coverage: a test\'s title and a link inside a fence'),
    ('trait-default-params-skipped', 'coverage: a parameter of a trait\'s default method'),
    ('qualified-member-by-length', 'coverage: a qualified type with a blank after the dot'),
    ('binders-read-comments', 'coverage: a comment in a parameter list is no binder'),
    ('untitled-outside-renamed', 'untitled: a std name is refused (rename)'),
    ('link-owner-skipped', 'coverage: the owner of a doc link\'s member'),
    ('fences-by-prefix', 'coverage: a test\'s title and a link inside a fence'),
]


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
    build_env = dict(env)
    build_env.setdefault("DAWN_STD", os.path.join(ROOT, "std"))
    build_env.setdefault("JDK_JAVA_OPTIONS", "-XX:TieredStopAtLevel=1")
    cmd_prefix = [
        head_java, "-XX:-UsePerfData", "-Xss512m", "-Xmx2g",
        "-XX:+UseSerialGC", "-XX:TieredStopAtLevel=1", "-jar", head_jar,
    ]
    return cmd_prefix, build_env


def build_mutant(builder, work, name, stop):
    if stop.is_set():
        return None, None
    cmd_prefix, build_env = builder
    d = os.path.join(work, name)
    os.makedirs(d)
    shutil.copytree(os.path.join(ROOT, "selfhost"), os.path.join(d, "selfhost"),
                    ignore=shutil.ignore_patterns("build", ".dawn"))
    os.symlink(os.path.join(ROOT, "packages"), os.path.join(d, "packages"))
    os.symlink(os.path.join(ROOT, "compiler-plan"), os.path.join(d, "compiler-plan"))
    subprocess.run([sys.executable, MUTATE, name, d], check=True)
    if stop.is_set():
        return None, None
    jar = os.path.join(d, "compiler.jar")
    proc = subprocess.Popen(
        [*cmd_prefix, "build", os.path.join(d, "selfhost"), "-o", jar],
        env=build_env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, start_new_session=True,
    )
    with _ACTIVE_LOCK:
        _ACTIVE_PROCS.add(proc)
    try:
        out, _ = proc.communicate(timeout=300)
    except BaseException:
        _kill_process_group(proc)
        raise
    finally:
        with _ACTIVE_LOCK:
            _ACTIVE_PROCS.discard(proc)
    if proc.returncode != 0:
        if stop.is_set():
            return None, None
        sys.stderr.write(out)
        raise RuntimeError("%s: mutant did not compile" % name)
    return d, ["java", "-XX:-UsePerfData", "-Xss512m", "-Xmx2g", "-jar", jar, "lsp"]


def build_native_mutant(dawnc, work, name, stop, workers):
    if stop.is_set():
        return None, None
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
        proc = subprocess.Popen(
            step_cmd, env=build_env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, start_new_session=True,
        )
        with _ACTIVE_LOCK:
            _ACTIVE_PROCS.add(proc)
        try:
            out, _ = proc.communicate(timeout=300)
        except BaseException:
            _kill_process_group(proc)
            raise
        finally:
            with _ACTIVE_LOCK:
                _ACTIVE_PROCS.discard(proc)
        if proc.returncode != 0:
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
        std_dir = os.path.join(ROOT, "std")
        if not os.environ.get("DAWN_STD") and os.path.isdir(std_dir):
            os.environ["DAWN_STD"] = std_dir
        return dump, mutants, resolved, [resolved, "lsp"]
    dawn = os.path.join(ROOT, "bin", "dawn")
    return dump, mutants, None, server or [dawn, "lsp"]


def main():
    try:
        dump, mutants, dawnc, server = parse_args(sys.argv[1:])
    except ValueError as exc:
        print("lsp-rename: %s" % exc, file=sys.stderr)
        return 2
    dawn = os.path.join(ROOT, "bin", "dawn")
    run_dawn = dawnc or dawn
    env = dict(os.environ)
    env.setdefault("DAWN_STD", os.path.join(ROOT, "std"))
    if dump:
        contract(server, env, dump=True, applied=False, dawn=run_dawn)
        return 0
    contract(server, env, dawn=run_dawn)
    if failures:
        print("\nlsp-rename: %d assertion(s) failed" % len(failures), file=sys.stderr)
        return 1
    print("\nlsp-rename: positive OK")
    if not mutants:
        return 0
    builder = None if dawnc else warm_builder(dawn)
    workers = detect_jobs(len(MUTANTS))
    work = tempfile.mkdtemp(prefix="lsp-rename-mutants.")
    stop = threading.Event()
    # With C1-only SerialGC builds, 4 concurrent builders fit comfortably on
    # a 4-vCPU runner while tested LSP servers keep their unmodified flags.
    builds = concurrent.futures.ThreadPoolExecutor(max_workers=workers)
    try:
        if dawnc:
            built = [(name, owner, builds.submit(build_native_mutant, dawnc, work, name, stop, workers))
                     for name, owner in MUTANTS]
        else:
            built = [(name, owner, builds.submit(build_mutant, builder, work, name, stop))
                     for name, owner in MUTANTS]
        for name, owner, fut in built:
            d, cmd = fut.result()
            print("PASS  %s mutant compiles" % name)
            del failures[:]
            contract(cmd, env, applied=False, only=project_of(owner), dawn=run_dawn)
            shutil.rmtree(d, ignore_errors=True)
            if owner not in failures:
                print("lsp-rename: %s mutant left '%s' green (red: %r)"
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
        builds.shutdown(wait=True, cancel_futures=True)
        shutil.rmtree(work, ignore_errors=True)
    print("\nlsp-rename: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
