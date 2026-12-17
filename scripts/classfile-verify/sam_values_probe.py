#!/usr/bin/env python3
"""Check accepted callback values by executing verified classes, not only linking."""
from concurrent.futures import ThreadPoolExecutor
import sys
import shutil
import tempfile
import zipfile
from pathlib import Path

from never_probe import ADD_EXPORTS, JAVA, ROOT, compiler_command, run

MUTANT_VARIANTS = [
    ("bytes", "check/checker.dawn", [
        ('  } else if p == "[B" {\n    Some(TyBytes)\n', ''),
        ('  } else if r == "[B" {\n    Some(TyBytes)\n', ''),
        ('      TyBytes -> js.is_assignable(j, "[B")\n', ''),
    ], "SAM_BYTES_BUILD"),
    ("narrow", "jvm/emit.dawn", [
        ('    if rc == "byte" { m.visitInsn(OP_I2B) }\n', ''),
        ('    if rc == "short" { m.visitInsn(OP_I2S) }\n', ''),
        # their imports go with their only uses: an unused import is an
        # error, and a mutant that does not compile proves nothing
        ('OP_I2B, OP_I2L, OP_I2S, ', 'OP_I2L, '),
    ], "SAM_NARROW_VALUE"),
]


def require(command, label, expected=None):
    result = run(command)
    if result.returncode or (expected is not None and result.stdout != expected):
        raise RuntimeError(f"ASSERT: {label}\n{result.stdout}\n{result.stderr}")
    return result


def run_clean(jar, verifier):
    with tempfile.TemporaryDirectory(prefix="sam-values-") as tmp:
        work = Path(tmp)
        require(["javac", "-d", str(work), str(ROOT / "scripts/classfile-verify/SamValues.java")], "SAM_FIXTURE")
        fixture = work / "fixture.jar"
        require(["jar", "cf", str(fixture), "-C", str(work), "fixture"], "SAM_FIXTURE")
        for name in ("bytes", "narrow"):
            source = ROOT / f"scripts/classfile-verify/sam_{name}.dawn"
            label = f"SAM_{name.upper()}"
            out = work / name
            program = work / f"{name}.jar"
            require(compiler_command(jar, "build", "--cp", str(fixture), str(source), "-o", str(program)), label + "_BUILD")
            with zipfile.ZipFile(program) as archive:
                archive.extractall(out)
            require([JAVA, "-XX:-UsePerfData", *ADD_EXPORTS, "-cp", f"{verifier}:{fixture}:{jar}", "Verify", str(out)], label + "_VERIFY")
            require([JAVA, "-XX:-UsePerfData", "-jar", str(program)], label + "_VALUE", label + "_OK\n")
        invalid = work / "bad.dawn"
        invalid.write_text('use java "fixture.SamValues"\npub fn main() -> Unit !io = { let _ = SamValues.bytesValue(() => "not bytes") }\n')
        rejected = run(compiler_command(jar, "build", "--cp", str(fixture), str(invalid), "-o", str(work / "bad.jar")))
        if rejected.returncode == 0 or "error" not in rejected.stdout + rejected.stderr:
            raise RuntimeError("ASSERT: SAM_BYTES_REJECT_STRING\n" + rejected.stdout + rejected.stderr)
    print("OK: SAM Bytes mapping, null boundary and signed return ranges")


def run_one_mutant(jar, verifier, variant):
    name, relative, edits, marker = variant
    with tempfile.TemporaryDirectory(prefix=f"sam-mutant-{name}-") as tmp:
        work = Path(tmp)
        for directory in ("selfhost", "compiler-plan"):
            shutil.copytree(ROOT / directory, work / directory)
        (work / "packages").symlink_to(ROOT / "packages", target_is_directory=True)
        source = work / "selfhost/src" / relative
        text = source.read_text()
        for old, new in edits:
            if text.count(old) != 1:
                raise RuntimeError(f"mutation anchor drifted: {relative}: {old!r}")
            text = text.replace(old, new)
        source.write_text(text)
        mutant = work / "compiler.jar"
        require(compiler_command(jar, "build", str(work / "selfhost"), "-o", str(mutant)), "SAM_MUTANT_COMPILE")
        result = run([sys.executable, str(Path(__file__).resolve()), str(mutant), str(verifier)])
        if result.returncode == 0 or f"RuntimeError: ASSERT: {marker}\n" not in result.stderr:
            raise RuntimeError(f"{name} mutant missed owning assertion\n{result.stdout}\n{result.stderr}")
        return f"PASS: compiling {name} mutant triggers only {marker}"


def mutants(jar, verifier):
    with ThreadPoolExecutor(max_workers=len(MUTANT_VARIANTS)) as pool:
        futures = [pool.submit(run_one_mutant, jar, verifier, v) for v in MUTANT_VARIANTS]
        for fut in futures:
            print(fut.result())


def main():
    jar, verifier = map(lambda p: Path(p).resolve(), sys.argv[1:3])
    extra = sys.argv[3:]
    if len(extra) == 2 and extra[0] == "--mutant-only":
        target = extra[1]
        for variant in MUTANT_VARIANTS:
            if variant[0] == target:
                print(run_one_mutant(jar, verifier, variant))
                return
        raise SystemExit(f"unknown SAM mutant: {target}")
    run_clean(jar, verifier)
    if "--mutants" in extra:
        mutants(jar, verifier)


if __name__ == "__main__":
    main()
