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
JAVA = subprocess.check_output([str(ROOT / "bin/dawn")], env={**os.environ, "DAWN_LAUNCHER_PRINT_JAVA": "1"}, text=True).strip()
JAR = ROOT / "build/dawn-selfhost.jar"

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


def check(jar, sources, output, expected):
    if isinstance(sources, (str, Path)):
        paths = [HERE / sources]
    else:
        paths = [HERE / s for s in sources]
    result = run([*PROBE_JVM, jar, "check", "--std", ROOT / "std", *paths], output=output, expect=expected)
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
    args = parser.parse_args()
    jobs = resolve_jobs()
    compiler()
    with tempfile.TemporaryDirectory(prefix="mem-scope-contract-") as temporary:
        out = args.out or Path(temporary)
        out.mkdir(parents=True, exist_ok=True)

        def run_scope_case(source, expected):
            result = run([*PROBE_JVM, JAR, "run", HERE / source], output=out / (source + ".log"))
            if result.stdout != expected:
                raise RuntimeError(f"{source}: unexpected stdout {result.stdout!r}")

        def check_refusal(source, log_name, needle):
            diag_out = check(JAR, source, out / log_name, 1)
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
            f_esc = pool.submit(check_refusal, "scope_escape.dawn", "escape.log", "escapes its scoped callback")
            f_rel = pool.submit(check_refusal, "scope_relabel.dawn", "relabel.log", "I64Buf@outer but the initializer is I64Buf@inner")
            f_rt = pool.submit(run, [*PROBE_JVM, JAR, "build", HERE / "scope_ok.dawn", "-o", runtime_jar])
            f_cbase = pool.submit(c_probe, cbase, ROOT)

            f_rt.result()
            base = out / "jvm-base"
            base.mkdir()
            tree = base / "tree"
            copy_selfhost_tree(tree)
            f_jbase = pool.submit(emit_probe, base, tree, JAR, runtime_jar)

            for f in f_runs:
                f.result()
            f_esc.result()
            f_rel.result()

            jres = f_jbase.result()
            if jres.returncode:
                raise RuntimeError(f"JVM evidence baseline failed:\n{jres.stdout}")
            print(jres.stdout.strip(), flush=True)
            if f_cbase.result().returncode:
                raise RuntimeError("C evidence baseline failed")
            print("PASS  native evidence domains, append and fresh instances", flush=True)

            if not args.selftest:
                return

            def run_mutant(name):
                work = out / name
                work.mkdir()
                mtree = work / "tree"
                if name.startswith("native-"):
                    copy_runtime_tree(mtree)
                else:
                    copy_selfhost_tree(mtree)
                apply(name, mtree)
                if name.startswith("jvm-"):
                    killed = emit_probe(work, mtree, JAR, runtime_jar).returncode != 0
                elif name.startswith("native-"):
                    killed = c_probe(work, mtree).returncode != 0
                else:
                    mutant = build_mutant_compiler(work, mtree)
                    source = "scope_escape.dawn" if name == "allow-scope-escape" else "scope_relabel.dawn"
                    # The original refusal must be lost. A build error never reaches here.
                    if name == "allow-scope-escape":
                        # Batch scope_escape.dawn and all 30 retained capture fixtures in one check
                        # expecting exit 0; every fixture must still be admitted cleanly.
                        batch = [source] + ["../trait-capture-contract/cases/" + c + ".dawn" for c in ESCAPE_CASES]
                        check(mutant, batch, work / "check.log", 0)
                    else:
                        check(mutant, source, work / "check.log", 0)
                    killed = True
                shutil.rmtree(mtree, ignore_errors=True)
                if not killed:
                    raise RuntimeError(f"survived: {name}")
                return name

            futs = [pool.submit(run_mutant, name) for name in MUTATIONS]
            for fut in futs:
                print(f"PASS  built negative control {fut.result()}", flush=True)


if __name__ == "__main__":
    main()
