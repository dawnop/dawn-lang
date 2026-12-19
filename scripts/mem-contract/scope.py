#!/usr/bin/env python3
"""Exercise final Mem contracts and the actual emitted evidence lookup on both VMs.

The emitter suffix supplies Core that source programs cannot spell. Its two
same-effect records have distinct payloads, so selecting the wrong Scope is
observable even though the public Mem allocation handlers do the same work.
Every negative control must build successfully before its semantic assertion
can fail; compiler errors and missing fixture files never count as a kill.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

# mutate.py owns every source edit exercised below.
from mutate import MUTATIONS, apply

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
NATIVE_DRIVER_CONTRACT = ROOT / "scripts/native_driver_contract.py"

JAVA = None
JAR = ROOT / "build/dawn-selfhost.jar"
BUILD_JVM = None
PROBE_JVM = None


def init_jvm_driver():
    global JAVA, BUILD_JVM, PROBE_JVM
    if JAVA is not None:
        return
    JAVA = subprocess.check_output(
        [str(ROOT / "bin/dawn")],
        env={**os.environ, "DAWN_LAUNCHER_PRINT_JAVA": "1"},
        text=True,
    ).strip()
    BUILD_JVM = [JAVA, "-XX:-UsePerfData", "-Xss512m", "-Xmx2g", "-XX:TieredStopAtLevel=1", "-jar"]
    PROBE_JVM = [JAVA, "-XX:-UsePerfData", "-Xss512m", "-Xmx2g", "-XX:+UseSerialGC", "-XX:TieredStopAtLevel=1", "-jar"]

ESCAPE_CASES = [
    "m1_box", "m1_option", "m1_result_ok", "m1_result_err",
    "m2_explicit_field", "m2_inferred_environment",
    "m3_opaque_marker", "m5_phantom", "m7_parameter", "m8_effect",
    "m9_recursive", "m9_mutual", "n1_relay", "n2_default",
    "n3_defer", "n4_item", "n5_item", "n5_list", "n5_default",
    "n7_packed", "n8_dictionary", "n13_stored",
    "k3_direct", "k3_generic", "k3_list", "k3_record",
    "k3_repro", "k3_stored", "k3_len_capture",
    "list_filter_escape",
]


def resolve_jobs():
    raw = os.environ.get("DAWN_MEM_CONTRACT_JOBS", "")
    if raw:
        if not raw.isdigit() or int(raw) < 1:
            raise SystemExit(f"FAIL: DAWN_MEM_CONTRACT_JOBS must be a positive integer, got '{raw}'")
        return int(raw)
    try:
        avail = len(os.sched_getaffinity(0))
    except AttributeError:
        avail = os.cpu_count() or 1
    return max(1, min(avail, 4))


def run(args, *, cwd=ROOT, output=None, expect=0, env=None):
    result = subprocess.run([str(a) for a in args], cwd=cwd, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if output is not None:
        Path(output).write_text(result.stdout)
    if expect is not None and result.returncode != expect:
        raise RuntimeError(f"command exited {result.returncode}, expected {expect}: {args}\n{result.stdout}")
    return result


def compiler(tree=ROOT):
    # Warm the parent launcher once so build/dawn-selfhost.jar is current.
    seeds = Path(os.environ.get("DAWN_SEED_CACHE", ROOT / ".dawn/seeds")).resolve()
    run([tree / "bin/dawn", "--version"], cwd=tree, env={**os.environ, "DAWN_SEED_CACHE": str(seeds)})
    return tree / "build/dawn-selfhost.jar"


def copy_selfhost_tree(target):
    target.mkdir(parents=True, exist_ok=True)
    shutil.copytree(ROOT / "selfhost", target / "selfhost",
                    ignore=shutil.ignore_patterns("build", ".dawn", "__pycache__"))
    (target / "packages").symlink_to(ROOT / "packages", target_is_directory=True)
    (target / "compiler-plan").symlink_to(ROOT / "compiler-plan", target_is_directory=True)


def copy_runtime_tree(target):
    target.mkdir(parents=True, exist_ok=True)
    shutil.copytree(ROOT / "runtime/c", target / "runtime/c",
                    ignore=shutil.ignore_patterns("__pycache__"))


def build_mutant_compiler(work, tree):
    mutant_jar = work / "compiler.jar"
    run([*BUILD_JVM, JAR, "build", tree / "selfhost", "-o", mutant_jar],
        output=work / "build.log", env={**os.environ, "DAWN_STD": str(ROOT / "std")})
    run([*PROBE_JVM, mutant_jar, "--version"], output=work / "version.log")
    return mutant_jar


def build_mutant_compiler_native(work, native_entry, dawnc, jobs):
    cdir = work / "c"
    cdir.mkdir(parents=True, exist_ok=True)
    mutant_bin = work / "dawnc-mutant"
    run([dawnc, "emitc", native_entry, "--split", cdir],
        output=work / "emit.log")
    run([ROOT / "scripts/cc-units.sh", "-o", mutant_bin, cdir],
        output=work / "build.log", env={**os.environ, "CC_JOBS": str(jobs)})
    run([mutant_bin, "--version"], output=work / "version.log")
    return mutant_bin


def check(driver, sources, output, expected, *, native=False):
    if isinstance(sources, (str, Path)):
        paths = [HERE / sources]
    else:
        paths = [HERE / s for s in sources]
    cmd = [driver, "check", "--std", ROOT / "std", *paths] if native else [*PROBE_JVM, driver, "check", "--std", ROOT / "std", *paths]
    result = run(cmd, output=output, expect=expected)
    return result.stdout


def emit_probe(work, tree, jar, runtime_jar):
    source = tree / "selfhost/src/jvm/emit.dawn"
    source.write_text(source.read_text() + "\n" + (HERE / "scope-abi.dawn.txt").read_text())
    emitter = work / "emitter.jar"
    run([*BUILD_JVM, jar, "build", source, "-o", emitter, "--std", ROOT / "std",
         "--vendor", "org/objectweb/asm", "--vendor", "coursierapi"], output=work / "build.log")
    result = run([*PROBE_JVM, emitter])
    (work / "ScopeEvidenceProbe.class").write_bytes(bytes.fromhex(result.stdout.strip()))
    run(["javac", "-d", work, HERE / "ScopeEvidenceMain.java"])
    return run([JAVA, "-XX:-UsePerfData", "-cp", f"{work}{os.pathsep}{runtime_jar}", "ScopeEvidenceMain"],
               output=work / "run.log", expect=None)


def c_probe(work, tree):
    output = work / "scope_abi"
    run([os.environ.get("CC", "cc"), "-std=c11", "-O1", "-ffunction-sections", ("-Wl,-dead_strip" if sys.platform == "darwin" else "-Wl,--gc-sections"), "-fwrapv", "-pthread", "-fexceptions", "-ffp-contract=off",
         "-I", tree / "runtime/c", HERE / "scope_abi.c", tree / "runtime/c/dawn_rt.c", "-lm", "-o", output], output=work / "build.log")
    return run([output], output=work / "run.log", expect=None)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--selftest", action="store_true")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--dawnc", default=None)
    parser.add_argument("--skip-jvm", action="store_true")
    parser.add_argument("--jvm-only", action="store_true")
    args = parser.parse_args()

    if args.skip_jvm and args.jvm_only:
        print("error: --skip-jvm and --jvm-only are mutually exclusive", file=sys.stderr)
        raise SystemExit(2)

    dawnc = None
    raw_dawnc = args.dawnc if args.dawnc is not None else os.environ.get("DAWNC_BIN", "")
    if args.dawnc == "":
        print("error: --dawnc requires a non-empty path", file=sys.stderr)
        raise SystemExit(2)
    if args.jvm_only and raw_dawnc:
        print("error: --jvm-only cannot be combined with --dawnc / DAWNC_BIN", file=sys.stderr)
        raise SystemExit(2)
    if raw_dawnc:
        candidate = Path(raw_dawnc)
        if not candidate.is_absolute():
            candidate = candidate if candidate.exists() else (ROOT / candidate)
        probe = subprocess.run(
            [sys.executable, "-B", str(NATIVE_DRIVER_CONTRACT), str(candidate)],
            capture_output=True,
            text=True,
        )
        if probe.returncode != 0:
            sys.stderr.write(probe.stderr or probe.stdout)
            raise SystemExit(2)
        dawnc = probe.stdout.strip()
        os.environ.pop("DAWN_SEED_CHAIN", None)
        os.environ.pop("DAWN_SEED", None)
    else:
        init_jvm_driver()
        compiler()
    skip_jvm = bool(dawnc) or args.skip_jvm
    jvm_only = args.jvm_only

    jobs = resolve_jobs()
    with tempfile.TemporaryDirectory(prefix="mem-scope-contract-") as temporary:
        out = args.out or Path(temporary)
        out.mkdir(parents=True, exist_ok=True)

        def run_scope_case(source, expected):
            cmd = [dawnc, "run", HERE / source] if dawnc else [*PROBE_JVM, JAR, "run", HERE / source]
            result = run(cmd, output=out / (source + ".log"))
            if result.stdout != expected:
                raise RuntimeError(f"{source}: unexpected stdout {result.stdout!r}")

        def check_refusal(source, log_name, needle):
            driver = dawnc if dawnc else JAR
            diag_out = check(driver, source, out / log_name, 1, native=bool(dawnc))
            assert needle in diag_out, f"{source}: missing {needle!r} in:\n{diag_out}"

        runtime_jar = out / "runtime.jar"
        cbase = out / "native-base"
        cbase.mkdir()

        with ThreadPoolExecutor(max_workers=jobs) as pool:
            f_runs = [
                pool.submit(run_scope_case, source, expected)
                for source, expected in (
                    ("scope_ok.dawn", "10\n11\n2\n"),
                    ("scope_alias.dawn", "7\n"),
                    ("scope_wide.dawn", "36\n"),
                )
            ]
            f_esc = None if jvm_only else pool.submit(check_refusal, "scope_escape.dawn", "escape.log", "escapes its scoped callback")
            f_rel = None if jvm_only else pool.submit(check_refusal, "scope_relabel.dawn", "relabel.log", "I64Buf@outer but the initializer is I64Buf@inner")
            f_cbase = None if jvm_only else pool.submit(c_probe, cbase, ROOT)

            f_jbase = None
            if not skip_jvm:
                f_rt = pool.submit(run, [*PROBE_JVM, JAR, "build", HERE / "scope_ok.dawn", "-o", runtime_jar])
                f_rt.result()
                base = out / "jvm-base"
                base.mkdir()
                tree = base / "tree"
                copy_selfhost_tree(tree)
                f_jbase = pool.submit(emit_probe, base, tree, JAR, runtime_jar)

            for f in f_runs:
                f.result()
            if f_esc is not None:
                f_esc.result()
            if f_rel is not None:
                f_rel.result()

            if f_jbase is not None:
                jres = f_jbase.result()
                if jres.returncode:
                    raise RuntimeError(f"JVM evidence baseline failed:\n{jres.stdout}")
                print(jres.stdout.strip(), flush=True)
            if f_cbase is not None:
                if f_cbase.result().returncode:
                    raise RuntimeError("C evidence baseline failed")
                print("PASS  native evidence domains, append and fresh instances", flush=True)

            if not args.selftest:
                return

            if jvm_only:
                active_mutations = [m for m in MUTATIONS if m.startswith("jvm-")]
            elif skip_jvm:
                active_mutations = [m for m in MUTATIONS if not m.startswith("jvm-")]
            else:
                active_mutations = list(MUTATIONS)

            def run_mutant(name):
                work = out / name
                work.mkdir()
                mtree = work / "tree"
                native_entry = None
                if name.startswith("native-"):
                    copy_runtime_tree(mtree)
                elif dawnc:
                    native_entry = run([sys.executable, "-B", ROOT / "scripts/native-source-tree.py", mtree]).stdout.strip()
                else:
                    copy_selfhost_tree(mtree)
                apply(name, mtree)
                if name.startswith("jvm-"):
                    killed = emit_probe(work, mtree, JAR, runtime_jar).returncode != 0
                elif name.startswith("native-"):
                    killed = c_probe(work, mtree).returncode != 0
                else:
                    if dawnc:
                        mutant = build_mutant_compiler_native(work, native_entry, dawnc, jobs)
                    else:
                        mutant = build_mutant_compiler(work, mtree)
                    source = "scope_escape.dawn" if name == "allow-scope-escape" else "scope_relabel.dawn"
                    # The original refusal must be lost. A build error never reaches here.
                    if name == "allow-scope-escape":
                        # Batch scope_escape.dawn and all 30 retained capture fixtures in one check
                        # expecting exit 0; every fixture must still be admitted cleanly.
                        batch = [source] + ["../trait-capture-contract/cases/" + c + ".dawn" for c in ESCAPE_CASES]
                        check(mutant, batch, work / "check.log", 0, native=bool(dawnc))
                    else:
                        check(mutant, source, work / "check.log", 0, native=bool(dawnc))
                    killed = True
                shutil.rmtree(mtree, ignore_errors=True)
                if not killed:
                    raise RuntimeError(f"survived: {name}")
                return name

            futs = [pool.submit(run_mutant, name) for name in active_mutations]
            for fut in futs:
                print(f"PASS  built negative control {fut.result()}", flush=True)
            if jvm_only:
                print("PASS  scope selftest (--jvm-only: JVM emitter controls)", flush=True)
            elif skip_jvm:
                print("PASS  scope selftest (--dawnc/--skip-jvm: native + checker controls; jvm-* emitter controls skipped)", flush=True)


if __name__ == "__main__":
    main()
