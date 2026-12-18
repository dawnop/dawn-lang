#!/usr/bin/env python3
"""Every historical defect core lint answers for turns its owning check red.

    ./scripts/core-lint-contract/run.py                 # both groups
    ./scripts/core-lint-contract/run.py --only static   # or --only lint
    ./scripts/core-lint-contract/run.py --dawnc PATH    # native C/pure-Dawn mode

Why this harness exists. The core-lint plan (docs/core-lint-design.md) names
eleven defects from the 2026-10 bug corpus and says which check catches each.
A check that has never been seen red is a claim, not a check, so every one is
put back by mutate.py beside this file, in a private copy of the tree, and the
named check has to fail on it in its own words:

  static-*  the owning Dawn test (`dawn test <file>`, `FAIL <module> :: <test>`)
            or scripts/intrinsic-parity.py run inside the copy. No program.
  lint-*    a compiler built from the copy compiles the defect's repro program
            with DAWN_CORE_LINT=1 on both backends (`__emit` and `__emitc`) and
            panics naming the rule. The same compiler without the switch has to
            accept the program, which is what makes the defect a defect: it is
            the checker's acceptance the lint moves from run time to compile
            time.

The positive controls run first, on an unmutated copy: every owning test
passes, the parity script passes, and the unmutated compiler compiles every
repro that is a valid program with the lint on and reports nothing. Without
them a red mutant could be a harness that is always red.

Wall clock is a few minutes (one compiler build per lint mutant, about ten
seconds each here, and one `dawn test` per static owner); it is not a push
gate. The anchors are proven exactly-once by mutation-anchor-preflight.py,
which is cheap and runs in tree-policy.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from native_driver_contract import verify_native_dawnc
HERE = ROOT / "scripts/core-lint-contract"
DAWN = os.environ.get("DAWN_BIN", str(ROOT / "bin/dawn"))
SPIKE = ROOT / "scripts/spike-native"

# Static mutants that test JVM emitter modules importing Java ASM classes.
JVM_ONLY_STATIC = {"static-182", "static-205"}

# static mutant -> (kind, file or script, owner test name or expected text)
STATIC = {
    "static-69691c36": ("test", "selfhost/src/c/emitc.dawn",
                        "every scalar relation the emitter names is one the runtime defines"),
    "static-87": ("test", "selfhost/src/check/types.dawn",
                  "every function value the checker admits has an interface to be called through"),
    "static-182": ("test", "selfhost/src/jvm/emit.dawn",
                   "a lowered list longer than the declared one is reported, not dropped"),
    "static-185-arm": ("parity", "scripts/intrinsic-parity.py",
                       "call_builtin has an arm for `parse_float`, which interp_arms() does not list"),
    "static-185-listed": ("test", "selfhost/src/ir/interp.dawn",
                          "the comptime interpreter covers every intrinsic, removes it in lowering, or refuses it"),
    "static-205": ("test", "selfhost/src/jvm/emit.dawn",
                   "every runtime method the JVM emitter can call is one rtclasses generates"),
    "static-283": ("test", "selfhost/src/ir/lower.dawn",
                   "a builtin taken as a value lowers as the call it wraps"),
}

# lint mutant -> (repro program, the rule the lint has to name)
LINT = {
    "lint-13": (SPIKE / "cond_impl_module", "dict-arity"),
    "lint-43": (HERE / "local_label.dawn", "evidence-row"),
    "lint-54": (HERE / "local_variable.dawn", "evidence-row"),
    "lint-144": (HERE / "nested_list_eq.dawn", "dict-arity"),
    "lint-5f91c188": (SPIKE / "effect_assoc_row.dawn", "evidence-slot"),
    "lint-arith-slot": (SPIKE / "arith_traits.dawn", "slot-evidence"),
    "lint-scoped-row-erased": (HERE / "scoped_row.dawn", "evidence-row"),
    "lint-scoped-read-plain": (HERE / "scoped_row.dawn", "evidence-row"),
}

# repros that are refused by the unmutated checker: the defect they show is
# the checker accepting them, so the positive control expects the refusal
REFUSED_ON_HEAD = {"lint-43", "lint-54"}


class HarnessError(Exception):
    """A mutant that is broken itself, as opposed to one the check missed."""


def run(cmd, cwd=ROOT, env=None, timeout=900):
    return subprocess.run(cmd, cwd=cwd, env=env, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, timeout=timeout)


def strip_java_deps(manifest: Path) -> None:
    out = []
    skipping = False
    for line in manifest.read_text(encoding="utf-8").splitlines(True):
        s = line.strip()
        if s.startswith("["):
            skipping = (s == "[java-deps]")
        if not skipping:
            out.append(line)
    manifest.write_text("".join(out), encoding="utf-8")


def copy_tree(dest: Path, strip_java: bool = False) -> None:
    for directory in ("selfhost", "compiler-plan"):
        shutil.copytree(ROOT / directory, dest / directory,
                        ignore=shutil.ignore_patterns("build", ".dawn"))
    for link in ("packages", "std"):
        (dest / link).symlink_to(ROOT / link, target_is_directory=True)
    (dest / "scripts").mkdir()
    shutil.copy(ROOT / "scripts/intrinsic-parity.py", dest / "scripts/intrinsic-parity.py")
    if strip_java:
        strip_java_deps(dest / "selfhost/dawn.toml")


def module_of(rel: str) -> str:
    return rel.removeprefix("selfhost/src/").removesuffix(".dawn")


def probe_static(tree: Path, kind: str, target: str, dawnc: str = ""):
    if kind == "parity":
        return run([sys.executable, str(tree / target)])
    if dawnc:
        return run([dawnc, "test", "-O0", str(tree / target)])
    return run([DAWN, "test", str(tree / target)])


def static_red(name: str, kind: str, target: str, owner: str, result) -> bool:
    if result.returncode == 0:
        return False
    if kind == "parity":
        return owner in result.stdout
    if re.search(r"^error:", result.stdout, re.M):
        # a mutant that does not compile proves nothing; the caller reports it
        # as a harness error, not as "did not go red" (4a5b4e3d added a field
        # to CIntrinsic and this mutant silently stopped compiling)
        raise HarnessError(f"{name}: the mutant does not compile, so it proves nothing; "
                           f"update its edit in mutate.py\n{result.stdout[-3000:]}")
    # a single-module run prints the bare test name, a run that tested its
    # imports too prefixes the module
    return re.search(r"^FAIL\s+(?:" + re.escape(module_of(target)) + r" :: )?" + re.escape(owner) + r"$",
                     result.stdout, re.M) is not None


def build(tree: Path, jar: Path) -> None:
    result = run([DAWN, "build", str(tree / "selfhost"), "-o", str(jar)])
    if result.returncode != 0:
        raise SystemExit(f"FAIL: could not build {jar.name}\n{result.stdout}")


def precompile_rt(obj_path: Path) -> None:
    cc = os.environ.get("CC") or "cc"
    flags = [
        "-std=c11", "-Wno-parentheses-equality", "-O0", "-fwrapv", "-fexceptions",
        "-fno-strict-aliasing", "-ffp-contract=off", "-pthread",
        "-I", str(ROOT / "runtime/c"),
    ]
    res = run([cc] + flags + ["-c", str(ROOT / "runtime/c/dawn_rt.c"), "-o", str(obj_path)])
    if res.returncode != 0:
        raise SystemExit(f"FAIL: could not precompile runtime/c/dawn_rt.c\n{res.stdout}")


def build_native(dawnc: str, tree: Path, out_bin: Path, rt_obj: Path) -> None:
    units_dir = out_bin.with_suffix(".units")
    if units_dir.exists():
        shutil.rmtree(units_dir)
    emit = run([dawnc, "emitc", str(tree / "selfhost/src/nmain.dawn"),
                "--split", str(units_dir), "--std", str(ROOT / "std")])
    if emit.returncode != 0:
        raise SystemExit(f"FAIL: could not emit C for {out_bin.name}\n{emit.stdout}")
    cc = os.environ.get("CC") or "cc"
    avail = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
    jobs = max(1, min(avail, 4))
    srcs = sorted(units_dir.glob("tu*.c"))
    if not srcs:
        srcs = [units_dir / "main.c"]
    flags = [
        "-std=c11", "-Wno-parentheses-equality", "-O0", "-fwrapv", "-fexceptions",
        "-fno-strict-aliasing", "-ffp-contract=off", "-pthread",
        "-I", str(units_dir), "-I", str(ROOT / "runtime/c"),
    ]
    with tempfile.TemporaryDirectory(prefix="dawn-core-lint-cc-") as objdir:
        items = [(p.stat().st_size, idx, str(p), os.path.join(objdir, f"{idx:03d}.o"))
                 for idx, p in enumerate(srcs)]

        def compile_one(item):
            _, _, src, obj = item
            return subprocess.run([cc] + flags + ["-c", src, "-o", obj],
                                  text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

        with ThreadPoolExecutor(max_workers=min(jobs, len(items))) as pool:
            results = list(pool.map(compile_one, sorted(items, reverse=True)))
        for res in results:
            if res.returncode != 0:
                raise SystemExit(f"FAIL: C compile failed for {out_bin.name}\n{res.stdout}")
        objs = [obj for _, _, _, obj in sorted(items, key=lambda item: item[1])]
        objs.append(str(rt_obj))
        link = run([cc] + flags + ["-o", str(out_bin)] + objs + ["-lm"])
        if link.returncode != 0:
            raise SystemExit(f"FAIL: C link failed for {out_bin.name}\n{link.stdout}")


def compile_with(compiler: Path, backend: str, prog: Path, out: Path, lint: bool,
                 native_mode: bool = False):
    env = dict(os.environ)
    env.pop("DAWN_CORE_LINT", None)
    if lint:
        env["DAWN_CORE_LINT"] = "1"
    if native_mode:
        target = out / (prog.name + ".c")
        return run([str(compiler), "emitc", str(prog), "-o", str(target)],
                   env=env, timeout=300)
    mode = "__emit" if backend == "jvm" else "__emitc"
    target = out / (prog.name + (".classes" if backend == "jvm" else ".c"))
    return run(["java", "-XX:-UsePerfData", "-Xss512m", "-Xmx2g", "-jar", str(compiler), mode, str(prog), "-o", str(target)],
               env=env, timeout=300)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--only", choices=["static", "lint"])
    parser.add_argument("--dawnc", default=None,
                        help="path to native ELF dawnc binary (also DAWNC_BIN)")
    args = parser.parse_args()
    dawnc = ""
    if args.dawnc is not None:
        if not args.dawnc:
            print("error: --dawnc requires a non-empty path", file=sys.stderr)
            raise SystemExit(2)
        dawnc = args.dawnc
    else:
        dawnc = os.environ.get("DAWNC_BIN", "")
    if dawnc:
        try:
            dawnc, _banner = verify_native_dawnc(dawnc)
        except ValueError as exc:
            print(f"error: {exc}", file=sys.stderr)
            raise SystemExit(2)
        os.environ.pop("DAWN_SEED_CHAIN", None)
        os.environ.pop("DAWN_SEED", None)
    started = time.monotonic()
    mutations = runpy.run_path(str(HERE / "mutate.py"))
    registry = mutations["MUTATIONS"]
    apply = mutations["apply"]
    missing = set(registry) ^ (set(STATIC) | set(LINT))
    if missing:
        raise SystemExit(f"FAIL: mutate.py and run.py disagree about {sorted(missing)}")
    active_static = {k: v for k, v in STATIC.items()
                     if not (dawnc and k in JVM_ONLY_STATIC)}
    failures = []
    with tempfile.TemporaryDirectory(prefix="dawn-core-lint-") as temp:
        temp = Path(temp)
        head = temp / "head"
        copy_tree(head, strip_java=bool(dawnc))
        if args.only in (None, "static"):
            for probe in sorted({(k, t) for k, t, _ in active_static.values()}):
                result = probe_static(head, *probe, dawnc=dawnc)
                if result.returncode != 0:
                    raise SystemExit(f"FAIL: positive control {probe} is red on HEAD\n{result.stdout}")
                print(f"OK: positive control {probe[1]}", flush=True)
            for name, (kind, target, owner) in active_static.items():
                tree = temp / name
                copy_tree(tree, strip_java=bool(dawnc))
                apply(name, tree)
                result = probe_static(tree, kind, target, dawnc=dawnc)
                try:
                    red = static_red(name, kind, target, owner, result)
                except HarnessError as e:
                    raise SystemExit(f"HARNESS ERROR: {e}")
                if red:
                    print(f"OK: {name} turns `{owner}` red", flush=True)
                else:
                    failures.append(f"{name}: `{owner}` did not go red\n{result.stdout[-3000:]}")
                shutil.rmtree(tree)
        if args.only in (None, "lint"):
            out = temp / "out"
            out.mkdir()
            backends = ("c",) if dawnc else ("jvm", "c")
            rt_obj = temp / "dawn_rt_o0.o"
            if dawnc:
                precompile_rt(rt_obj)
                head_compiler = Path(dawnc)
            else:
                head_compiler = temp / "head.jar"
                build(head, head_compiler)
            for name, (prog, rule) in LINT.items():
                for backend in backends:
                    result = compile_with(head_compiler, backend, prog, out, True,
                                          native_mode=bool(dawnc))
                    refused = name in REFUSED_ON_HEAD
                    ok = (result.returncode != 0 and "error:" in result.stdout) if refused \
                        else result.returncode == 0
                    if not ok or "core lint:" in result.stdout:
                        raise SystemExit(f"FAIL: positive control {prog.name} ({backend}) on HEAD\n"
                                         f"{result.stdout}")
                print(f"OK: positive control {prog.name} compiles lint-clean on HEAD"
                      + (" (refused by the checker, as fixed)" if name in REFUSED_ON_HEAD else ""),
                      flush=True)
            for name, (prog, rule) in LINT.items():
                tree = temp / name
                copy_tree(tree, strip_java=bool(dawnc))
                apply(name, tree)
                if dawnc:
                    mutant_compiler = temp / f"{name}.bin"
                    build_native(dawnc, tree, mutant_compiler, rt_obj)
                else:
                    mutant_compiler = temp / f"{name}.jar"
                    build(tree, mutant_compiler)
                for backend in backends:
                    plain = compile_with(mutant_compiler, backend, prog, out, False,
                                         native_mode=bool(dawnc))
                    linted = compile_with(mutant_compiler, backend, prog, out, True,
                                          native_mode=bool(dawnc))
                    accepted = "error:" not in plain.stdout and "core lint:" not in plain.stdout
                    named = linted.returncode != 0 and f"[{rule}]" in linted.stdout \
                        and "core lint:" in linted.stdout
                    if accepted and named:
                        print(f"OK: {name} ({backend}) compiles without the lint and is "
                              f"refused with it, naming [{rule}]", flush=True)
                    else:
                        failures.append(f"{name} ({backend}): accepted without lint={accepted}, "
                                        f"lint named [{rule}]={named}\n--- without\n"
                                        f"{plain.stdout[-2000:]}\n--- with\n{linted.stdout[-2000:]}")
                shutil.rmtree(tree)
    for f in failures:
        print(f"FAIL: {f}", file=sys.stderr)
    if failures:
        sys.exit(1)
    if dawnc:
        checked = len(active_static) + len(LINT) if args.only is None else (
            len(active_static) if args.only == "static" else len(LINT)
        )
        print(f"PASS  core-lint contract (--dawnc): {checked} native/C restored defects each red "
              f"in their owning check (JVM emit.dawn static mutants and JVM __emit leg skipped), "
              f"{time.monotonic() - started:.0f}s")
    else:
        print(f"PASS  core-lint contract: {len(registry)} restored defects each red in their "
              f"owning check, {time.monotonic() - started:.0f}s")


if __name__ == "__main__":
    main()
