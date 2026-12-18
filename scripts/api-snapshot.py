#!/usr/bin/env python3
"""One machine-readable snapshot of everything this tree publishes as public API.

`dawn doc` already knows the answer -- it renders every public signature with
its effect row (`selfhost/src/doc.dawn`, `sig_render` in
`selfhost/src/check/types.dawn`) and it is deterministic. What was missing is a
single file per release holding *all* of it, so that two releases can be
compared by a machine instead of by a reader. `scripts/api-diff.py` consumes
this file; the release workflow publishes it beside the jar.

What goes in, and why the shape is ours rather than `dawn doc`'s:

  * one entry per unit -- `std` plus every directory under `packages/` -- so
    the stdlib and the packages are compared by the same code. A package's
    entry carries the version its `dawn.toml` declares; the file as a whole
    carries the toolchain VERSION.
  * a package's unit holds its own modules and nothing else, and `dawn doc`
    is what keeps it that way: it publishes only the modules its loader read
    from the target's own tree, never the `[deps]` ones the `use` closure
    reached (docs/doc-comments-design.md). This script used to drop those
    itself, by the package's `src/**/*.dawn` file names, which was a second
    opinion about what the loader already knew; a dependency's module is in
    its own unit, once, so one change in json2 is reported once.
  * builtins and prelude traits become synthetic modules (`<builtins>/io`,
    `<prelude>`). `dawn doc --stdlib` returns them outside `modules`, and they
    are surface too: `println` is as public as anything in `std/list`, and a
    builtin acquiring an effect is precisely the change this whole line of
    work exists to show. The angle brackets cannot collide with a module path.
  * doc comments are dropped, and with them each doc's `links` (the
    `[`name`]` references `dawn doc` resolved in it, spec 1.2). This is an API
    snapshot, not a documentation archive: prose churns every release, it
    would dominate both the file size and any diff of two files, and
    `api-diff.py` deliberately never reads it. A link is part of the prose it
    sits in, so it goes where the prose goes. So are a declaration's
    `examples` (the bodies of the tests named by it, spec 3.4): what an
    example shows is documentation, and a body edit is not an API change.
  * a builtin's `comptime` flag ("ok" / "refused") is kept. Whether a `const`
    may call a builtin is part of what a program can rely on, and spec 7.2
    sends readers to that flag rather than listing the names, so it is surface
    in the same sense a signature is. Only builtins carry it (doc.dawn,
    `comptime_field`); `api-diff.py` compares signatures and does not read it.
  * a trait's `captureContract` is kept verbatim, like its method signatures.
    It describes the caller's type contract, not documentation prose.

Unknown keys are an error, not a silent drop. If `dawn doc` grows a field --
another kind of declaration, another attribute on a signature -- a snapshot
that quietly ignored it would keep passing while the surface it claims to
cover stopped being covered. That failure mode is invisible from the outside,
so the script refuses instead.

    scripts/api-snapshot.py [-o FILE] [--dawn CMD | --dawnc PATH] [--root DIR]
                           [--java-signatures TARGET=MANIFEST ...]

`--dawn` takes a whole command line. Releases use the native artifact they
just built, with `--java-signatures packages/web-jvm=MANIFEST` supplying the
locked raw class data to that target alone. Targets are exact root-relative
package directories; manifest paths are relative to the caller's directory.
The JVM command remains available as an explicit comparison oracle.
"""

import argparse
import glob
import json
import os

# JVM CLI regression oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
import shlex
import subprocess
import sys

from native_driver_contract import verify_native_dawnc

SCHEMA = 1

# Every key each level of `dawn doc` output may carry, and which of them this
# snapshot keeps. Anything outside the union is a surface this file would be
# blind to, and the script stops rather than pretend otherwise.
DOC_KEYS = {"modules", "groups", "traits"}
# `links` rides beside every `doc` and is dropped with it (DOC_ONLY); so do
# `examples`, which a pub fn, type, constructor, const, trait or effect carries
# when a test is named by it.
MODULE_KEYS = {"path", "doc", "links", "fns", "types", "consts", "traits", "effects", "impls"}
ENTRY_KEYS = {
    "fns": {"name", "sig", "comptime", "doc", "links", "examples"},
    "consts": {"name", "type", "doc", "links", "examples"},
    "types": {"name", "record", "typeParams", "ctors", "doc", "links", "examples"},
    "traits": {"name", "typeParam", "captureContract", "assoc", "effectAssoc", "methods", "doc", "links", "examples"},
    "effects": {"name", "ops", "doc", "links", "examples"},
}
CTOR_KEYS = {"name", "fields", "doc", "links", "examples"}
FIELD_KEYS = {"name", "type", "doc", "links"}
ASSOC_KEYS = {"name", "doc", "links"}
EFFECT_ASSOC_KEYS = {"name", "default", "doc", "links"}
METHOD_KEYS = {"name", "sig", "hasDefault", "doc", "links"}
OP_KEYS = {"name", "sig", "doc", "links"}
DOC_ONLY = {"doc", "links", "examples"}
GROUP_KEYS = {"name", "fns"}

KINDS = ("fns", "types", "consts", "traits", "effects")


class SnapshotError(Exception):
    """The tree, or `dawn doc`, said something this script will not guess at."""


def check_keys(obj: dict, allowed: set, where: str) -> None:
    unknown = sorted(set(obj) - allowed)
    if unknown:
        raise SnapshotError(f"{where}: unknown key(s) from dawn doc: {', '.join(unknown)}")


def strip_doc(obj: dict, allowed: set, where: str) -> dict:
    check_keys(obj, allowed, where)
    return {k: v for k, v in obj.items() if k not in DOC_ONLY}


def assoc_name(assoc, where: str) -> str:
    if isinstance(assoc, str):
        return assoc
    if isinstance(assoc, dict):
        name = strip_doc(assoc, ASSOC_KEYS, where).get("name")
        if isinstance(name, str):
            return name
    raise SnapshotError(f"{where}: an associated type has no name")


def clean_entry(kind: str, entry: dict, where: str) -> dict:
    out = strip_doc(entry, ENTRY_KEYS[kind], where)
    name = out.get("name")
    if not isinstance(name, str):
        raise SnapshotError(f"{where}: a {kind} entry has no name")
    at = f"{where}: {kind[:-1]} {name!r}"
    if kind == "types":
        ctors = []
        for ctor in out.get("ctors", []):
            ctor = strip_doc(ctor, CTOR_KEYS, at)
            ctor["fields"] = [strip_doc(f, FIELD_KEYS, at) for f in ctor.get("fields", [])]
            ctors.append(ctor)
        out["ctors"] = ctors
    elif kind == "traits":
        # `assoc` has two spellings in `dawn doc`: a module's traits carry
        # `{"name": ..., "doc": ...}` (doc.dawn:357-364) and the prelude's
        # carry the bare name (doc.dawn:757-760). The only thing the object
        # form adds is the doc this snapshot drops, so both become the name.
        out["assoc"] = [assoc_name(a, at) for a in out.get("assoc", [])]
        if "effectAssoc" in out:
            out["effectAssoc"] = [
                strip_doc(a, EFFECT_ASSOC_KEYS, at) for a in out["effectAssoc"]
            ]
        out["methods"] = [strip_doc(m, METHOD_KEYS, at) for m in out.get("methods", [])]
    elif kind == "effects":
        out["ops"] = [strip_doc(o, OP_KEYS, at) for o in out.get("ops", [])]
    return out


def clean_module(module: dict, path: str, where: str) -> dict:
    out = {"path": path}
    for kind in KINDS:
        out[kind] = [clean_entry(kind, e, f"{where} {path}") for e in module.get(kind, [])]
    out["impls"] = sorted(module.get("impls", []))
    return out


def normalize(doc: dict, where: str) -> list:
    """`dawn doc` output as this snapshot's uniform module list."""
    check_keys(doc, DOC_KEYS, where)
    modules = []
    for module in doc.get("modules", []):
        check_keys(module, MODULE_KEYS, where)
        path = module.get("path")
        if not isinstance(path, str):
            raise SnapshotError(f"{where}: a module has no path")
        modules.append(clean_module(module, path, where))
    for group in doc.get("groups", []):
        check_keys(group, GROUP_KEYS, where)
        modules.append(clean_module({"fns": group["fns"]}, f"<builtins>/{group['name']}", where))
    if doc.get("traits"):
        modules.append(clean_module({"traits": doc["traits"]}, "<prelude>", where))
    modules.sort(key=lambda m: m["path"])
    return modules


def run_doc(dawn: list, args: list, root: str) -> dict:
    cmd = dawn + ["doc"] + args
    proc = subprocess.run(cmd, capture_output=True, text=True, cwd=root)
    if proc.returncode != 0:
        raise SnapshotError(
            f"{' '.join(cmd)} exited {proc.returncode}\n{proc.stderr.strip()}"
        )
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise SnapshotError(f"{' '.join(cmd)} did not print JSON: {exc}") from exc


def manifest(path: str) -> dict:
    """`name` and `version` from a package manifest's root table.

    Deliberately not a TOML parser and deliberately not a regex over the whole
    file: `[deps]` entries are `key = "value"` too, and reading a name out of
    the wrong table is the kind of mistake that produces a plausible snapshot.
    """
    fields = {}
    section = ""
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("["):
                section = line
                continue
            if section or "=" not in line:
                continue
            key, _, value = line.partition("=")
            fields[key.strip()] = value.strip().strip('"')
    for key in ("name", "version"):
        if key not in fields:
            raise SnapshotError(f"{path}: root table declares no {key}")
    return fields


def toolchain_version(root: str) -> str:
    path = os.path.join(root, "selfhost", "src", "version.dawn")
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            if line.startswith("pub const VERSION"):
                return line.split('"')[1]
    raise SnapshotError(f"{path}: no VERSION declaration")


def java_signature_inputs(specs: list) -> dict:
    """Explicit per-target inputs, resolved before changing the doc cwd."""
    inputs = {}
    for spec in specs:
        target, separator, path = spec.partition("=")
        if not separator or not target or not path:
            raise SnapshotError("--java-signatures needs TARGET=MANIFEST")
        if target in inputs:
            raise SnapshotError(f"duplicate Java metadata target: {target}")
        # Preserve link/.. components for the native metadata path checks.
        inputs[target] = path if os.path.isabs(path) else os.path.join(os.getcwd(), path)
    return inputs


def snapshot(root: str, dawn: list, java_signatures=None) -> dict:
    java_signatures = {} if java_signatures is None else java_signatures
    packages = sorted(glob.glob(os.path.join(root, "packages", "*", "dawn.toml")))
    targets = {os.path.relpath(os.path.dirname(path), root) for path in packages}
    unknown = sorted(set(java_signatures) - targets)
    if unknown:
        raise SnapshotError(f"unknown Java metadata target(s): {', '.join(unknown)}")
    units = {
        "std": {
            "version": toolchain_version(root),
            "modules": normalize(run_doc(dawn, ["--stdlib"], root), "std"),
        }
    }
    for manifest_path in packages:
        pkg = os.path.dirname(manifest_path)
        rel = os.path.relpath(pkg, root)
        fields = manifest(manifest_path)
        name = fields["name"]
        if name in units:
            raise SnapshotError(f"{rel}: unit name {name!r} is already taken")
        args = [rel]
        if rel in java_signatures:
            args = ["--java-signatures", java_signatures[rel], rel]
        modules = normalize(run_doc(dawn, args, root), name)
        if not modules:
            raise SnapshotError(f"{rel}: dawn doc published no modules")
        units[name] = {
            "version": fields["version"],
            "modules": modules,
        }
    return {"schema": SCHEMA, "toolchain": units["std"]["version"], "units": units}


CLEAN_DOC = {
    "modules": [{
        "path": "m",
        "doc": "prose that must not reach the snapshot",
        "fns": [{"name": "f", "sig": "fn f() -> Int !io", "doc": "see [`g`]",
                 "links": [{"text": "g", "target": {"module": "m", "name": "g", "kind": "fn"}}],
                 "examples": ["assert f() == 1"]}],
        "types": [{"name": "T", "record": True, "typeParams": [], "doc": "prose",
                   "examples": ["let t = T { a = 1 }"],
                   "ctors": [{"name": "T", "doc": "prose", "examples": ["assert T { a = 1 } == T { a = 1 }"],
                              "fields": [{"name": "a", "type": "Int", "doc": None}]}]}],
        "traits": [{"name": "Tr", "typeParam": "W", "captureContract": "trait Tr[W: ^{c}, ^c]",
                    "assoc": [{"name": "It", "doc": None}],
                    "methods": [{"name": "go", "sig": "fn go[W: Tr](w: W) -> W",
                                 "hasDefault": False, "doc": "prose"}]}],
        "impls": ["Show[T]"],
    }],
    "groups": [{"name": "io", "fns": [{"name": "println",
                                       "sig": "fn println(s: String) -> Unit !io"},
                                      {"name": "args", "sig": "fn args() -> List[String] !io",
                                       "comptime": "refused", "doc": "prose"}]}],
    "traits": [{"name": "Eq", "typeParam": "T", "assoc": ["Item"],
                "methods": [{"name": "eq", "sig": "fn eq[T: Eq](a: T, b: T) -> Bool",
                             "hasDefault": False}]}],
}


def input_self_test() -> None:
    """Exercise the command boundary with fixed data, without a compiler build."""
    import tempfile
    from pathlib import Path
    from types import SimpleNamespace
    from unittest.mock import patch

    with tempfile.TemporaryDirectory(prefix="api-snapshot-") as directory:
        root = Path(directory)
        (root / "selfhost/src").mkdir(parents=True)
        (root / "selfhost/src/version.dawn").write_text('pub const VERSION = "1.2.3"\n')
        for target, name in (("plain", "plain7"), ("web-jvm", "web_jvm2")):
            package = root / "packages" / target
            package.mkdir(parents=True)
            (package / "dawn.toml").write_text(f'name = "{name}"\nversion = "2.0.0"\n')
        # A space and an equals sign must remain one opaque path argument.
        spelling = "class data/manifest=21.json"
        inputs = java_signature_inputs(["packages/web-jvm=" + spelling])
        expected_manifest = os.path.join(os.getcwd(), spelling)
        assert inputs == {"packages/web-jvm": expected_manifest}
        for path in ("class-link/../manifest.json", "/class-link/../manifest.json"):
            expected = path if path.startswith("/") else os.getcwd() + "/" + path
            assert java_signature_inputs(["packages/web-jvm=" + path]) == {
                "packages/web-jvm": expected}, "metadata path spelling was normalized"
        calls = []

        def doc_command(cmd, *, capture_output, text, cwd):
            assert capture_output and text and cwd == str(root)
            calls.append(cmd)
            if cmd[-1] == "packages/web-jvm" and cmd[2:-1] != [
                    "--java-signatures", expected_manifest]:
                return SimpleNamespace(returncode=2, stdout="", stderr="missing Java metadata")
            return SimpleNamespace(returncode=0, stdout=json.dumps(CLEAN_DOC), stderr="")

        with patch.object(subprocess, "run", doc_command):
            result = snapshot(str(root), ["native-artifact"], inputs)
            assert set(result["units"]) == {"std", "plain7", "web_jvm2"}, "incomplete package inventory"
            assert calls == [
                ["native-artifact", "doc", "--stdlib"],
                ["native-artifact", "doc", "packages/plain"],
                ["native-artifact", "doc", "--java-signatures", expected_manifest,
                 "packages/web-jvm"],
            ], calls
            repeated = java_signature_inputs([
                "packages/plain=" + spelling, "packages/web-jvm=" + spelling])
            calls.clear()
            assert snapshot(str(root), ["native-artifact"], repeated) == result
            assert calls[1] == ["native-artifact", "doc", "--java-signatures",
                                expected_manifest, "packages/plain"]
            try:
                snapshot(str(root), ["native-artifact"])
            except SnapshotError as exc:
                assert "missing Java metadata" in str(exc)
            else:
                raise AssertionError("missing metadata or a skipped web-jvm was accepted")
            for spec in ("std=x", "--stdlib=x", "packages/absent=x", "web_jvm2=x"):
                calls.clear()
                try:
                    snapshot(str(root), ["native-artifact"], java_signature_inputs([spec]))
                except SnapshotError as exc:
                    assert "unknown Java metadata target" in str(exc) and not calls
                else:
                    raise AssertionError("unknown metadata target was accepted: " + spec)
        for specs in (["packages/web-jvm"], ["=x"], ["packages/web-jvm="],
                      ["packages/web-jvm=x", "packages/web-jvm=y"]):
            try:
                java_signature_inputs(specs)
            except SnapshotError:
                pass
            else:
                raise AssertionError("invalid metadata arguments were accepted: " + repr(specs))


def self_test(verbose: bool = True) -> int:
    """The unknown-key guard has to be seen refusing something.

    Its whole job is to fail on a `dawn doc` this script has never seen, which
    is a shape nobody can produce on purpose today. Without these it is a
    branch that has never once been taken, and one of those is indistinguishable
    from a branch that cannot be taken.
    """
    failures = []
    modules = normalize(CLEAN_DOC, "control")
    paths = [m["path"] for m in modules]
    for want, why in (
        (paths == ["<builtins>/io", "<prelude>", "m"], f"unexpected modules {paths}"),
        ("doc" not in json.dumps(modules), "a doc comment survived into the snapshot"),
        ("links" not in json.dumps(modules), "a doc's links survived into the snapshot"),
        ("examples" not in json.dumps(modules), "a declaration's examples survived into the snapshot"),
        (modules[2]["traits"][0]["assoc"] == ["It"], "the object assoc form was not flattened"),
        (modules[2]["traits"][0].get("captureContract") == "trait Tr[W: ^{c}, ^c]",
         "a trait capture contract was not preserved"),
        (modules[1]["traits"][0]["assoc"] == ["Item"], "the string assoc form was not kept"),
        (modules[0]["fns"][1].get("comptime") == "refused", "a builtin's comptime flag was not kept"),
    ):
        if not want:
            failures.append(why)

    def mutate(path, mutation):
        doc = json.loads(json.dumps(CLEAN_DOC))
        node = doc
        for step in path:
            node = node[step]
        mutation(node)
        return doc

    mutants = (
        ("an unknown key at the top level",
         mutate([], lambda d: d.update({"macros": []}))),
        ("an unknown key on a module",
         mutate(["modules", 0], lambda m: m.update({"aliases": []}))),
        ("an unknown key on a function",
         mutate(["modules", 0, "fns", 0], lambda f: f.update({"inline": True}))),
        ("an unknown key on a constructor field",
         mutate(["modules", 0, "types", 0, "ctors", 0, "fields", 0],
                lambda f: f.update({"mutable": True}))),
        ("a module with no path",
         mutate(["modules", 0], lambda m: m.pop("path"))),
        ("a function with no name",
         mutate(["modules", 0, "fns", 0], lambda f: f.pop("name"))),
        ("an associated type that is neither a name nor an object",
         mutate(["modules", 0, "traits", 0], lambda t: t.update({"assoc": [7]}))),
    )
    for label, doc in mutants:
        try:
            normalize(doc, "mutant")
        except SnapshotError:
            if verbose:
                print(f"  refused: {label}")
        else:
            failures.append(f"mutant not caught: {label}")

    try:
        input_self_test()
    except (AssertionError, SnapshotError) as exc:
        failures.append(f"snapshot input contract: {exc}")

    if failures:
        for f in failures:
            print(f"SELFTEST FAIL: {f}", file=sys.stderr)
        return 1
    print(f"selftest: {len(mutants)} mutant(s) refused; shape, target inputs and complete inventory accepted")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("-o", "--out", help="write here instead of stdout")
    ap.add_argument("--self-test", action="store_true",
                    help="run the shape and target-input contracts and stop")
    ap.add_argument("--dawn", default=None,
                    help="the toolchain command line (default: ./bin/dawn)")
    ap.add_argument("--dawnc", default=None,
                    help="path to native ELF dawnc binary (also DAWNC_BIN)")
    ap.add_argument("--root", default=os.path.join(os.path.dirname(__file__), ".."),
                    help="repository root (default: the one holding this script)")
    ap.add_argument("--java-signatures", action="append", default=[], metavar="TARGET=MANIFEST",
                    help="pass raw Java metadata to this package directory (repeatable)")
    args = ap.parse_args()
    if args.self_test:
        return self_test()

    dawnc = ""
    if args.dawnc is not None:
        if not args.dawnc:
            print("error: --dawnc requires a non-empty path", file=sys.stderr)
            return 2
        dawnc = args.dawnc
    elif args.dawn is None:
        dawnc = os.environ.get("DAWNC_BIN", "")
    if dawnc:
        if args.dawn is not None:
            print("error: --dawnc cannot be combined with --dawn", file=sys.stderr)
            return 2
        try:
            dawnc, _banner = verify_native_dawnc(dawnc)
        except ValueError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2
        os.environ.pop("DAWN_SEED_CHAIN", None)
        os.environ.pop("DAWN_SEED", None)
        dawn_cmd = [dawnc]
    else:
        dawn_cmd = shlex.split(args.dawn if args.dawn is not None else "./bin/dawn")

    root = os.path.abspath(args.root)
    try:
        snap = snapshot(root, dawn_cmd, java_signature_inputs(args.java_signatures))
    except SnapshotError as exc:
        print(f"api-snapshot: {exc}", file=sys.stderr)
        return 1

    text = json.dumps(snap, indent=1, sort_keys=True, ensure_ascii=False) + "\n"
    if args.out:
        with open(args.out, "w", encoding="utf-8") as fh:
            fh.write(text)
        modules = sum(len(u["modules"]) for u in snap["units"].values())
        print(f"OK: {len(snap['units'])} unit(s), {modules} module(s), "
              f"{len(text)} bytes -> {args.out}")
    else:
        sys.stdout.write(text)
        return 0  # stdout is the snapshot; keep the self-test's chatter out of it
    return self_test(verbose=False)


if __name__ == "__main__":
    sys.exit(main())
