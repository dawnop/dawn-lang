#!/usr/bin/env python3
"""Build a private LSP with module-order and execution-count traces on stderr.

Production has no additional wire method or logging switch. The source root
may be a frozen cold worktree or the candidate; both get the same input trace.
The probes are the lsp-observe group of mutate.py, where the preflight proves
their anchors against HEAD; a frozen tree without an incremental workspace
still skips the prefix-stats probe, as it always did.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from cold import DAWN, HERE, ROOT, apply, owned, verify_native_dawnc_path


def _strip_java_deps(manifest_path):
    lines = []
    skip = False
    for raw in manifest_path.read_text().splitlines(keepends=True):
        stripped = raw.split("#", 1)[0].strip()
        if stripped.startswith("["):
            skip = stripped == "[java-deps]"
            if skip:
                continue
        if not skip:
            lines.append(raw)
    manifest_path.write_text("".join(lines))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=ROOT)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--cold", action="store_true",
                        help="force eviction before each analysis in the private candidate")
    parser.add_argument("--dawnc", default=None,
                        help="native ELF dawnc binary for zero-Java native build")
    args = parser.parse_args()
    dawnc_arg = args.dawnc if args.dawnc is not None else (os.environ.get("DAWNC_BIN", "") or None)
    resolved_dawnc = None
    if dawnc_arg is not None:
        try:
            resolved_dawnc = verify_native_dawnc_path(dawnc_arg)
        except ValueError as exc:
            print("lsp-observe: " + str(exc), file=sys.stderr)
            raise SystemExit(2)
        os.environ.pop("DAWN_SEED_CHAIN", None)
        os.environ.pop("DAWN_SEED", None)
    if args.output is None:
        parser.error("--output is required")
    source = args.source.resolve()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    fingerprints = {}
    for directory in ("selfhost", "compiler-plan"):
        shutil.copytree(source / directory, output / directory,
                        ignore=shutil.ignore_patterns("build", ".dawn"))
        for path in sorted((source / directory).rglob("*")):
            if path.is_file() and path.suffix in (".dawn", ".toml", ".lock"):
                fingerprints[str(path.relative_to(source))] = hashlib.sha256(path.read_bytes()).hexdigest()
    if resolved_dawnc is not None:
        shutil.copytree(source / "packages", output / "packages",
                        ignore=shutil.ignore_patterns("build", ".dawn"))
        _strip_java_deps(output / "selfhost/dawn.toml")
    else:
        (output / "packages").symlink_to(source / "packages", target_is_directory=True)
    probes = owned(runpy.run_path(str(HERE / "mutate.py"))["MUTATIONS"], "lsp-observe")
    rel = "selfhost/src/lsp/server.dawn"
    server = output / rel
    text = apply(server.read_text(), probes["inputs"], rel)
    (_, incremental, _), = probes["prefix-stats"]
    if incremental in text:
        text = apply(text, probes["prefix-stats"], rel)
        if args.cold:
            text = apply(text, probes["cold"], rel)
    elif args.cold:
        raise RuntimeError("--cold requires a candidate with an incremental workspace")
    server.write_text(text)
    if resolved_dawnc is not None:
        cdir = output / "c"
        artifact = output / "dawnc"
        env = os.environ.copy()
        env.pop("DAWN_SEED_CHAIN", None)
        env.pop("DAWN_SEED", None)
        env.setdefault("DAWN_STD", str(source / "std"))
        with (output / "build.log").open("w") as log:
            subprocess.run([resolved_dawnc, "emitc", str(output / "selfhost/src/nmain.dawn"),
                            "--split", str(cdir)],
                           cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=600)
            subprocess.run([str(ROOT / "scripts/cc-units.sh"), "-o", str(artifact), str(cdir)],
                           cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=600)
        shutil.rmtree(cdir, ignore_errors=True)
        backend = "native"
    else:
        artifact = output / "compiler.jar"
        with (output / "build.log").open("w") as log:
            subprocess.run([DAWN, "build", str(output / "selfhost"), "-o", str(artifact),
                            "--vendor", "org/objectweb/asm", "--vendor", "coursierapi"],
                           cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=600)
        backend = "jvm"
    (output / "metadata.json").write_text(json.dumps({
        "source": str(source), "sources": fingerprints, "forced_cold": args.cold,
        "backend": backend,
        "instrumented_server_sha256": hashlib.sha256(text.encode()).hexdigest(),
        "compiler_sha256": hashlib.sha256(artifact.read_bytes()).hexdigest(),
    }, indent=2) + "\n")


if __name__ == "__main__":
    main()
