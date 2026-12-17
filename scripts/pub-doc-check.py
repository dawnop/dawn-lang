#!/usr/bin/env python3
"""Every top-level public declaration of std and of packages/* has a `##` doc.

    scripts/pub-doc-check.py                        # run ./bin/dawn doc, then check
    scripts/pub-doc-check.py --dawnc PATH \\
        [--java-signatures TARGET=MANIFEST ...]     # run native dawnc doc directly
    scripts/pub-doc-check.py --json L=F ...         # check dumps already on disk
    scripts/pub-doc-check.py --self-test

`dawn doc` already says which declarations are undocumented: a pub fn, type,
const, trait or effect with no `##` block directly above it is written with
`"doc": null`. Nothing read that field. std reached 100% by discipline alone
and packages/* sat at 96.5% (22 undocumented, research-doc-comments-report
2026-10-03 section 1.5), so the rule existed and nothing held it. This holds
it: one null `doc` on a top-level public declaration fails the run, and the
message lists each one as `<package>/<module>.<name>`.

## Why a script reading the JSON, and not a compiler lint

In Dawn a lint inside the compiler is a compile error: there is no warning
tier. `dawn run` on a draft would then refuse a file for a missing comment,
and every language with tiered diagnostics ships `missing_docs` off or as a
warning for that reason. The rule belongs to the published surface, and the
published surface is what `dawn doc` writes, so the check reads exactly that.

## What is checked, and what is not

  * Top-level pub declarations only. Members (constructors, trait methods,
    effect operations, associated types) are not checked yet; the doc
    comment ruling defers them to after the D2 rendering work.
  * selfhost/, compiler-plan/, site/ are not checked. Their `pub` is
    package-internal API (selfhost sits at 57%), and forcing a sentence onto
    each would buy filler, not documentation.
  * Module docs are not required of packages. Their modules open with the
    `#` header comment CLAUDE.md asks of every file (why the file exists),
    and only 6 of 39 package modules also open with a `##` module doc, so a
    required module doc would be a second header paragraph on 33 files
    written to satisfy a gate. std's module docs are held by the test in
    selfhost/src/doc.dawn, not here.
  * Every module in a dump is checked. `dawn doc` publishes only the
    target's own modules, never the `[deps]` ones its `use` closure reached
    (docs/doc-comments-design.md), so a dependency's gap is reported once,
    under the package that owns it. This script used to drop those modules
    itself, by the file names under each package's src/.

Cost: eleven `dawn doc` runs, up to four at once, on a toolchain already
built. The measured wall clock is in the comment above the step in gates.yml.
"""

import argparse
import concurrent.futures
import json
import os

# JVM CLI regression oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
import shlex
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KINDS = ("fns", "types", "consts", "traits", "effects")
# Each `dawn doc` is a JVM that type-checks std plus one package and exits in
# about two seconds, so most of its CPU is the C2 compiler warming code it
# never gets to use: tileir measured 9.3s of CPU for 3.3s of wall clock with
# bin/dawn's flags, 3.4s of CPU for the same wall clock at C1 only. C1 is set
# here and not in bin/dawn, whose header gives the reasons it stays out of
# the default (10% slower at selfhost scale, an unverified -Xss interaction);
# neither applies to a dump this script parses and rejects if it is not JSON.
# Concurrency is capped because eleven 2g-heap JVMs at once on a 16-core,
# 15GB machine took 87s where one after another took 28s.
JVM_OPTS = "-Xss512m -Xmx2g -XX:+UseSerialGC -XX:TieredStopAtLevel=1"
JOBS = min(4, os.cpu_count() or 1)


def missing(label, dump):
    """`label/module.name` for every top-level pub declaration without a doc."""
    found = []
    modules = dump.get("modules")
    if not isinstance(modules, list):
        raise ValueError(f"{label}: no `modules` list in the dump")
    for m in modules:
        path = m["path"]
        for kind in KINDS:
            if kind not in m:
                raise ValueError(f"{label}/{path}: no `{kind}` list in the dump")
            for decl in m[kind]:
                if decl.get("doc") is None:
                    # std's module paths already read `std/gpu`
                    where = path if path.startswith(label + "/") else f"{label}/{path}"
                    found.append(f"{where}.{decl['name']}")
    return found


def packages(root=ROOT):
    base = os.path.join(root, "packages")
    return sorted(
        d for d in os.listdir(base)
        if os.path.isfile(os.path.join(base, d, "dawn.toml"))
    )


def java_signature_inputs(specs, valid_targets):
    """Parse --java-signatures TARGET=MANIFEST specs before changing cwd."""
    inputs = {}
    for spec in specs:
        target, sep, path = spec.partition("=")
        if not sep or not target or not path:
            raise ValueError("--java-signatures needs TARGET=MANIFEST")
        if target in inputs:
            raise ValueError(f"duplicate Java metadata target: {target}")
        inputs[target] = path if os.path.isabs(path) else os.path.join(os.getcwd(), path)
    unknown = sorted(set(inputs) - set(valid_targets))
    if unknown:
        raise ValueError(f"unknown Java metadata target(s): {', '.join(unknown)}")
    return inputs


def run_doc(args, *, root=ROOT, dawnc=None):
    if dawnc is not None:
        cmd = [dawnc, "doc", *args]
        env = dict(os.environ)
        env.pop("DAWN_SEED_CHAIN", None)
        std_dir = os.path.join(root, "std")
        if not env.get("DAWN_STD") and os.path.isdir(std_dir):
            env["DAWN_STD"] = std_dir
    else:
        cmd = [os.path.join(root, "bin", "dawn"), "doc", *args]
        env = {**os.environ, "DAWN_JVM_OPTS": os.environ.get("DAWN_JVM_OPTS", JVM_OPTS)}
    p = subprocess.run(cmd, cwd=root, capture_output=True, text=True, env=env)
    if p.returncode != 0:
        raise RuntimeError(
            f"`{' '.join(cmd)}` exited {p.returncode}:\n{p.stderr}")
    return json.loads(p.stdout)


def check(jobs, workers=JOBS):
    """jobs: (label, thunk producing the dump)."""
    failures = []
    workers = max(1, min(len(jobs), workers))
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [(label, ex.submit(thunk)) for label, thunk in jobs]
        for label, fut in futs:
            failures += missing(label, fut.result())
    return failures


def report(failures, n):
    if failures:
        print(f"FAIL {len(failures)} top-level pub declaration(s) without a `##` doc:")
        for f in failures:
            print(f"  {f}")
        print("Write a `##` block directly above each (see docs/spec.md on doc comments).")
        return 1
    print(f"ok: every top-level pub declaration in {n} doc dump(s) is documented")
    return 0


def self_test():
    documented = {"modules": [{
        "path": "m", "fns": [{"name": "f", "doc": "F."}], "types": [],
        "consts": [{"name": "C", "doc": "C."}], "traits": [], "effects": [],
    }]}
    bare = {"modules": [
        {"path": "m", "fns": [{"name": "f", "doc": None}, {"name": "g", "doc": "G."}],
         "types": [{"name": "T", "doc": None}], "consts": [], "traits": [],
         "effects": [{"name": "E", "doc": None}]},
    ]}
    fails = 0

    def expect(name, got, want):
        nonlocal fails
        if got != want:
            print(f"self-test FAIL {name}: got {got!r}, want {want!r}")
            fails += 1

    expect("documented passes", missing("p", documented), [])
    expect("missing docs are named",
           missing("p", bare), ["p/m.f", "p/m.T", "p/m.E"])
    expect("a path that already names its package is not prefixed twice",
           missing("std", {"modules": [{"path": "std/gpu", "fns": [], "types": [
               {"name": "RefFn", "doc": None}], "consts": [], "traits": [],
               "effects": []}]}), ["std/gpu.RefFn"])
    try:
        missing("p", {"modules": [{"path": "m", "fns": []}]})
        expect("a dump without a kind is refused", "accepted", "refused")
    except ValueError:
        pass

    # end to end through the CLI, the way CI calls it: a dump with a gap reds
    with tempfile.TemporaryDirectory() as d:
        good = os.path.join(d, "good.json")
        bad = os.path.join(d, "bad.json")
        with open(good, "w") as f:
            json.dump(documented, f)
        with open(bad, "w") as f:
            json.dump(bare, f)
        me = os.path.abspath(__file__)
        g = subprocess.run([sys.executable, me, "--json", f"p={good}"],
                           capture_output=True, text=True)
        b = subprocess.run([sys.executable, me, "--json", f"p={bad}"],
                           capture_output=True, text=True)
        expect("cli: documented dump exits 0", g.returncode, 0)
        expect("cli: dump with a gap exits 1", b.returncode, 1)
        expect("cli: the gap is named", "p/m.T" in b.stdout, True)

    # native --dawnc path: runs dawnc directly without bin/dawn or Java,
    # forwards --java-signatures only to matching targets, and catches gaps,
    # missing Java metadata, schema drift, and bad CLI combinations.
    with tempfile.TemporaryDirectory(prefix="pub-doc-native-") as d:
        fake_root = os.path.join(d, "repo")
        os.makedirs(os.path.join(fake_root, "std"), exist_ok=True)
        for pkg in ("plain", "web-jvm"):
            pkg_dir = os.path.join(fake_root, "packages", pkg)
            os.makedirs(pkg_dir, exist_ok=True)
            with open(os.path.join(pkg_dir, "dawn.toml"), "w", encoding="utf-8") as f:
                f.write(f'name = "{pkg}"\nversion = "1.0.0"\n')
        sentinel_home = os.path.join(d, "sentinel-jdk")
        sentinel_bin = os.path.join(sentinel_home, "bin")
        os.makedirs(sentinel_bin, exist_ok=True)
        java_log = os.path.join(d, "java.log")
        for tool in ("java", "javac", "javap", "jar", "jshell"):
            tp = os.path.join(sentinel_bin, tool)
            with open(tp, "w", encoding="utf-8") as f:
                f.write(f"#!/bin/sh\nprintf '%s\\n' \"$0 $*\" >> {shlex.quote(java_log)}\nexit 97\n")
            os.chmod(tp, 0o755)
        call_log = os.path.join(d, "dawnc.calls")
        manifest = os.path.join(d, "java-meta", "manifest=21.json")
        os.makedirs(os.path.dirname(manifest), exist_ok=True)
        with open(manifest, "w", encoding="utf-8") as f:
            f.write("{}\n")
        fake_dawnc = os.path.join(d, "fake-dawnc")
        with open(fake_dawnc, "w", encoding="utf-8") as f:
            f.write(
                f"#!{sys.executable}\n"
                "import json, os, sys\n"
                "args = sys.argv[1:]\n"
                "with open(os.environ['FAKE_DAWNC_LOG'], 'a', encoding='utf-8') as out:\n"
                "    out.write(json.dumps(args) + '\\n')\n"
                "if args[:1] != ['doc']:\n"
                "    sys.stderr.write('unexpected subcommand\\n')\n"
                "    sys.exit(2)\n"
                "rest = args[1:]\n"
                "target = rest[-1]\n"
                "if target == 'packages/web-jvm' and rest[:-1] != ['--java-signatures', os.environ['FAKE_MANIFEST']]:\n"
                "    sys.stderr.write('missing Java metadata\\n')\n"
                "    sys.exit(2)\n"
                "mode = os.environ.get('FAKE_DOC_MODE', 'ok')\n"
                "if mode == 'gap' and target == 'packages/plain':\n"
                "    dump = {'modules': [{'path': 'm', 'fns': [{'name': 'f', 'doc': None}], "
                "'types': [{'name': 'T', 'doc': None}], 'consts': [], 'traits': [], 'effects': []}]}\n"
                "elif mode == 'schema-drift' and target == 'packages/plain':\n"
                "    dump = {'modules': [{'path': 'm', 'fns': []}]}\n"
                "else:\n"
                "    dump = {'modules': [{'path': 'm', 'fns': [{'name': 'f', 'doc': 'F.'}], "
                "'types': [], 'consts': [], 'traits': [], 'effects': []}]}\n"
                "print(json.dumps(dump))\n"
            )
        os.chmod(fake_dawnc, 0o755)
        me = os.path.abspath(__file__)
        base_env = {
            **os.environ,
            "PATH": sentinel_bin + os.pathsep + os.environ.get("PATH", ""),
            "JAVA_HOME": sentinel_home,
            "FAKE_DAWNC_LOG": call_log,
            "FAKE_MANIFEST": manifest,
        }

        def run_native(extra_args, mode="ok"):
            if os.path.exists(call_log):
                os.unlink(call_log)
            if os.path.exists(java_log):
                os.unlink(java_log)
            return subprocess.run(
                [sys.executable, "-B", me, "--root", fake_root, "--dawnc", fake_dawnc, *extra_args],
                env={**base_env, "FAKE_DOC_MODE": mode},
                capture_output=True, text=True,
            )

        ok_run = run_native(["--java-signatures", f"packages/web-jvm={manifest}"])
        expect("native --dawnc clean exits 0", ok_run.returncode, 0)
        expect("native --dawnc has zero Java sentinel hits", os.path.exists(java_log), False)
        seen_calls = sorted(
            json.loads(line) for line in open(call_log, encoding="utf-8").read().splitlines()
        )
        expect("native --dawnc forwards exact doc argv", seen_calls, sorted([
            ["doc", "--stdlib"],
            ["doc", "packages/plain"],
            ["doc", "--java-signatures", manifest, "packages/web-jvm"],
        ]))

        gap_run = run_native(["--java-signatures", f"packages/web-jvm={manifest}"], mode="gap")
        expect("native --dawnc missing doc exits 1", gap_run.returncode, 1)
        expect("native --dawnc names missing type", "plain/m.T" in gap_run.stdout, True)
        expect("native --dawnc names missing fn", "plain/m.f" in gap_run.stdout, True)

        drift_run = run_native(["--java-signatures", f"packages/web-jvm={manifest}"], mode="schema-drift")
        expect("native --dawnc schema drift fails", drift_run.returncode != 0, True)

        no_meta = run_native([])
        expect("native --dawnc missing --java-signatures fails closed", no_meta.returncode != 0, True)

        for bad_spec in (["--java-signatures", "packages/web-jvm"],
                         ["--java-signatures", "=x"],
                         ["--java-signatures", "packages/web-jvm="],
                         ["--java-signatures", f"packages/web-jvm={manifest}",
                          "--java-signatures", f"packages/web-jvm={manifest}"],
                         ["--java-signatures", f"std={manifest}"],
                         ["--java-signatures", f"packages/absent={manifest}"]):
            bad_run = run_native(bad_spec)
            expect(f"native --dawnc rejects bad spec {bad_spec!r}", bad_run.returncode != 0, True)
            expect(f"native --dawnc runs zero doc calls on {bad_spec!r}", os.path.exists(call_log), False)

        mutex = subprocess.run(
            [sys.executable, "-B", me, "--dawnc", fake_dawnc, "--json", f"p={manifest}"],
            env=base_env, capture_output=True, text=True,
        )
        expect("native --dawnc with --json is refused", mutex.returncode != 0, True)

    if fails:
        return 1
    print("self-test ok: each rule refused its mutated input")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--dawnc", help="run native dawnc binary directly instead of ./bin/dawn")
    ap.add_argument("--root", default=ROOT, help="repository root (default: the checkout holding this script)")
    ap.add_argument("--java-signatures", action="append", default=[], metavar="TARGET=MANIFEST",
                    help="pass raw Java metadata to a package directory (repeatable, native --dawnc mode)")
    ap.add_argument("--json", action="append", default=[], metavar="LABEL=FILE",
                    help="check a dump on disk (every module in it) instead of running dawn doc")
    ap.add_argument("--jobs", type=int, default=JOBS,
                    help=f"dawn doc runs at once (default {JOBS})")
    a = ap.parse_args()
    if a.self_test:
        return self_test()
    if a.json and (a.dawnc or a.java_signatures):
        ap.error("--json cannot be combined with --dawnc or --java-signatures")
    if a.json:
        jobs = []
        for spec in a.json:
            label, _, path = spec.partition("=")
            if not path:
                ap.error(f"--json wants LABEL=FILE, got {spec!r}")
            jobs.append((label, (lambda p=path: json.load(open(p)))))
        return report(check(jobs, a.jobs), len(jobs))
    root = os.path.abspath(a.root)
    pkgs = packages(root)
    targets = [os.path.join("packages", pkg) for pkg in pkgs]
    try:
        java_sigs = java_signature_inputs(a.java_signatures, targets)
    except ValueError as exc:
        print(f"pub-doc-check: {exc}", file=sys.stderr)
        return 2
    dawnc = None
    if a.dawnc is not None:
        dawnc = a.dawnc if os.path.isabs(a.dawnc) else os.path.abspath(a.dawnc)
        if not os.path.isfile(dawnc) or not os.access(dawnc, os.X_OK):
            print(f"pub-doc-check: --dawnc is not an executable file: {a.dawnc!r}", file=sys.stderr)
            return 2
    else:
        # bin/dawn rebuilds a stale toolchain before it runs anything, and four
        # launchers finding it stale at once would rebuild it four times over
        # (measured: 63s instead of 8s after a std edit). One run first, alone.
        subprocess.run([os.path.join(root, "bin", "dawn"), "--version"],
                       cwd=root, check=True, stdout=subprocess.DEVNULL)
    jobs = [("std", lambda: run_doc(["--stdlib"], root=root, dawnc=dawnc))]
    for pkg in pkgs:
        rel = os.path.join("packages", pkg)
        doc_args = ["--java-signatures", java_sigs[rel], rel] if rel in java_sigs else [rel]
        jobs.append((pkg, (lambda doc_args=doc_args: run_doc(doc_args, root=root, dawnc=dawnc))))
    try:
        return report(check(jobs, a.jobs), len(jobs))
    except (RuntimeError, ValueError) as exc:
        print(f"pub-doc-check: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
