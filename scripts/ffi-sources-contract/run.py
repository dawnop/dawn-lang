#!/usr/bin/env python3
"""Keep package C inputs, header isolation and backend selection observable.

Fixtures are generated in a private tree; F1's independent transcript remains
our value/ownership oracle. Every refusal and the collection mutant precede
the corresponding positive builds, and compiler failures must name a cause.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "scripts/ffi-sources-contract"
F1 = ROOT / "scripts/ffi-extern-contract"
NATIVE_DRIVER_CONTRACT = ROOT / "scripts/native_driver_contract.py"
DAWN = ROOT / "bin/dawn"
SJAR = ROOT / "build/dawn-selfhost.jar"
REAL_CC = shutil.which(os.environ.get("CC", "cc"))
REAL_WCC = shutil.which(os.environ.get("DAWN_WASM_CC", "clang-20"))
EXPECTED = (F1 / "expected.txt").read_text()


def detect_jobs():
    raw = os.environ.get("DAWN_FFI_CONTRACT_JOBS")
    if raw:
        n = int(raw)
        if n < 1:
            raise ValueError(f"DAWN_FFI_CONTRACT_JOBS must be >= 1: {raw}")
        return n
    avail = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
    return max(1, min(avail, 4))


def run(args, *, env=None, good=True):
    r = subprocess.run(list(map(str, args)), cwd=ROOT, env=env, capture_output=True, text=True)
    if good and r.returncode:
        raise AssertionError(f"command failed ({r.returncode}): {args}\n{r.stdout}{r.stderr}")
    return r


def verify_native_dawnc(candidate):
    path = Path(candidate)
    if not path.is_absolute():
        path = path if path.exists() else (ROOT / path)
    probe = subprocess.run(
        [sys.executable, "-B", str(NATIVE_DRIVER_CONTRACT), str(path)],
        cwd=ROOT,
        capture_output=True,
        text=True,
    )
    if probe.returncode != 0:
        sys.stderr.write(probe.stderr or probe.stdout)
        raise SystemExit(2)
    return probe.stdout.strip()


def resolve_jvm_commands():
    # Warm the selfhost JAR once, then ask bin/dawn for its exact java binary
    # so worker tasks skip repeating the full-tree SHA-256 stamp per call.
    run([DAWN, "--version"])
    java = run([DAWN], env=dict(os.environ, DAWN_LAUNCHER_PRINT_JAVA="1")).stdout.strip()
    assert java and SJAR.is_file(), (java, SJAR)
    fast = [java, "-XX:-UsePerfData", "-XX:TieredStopAtLevel=1", "-Xss512m", "-Xmx2g", "-XX:+UseSerialGC", "-jar", str(SJAR)]
    full = [java, "-XX:-UsePerfData", "-Xss512m", "-Xmx2g", "-XX:+UseSerialGC", "-jar", str(SJAR)]
    return java, fast, full


def ok(message):
    print("OK  " + message, flush=True)


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


def manifest(name, sources=(), deps=""):
    return f'schema = 1\nname = "{name}"\nversion = "1.0.0"\n' + deps + (
        "\n[native]\nsources = " + json.dumps(list(sources)) + "\n" if sources else "")


def fixtures(work):
    leaf, mid, app = (work / n for n in ["leaf", "mid", "app"])
    write(leaf / "dawn.toml", manifest("leaf", ["src/stub.c", "src/a/stub.c", "src/b/stub.c"]))
    dawn = (F1 / "roundtrip.dawn").read_text().replace("pub fn main()", "pub fn exercise()")
    dawn += '\npub fn marker() -> Int = 0\n' + '''fn a() -> Int !io = extern c "f2_a" else 11
fn b() -> Int !io = extern c "f2_b" else 22
test "package native inputs" {
  assert add(1) == 12
  assert a() == 11
  assert b() == 22
}
'''
    write(leaf / "src/api.dawn", dawn)
    stub = (F1 / "stub.c").read_text().replace('#include "dawn_ffi.h"', '#include "dawn_ffi.h"\n#include "nested/api.h"')
    write(leaf / "src/stub.c", stub.replace("x + 11", "x + F2_ADD"))
    write(leaf / "src/nested/api.h", '/* Preserve nested includes and search this package first. */\n#include "sqlite3.h"\n')
    write(leaf / "src/sqlite3.h", "/* A host sqlite3.h cannot supply this fixture value. */\n#define F2_ADD 11\n")
    write(leaf / "src/local.h", "/* The package root is a per-TU include directory. */\n#define F2_VALUE 11\n")
    write(leaf / "src/b/local.h", "/* This basename must not overwrite the package root. */\n#define F2_VALUE 22\n")
    for sub in ["a", "b"]:
        write(leaf / f"src/{sub}/stub.c", f'#include "dawn_ffi.h"\n#include "local.h"\nint64_t DAWN_EXTERN(f2_{sub})(void) {{ return F2_VALUE; }}\n')
    write(leaf / "src/unlisted.c", "#error an unlisted C input must not be compiled\n")
    write(mid / "dawn.toml", manifest("mid", ["src/stub.c"], '\n[deps]\nleaf = "../leaf"\n'))
    write(mid / "src/api.dawn", '''# Keep the C package transitive, alongside a second path to its leaf.
use leaf/api
fn number() -> Int !io = extern c "f2_mid" else 9
pub fn exercise() -> Unit !io = { if number() != 9 { panic("mid header") }
  api.exercise()
}
''')
    write(mid / "src/stub.c", '#include "dawn_ffi.h"\n#include "local.h"\nint64_t DAWN_EXTERN(f2_mid)(void) { return F2_VALUE; }\n')
    write(mid / "src/local.h", "/* Another package owns a different local.h. */\n#define F2_VALUE 9\n")
    write(work / "unused/dawn.toml", manifest("unused", ["src/poison.c"]))
    write(work / "unused/src/poison.c", "#error unused dependency compiled\n")
    write(work / "unused/src/api.dawn", "pub fn unused() -> Int = 0\n")
    write(app / "dawn.toml", manifest("app", ["src/stub.c"], '\n[deps]\nmid = "../mid"\nleaf = "../leaf"\nunused = "../unused"\n'))
    write(app / "src/main.dawn", '''# The direct and transitive leaf imports must share one C compilation.
use mid/api
use leaf/api as leaf
fn number() -> Int !io = extern c "f2_root" else 7
pub fn main() -> Unit !io = { if number() != 7 { panic("root header") }
  if leaf.marker() != 0 { panic("leaf import") }
  api.exercise()
}
test "root and dependencies" { assert number() == 7 }
''')
    write(app / "src/stub.c", '#include "dawn_ffi.h"\n#include "local.h"\n#ifdef __wasi__\nint64_t DAWN_EXTERN(f2_root)(void) { return F2_VALUE; }\n#else\nint64_t DAWN_EXTERN(f2_root)(void) { return F2_VALUE; }\n#endif\n')
    write(app / "src/local.h", "/* Root headers cannot overwrite dependency headers. */\n#define F2_VALUE 7\n")
    return app, mid, leaf


def compiler_wrapper(work):
    wrapper = work / "cc-wrapper"
    write(wrapper, '''#!/usr/bin/env python3
# Record actual compiler argv and optionally remove the staged public header.
import json, os, pathlib, subprocess, sys
args = sys.argv[1:]
wasm = any(a.startswith("--target=wasm") for a in args)
with open(os.environ["F2_CC_LOG"], "a") as stream:
    stream.write(json.dumps(args) + "\\n")
if os.environ.get("F2_BREAK_HEADER") and "-c" in args and any("/native/" in a and a.endswith(".c") for a in args):
    (pathlib.Path(args[args.index("-I") + 1]) / "dawn_ffi.h").unlink(missing_ok=True)
flags = []
if os.environ.get("F2_SAN") and not wasm:
    flags = ["-fsanitize=address,undefined", "-fno-omit-frame-pointer", "-fno-sanitize-recover=undefined", "-g"]
sys.exit(subprocess.call([os.environ["F2_REAL_WCC" if wasm else "F2_REAL_CC"], *flags, *args]))
''')
    wrapper.chmod(0o755)
    return wrapper


def task_env(base_env, work, name, extra=None):
    tdir = work / ("t-" + name)
    stage = tdir / "stage"
    stage.mkdir(parents=True, exist_ok=True)
    # Isolate dawnc's .o cache per task: cc-wrapper reads F2_SAN outside dawnc's
    # cache key, and concurrent tasks share the read-only ro/ fixture tree.
    env = dict(base_env, F2_CC_LOG=str(tdir / "cc.jsonl"), TMPDIR=str(stage),
               DAWN_CC_CACHE_DIR=str(tdir / "cc-cache"))
    if not env.get("DAWN_STD"):
        env["DAWN_STD"] = str(ROOT / "std")
    if extra:
        env.update(extra)
    return env, tdir


def entries(env):
    path = Path(env["F2_CC_LOG"])
    return [json.loads(s) for s in path.read_text().splitlines()] if path.exists() else []


def reset_log(env):
    Path(env["F2_CC_LOG"]).write_text("")


def reject(driver, app, env, label, message, *, before_cc=True):
    reset_log(env)
    r = run([driver, "build", app, "-o", app.parent / "rejected"], env=env, good=False)
    assert r.returncode and message in r.stdout + r.stderr, (label, r.returncode, r.stdout, r.stderr)
    if before_cc:
        assert entries(env) == [], (label, entries(env))
    return "control: " + label + " rejected for " + message


def controls(driver, base_env, work):
    env, tdir = task_env(base_env, work, "controls")
    app, mid, leaf = fixtures(tdir)
    msgs = []
    m = app / "dawn.toml"
    original = m.read_text()
    for label, old, new, message in [
        ("missing-file", "src/stub.c", "src/missing.c", "native source does not exist"),
        ("parent-segment", "src/stub.c", "src/../stub.c", "invalid native source"),
        ("absolute-source", "src/stub.c", "/src/stub.c", "invalid native source"),
        ("duplicate-source", '["src/stub.c"]', '["src/stub.c", "src/stub.c"]', "duplicate native source"),
        ("unknown-key", "sources =", "libs =", "unknown key `libs` in `[native]`"),
    ]:
        m.write_text(original.replace(old, new))
        msgs.append(reject(driver, app, env, label, message))
        m.write_text(original)
    stub = app / "src/stub.c"
    body = stub.read_text()
    stub.write_text(body + "int64_t DAWN_EXTERN(f2_mid)(void) { return 9; }\n")
    msgs.append(reject(driver, app, env, "two-package-symbol", "duplicate native symbol `f2_mid`"))
    stub.write_text(body.replace("int64_t DAWN_EXTERN(f2_root)", "bool DAWN_EXTERN(f2_root)"))
    msgs.append(reject(driver, app, env, "C-signature", "inconsistent native signature for `f2_root`"))
    stub.write_text("/* This source defines no stub. */\n")
    msgs.append(reject(driver, app, env, "missing-stub", "extern `f2_root` needs the package"))
    stub.write_text(body)
    main = app / "src/main.dawn"
    main_body = main.read_text()
    main.write_text(main_body + '\nfn conflicting(x: Float) -> Float !io = extern c "f2_root" else x\n')
    msgs.append(reject(driver, app, env, "Dawn-signature", "inconsistent native signature for `f2_root`"))
    main.write_text(main_body)
    standalone = tdir / "standalone.dawn"
    standalone.write_text('# A single file has no manifest.\nfn f() -> Int !io = extern c "f2_absent" else 0\npub fn main() -> Unit !io = println(show(f()))\n')
    msgs.append(reject(driver, standalone, env, "no-manifest", "extern `f2_absent` needs the package"))
    for path in [app / "src/stub.c", app / "src/local.h"]:
        text = path.read_text()
        outside = tdir / "outside"
        outside.write_text(text)
        path.unlink()
        path.symlink_to(outside)
        msgs.append(reject(driver, app, env, "symlink-" + path.suffix, "symbolic link in package tree"))
        path.unlink()
        path.write_text(text)
    nested = leaf / "src/nested"
    nested.rename(leaf / "saved-nested")
    nested.symlink_to(leaf / "saved-nested", target_is_directory=True)
    msgs.append(reject(driver, app, env, "symlink-directory", "symbolic link in package tree"))
    nested.unlink()
    (leaf / "saved-nested").rename(nested)
    (mid / "src").rename(mid / "saved-src")
    (mid / "src").symlink_to(mid / "saved-src", target_is_directory=True)
    msgs.append(reject(driver, app, env, "symlink-src-root", "symbolic link in native package tree"))
    (mid / "src").unlink()
    (mid / "saved-src").rename(mid / "src")
    msgs.append(reject(driver, app, dict(env, F2_BREAK_HEADER="1"), "missing-staged-ffi-header", "dawn_ffi.h", before_cc=False))
    return msgs


def collection_mutant_native(driver, app, work, base_env, jobs):
    env, tdir = task_env(base_env, work, "omit-transitive")
    tree = tdir / "tree"
    native_entry = run([sys.executable, "-B", ROOT / "scripts/native-source-tree.py", tree]).stdout.strip()
    run([sys.executable, HERE / "mutate.py", "omit-transitive", tree])
    units = tdir / "units"
    mutant_bin = tdir / "dawnc-mutant"
    build_env = dict(os.environ, CC=REAL_CC, CC_JOBS=str(max(1, jobs)))
    build_env.pop("DAWN_SEED_CHAIN", None)
    build_env.pop("DAWN_SEED", None)
    run([driver, "emitc", native_entry, "--split", units], env=build_env)
    run([ROOT / "scripts/cc-units.sh", "-o", mutant_bin, units], env=build_env)
    reset_log(env)
    r = run([mutant_bin, "build", app, "-o", tdir / "mutant"], env=env, good=False)
    assert r.returncode and "extern `f1_add` needs the package" in r.stdout + r.stderr, r.stdout + r.stderr
    assert entries(env) == []
    return "mutant: omitting the transitive leaf collection fails its real build before cc"


def collection_mutant(app, work, base_env, java_bin, dawn_full):
    env, tdir = task_env(base_env, work, "omit-transitive")
    tree = tdir / "tree"
    shutil.copytree(ROOT / "selfhost", tree / "selfhost")
    for dep in ["compiler-plan", "packages"]:
        (tree / dep).symlink_to(ROOT / dep, target_is_directory=True)
    run([sys.executable, HERE / "mutate.py", "omit-transitive", tree])
    jar = tree / "mutant.jar"
    run([*dawn_full, "build", tree / "selfhost/src/nmain.dawn", "-o", jar], env=env)
    reset_log(env)
    r = run([java_bin, "-XX:-UsePerfData", "-XX:TieredStopAtLevel=1", "-Xss512m", "-Xmx2g", "-XX:+UseSerialGC",
             "-jar", jar, "build", app, "-o", tdir / "mutant"], env=env, good=False)
    assert r.returncode and "extern `f1_add` needs the package" in r.stdout + r.stderr, r.stdout + r.stderr
    assert entries(env) == []
    return "mutant: omitting the transitive leaf collection fails its real build before cc"


def transcript(result):
    assert result.stdout == EXPECTED, (result.stdout, EXPECTED, result.stderr)
    assert result.stderr == "", result.stderr


def compiled_sources(env, *, inline, wasm=False):
    rows = entries(env)
    stubs = [r for r in rows if "-c" in r and any("/native/" in a and a.endswith(".c") for a in r)]
    assert len(stubs) == 5, stubs
    paths = [next(a for a in r if a.endswith(".c")) for r in stubs]
    assert len(paths) == len(set(paths)), paths
    assert [Path(p).relative_to(Path(p).parents[2]).as_posix() for p in paths if "/a/" in p or "/b/" in p] == ["src/a/stub.c", "src/b/stub.c"]
    for row in stubs:
        for flag in ["-std=c11", "-fwrapv", "-fno-strict-aliasing", "-ffp-contract=off", "-O2"]:
            assert flag in row, row
        assert ("-DDAWN_RT_INLINE_RC" in row) == inline, row
        assert any(a.startswith("--target=wasm") for a in row) == wasm, row
        if wasm:
            assert "-fwasm-exceptions" in row, row
    assert not any("unlisted.c" in a or "poison.c" in a for r in rows for a in r)
    return [p.split("/src/", 1)[1] for p in paths]


def pos_native_variant(driver, app, work, base_env, label, extra, inline):
    current, tdir = task_env(base_env, work, "pos-" + label, extra)
    reset_log(current)
    binary = tdir / label
    run([driver, "build", app, "-o", binary], env=current)
    order = compiled_sources(current, inline=inline)
    transcript(run([binary], env=current))
    return order, "native " + label + ": F1 transcript, isolated headers, stable diamond collection"


def pos_driver_run(driver, app, work, base_env):
    env, _ = task_env(base_env, work, "pos-run")
    reset_log(env)
    transcript(run([driver, "run", app], env=env))
    compiled_sources(env, inline=True)
    return "run uses the same package C source plan"


def pos_driver_test(driver, target, label, work, base_env):
    env, _ = task_env(base_env, work, "pos-test-" + label, {"F2_SAN": "1"})
    reset_log(env)
    r = run([driver, "test", target], env=env)
    assert "test(s) passed" in r.stdout and "FAIL" not in r.stdout, r.stdout + r.stderr
    assert any("/native/" in a for row in entries(env) for a in row)


def pos_emitc(driver, app, leaf, work, base_env):
    env, tdir = task_env(base_env, work, "pos-emitc")
    reset_log(env)
    emitted = tdir / "manual.c"
    r = run([driver, "emitc", app, "-o", emitted], env=env)
    assert r.stdout == "" and "DAWN_EXTERN(f1_add)" in emitted.read_text()
    for path in [app / "src/stub.c", leaf / "src/stub.c", leaf / "src/a/stub.c", leaf / "src/b/stub.c"]:
        assert "note: native source: " + str(path) in r.stderr, r.stderr
    assert "headers: " + str(leaf / "src") in r.stderr
    assert entries(env) == []
    return "manual emitc reports package sources and include directories without invoking cc"


def pos_wasm(driver, app, work, base_env):
    env, tdir = task_env(base_env, work, "pos-wasm")
    reset_log(env)
    wasm = tdir / "path.wasm"
    run([driver, "build", "--target", "wasm", app, "-o", wasm], env=env)
    compiled_sources(env, inline=False, wasm=True)
    transcript(run(["node", "--no-warnings", ROOT / "scripts/wasm-contract/runwasi.mjs", wasm], env=env))
    return "wasm compiles every actual package stub and runs the F1 transcript"


def pos_jvm_fallbacks(dawn_fast, work, base_env):
    env, tdir = task_env(base_env, work, "pos-jvm")
    app, _, leaf = fixtures(tdir)
    reset_log(env)
    transcript(run([*dawn_fast, "run", app], env=env))
    for target in [app, leaf]:
        r = run([*dawn_fast, "test", target], env=env)
        assert "test(s) passed" in r.stdout, r.stdout + r.stderr
    assert entries(env) == []
    c_inputs = [path for path in leaf.rglob("*.c")]
    for path in c_inputs:
        path.rename(path.with_suffix(".hidden"))
    transcript(run([*dawn_fast, "run", app], env=env))
    for path in c_inputs:
        path.with_suffix(".hidden").rename(path)
    native_only = leaf / "src/api.dawn"
    original = native_only.read_text()
    native_only.write_text(original.replace('extern c "f1_add" else fallback_int(x)', 'extern c "f1_add"'))
    r = run([*dawn_fast, "run", app], env=env, good=False)
    assert r.returncode and "has no fallback body and the JVM backend has no C" in r.stdout + r.stderr
    native_only.write_text(original)
    assert entries(env) == []
    return "JVM uses transitive package fallbacks, refuses absent fallbacks and never invokes cc"


def url_contract(driver, app, leaf, work, base_env, pkghash_cmd, jvm_cmd=None):
    env, tdir = task_env(base_env, work, "url", {"DAWN_PKG_CACHE": str(work / "cache-url")})
    msgs = []
    archive_tree = tdir / "archive"
    shutil.copytree(leaf, archive_tree / "packages/leaf")
    hash = run([*pkghash_cmd, "__pkghash", archive_tree], env=env).stdout.strip()
    assert hash.startswith("d1:") and len(hash) == 67, hash
    archive = tdir / "sources.tar.gz"
    with tarfile.open(archive, "w:gz") as tar:
        tar.add(archive_tree, arcname="bundle")
    url_app = tdir / "urlapp"
    shutil.copytree(app, url_app)
    write(url_app / "dawn.toml", manifest("urlapp", ["src/stub.c"], f'''\n[deps.leaf]
url = "{archive.as_uri()}"
version = "1.0.0"
hash = "{hash}"
subdir = "packages/leaf"
'''))
    write(url_app / "src/main.dawn", '''# The identical leaf is consumed through url plus subdir.
use leaf/api
fn number() -> Int !io = extern c "f2_root" else 7
pub fn main() -> Unit !io = { if number() != 7 { panic("root header") }
  api.exercise()
}
''')
    # A one-byte C or header change must invalidate the declared d1 lock.
    cached = Path(env["DAWN_PKG_CACHE"]) / ("d1-" + hash[3:])
    run([driver, "check", url_app], env=env)
    assert (cached / "packages/leaf/src/stub.c").is_file(), list(cached.rglob("*"))
    for rel in ["stub.c", "nested/api.h"]:
        path = cached / "packages/leaf/src" / rel
        original = path.read_bytes()
        path.write_bytes(original[:-1] + b" ")
        reset_log(env)
        r = run([driver, "build", url_app, "-o", tdir / "rejected-url"], env=env, good=False)
        assert entries(env) == []
        assert r.returncode and ("hash mismatch" in r.stdout + r.stderr or "does not match its own name" in r.stdout + r.stderr), r.stdout + r.stderr
        path.write_bytes(original)
        msgs.append("control: one byte in url " + rel + " fails the d1 lock")
    before = run([driver, "version", "-m", url_app], env=env).stdout
    for rel in ["stub.c", "nested/api.h"]:
        path = archive_tree / "packages/leaf/src" / rel
        original = path.read_bytes()
        path.write_bytes(original[:-1] + b" ")
        changed_hash = run([*pkghash_cmd, "__pkghash", archive_tree], env=env).stdout.strip()
        assert changed_hash != hash
        # Build information's s1/b1 check uses a path package so the changed
        # content can be read after the url lock has correctly refused it.
        local_manifest = manifest("urlapp", ["src/stub.c"], f'\n[deps]\nleaf = "{archive_tree / "packages/leaf"}"\n')
        url_manifest = (url_app / "dawn.toml").read_text()
        (url_app / "dawn.toml").write_text(local_manifest)
        changed = run([driver, "version", "-m", url_app], env=env).stdout
        path.write_bytes(original)
        unchanged = run([driver, "version", "-m", url_app], env=env).stdout
        assert changed != unchanged and "s1:" in changed and "b1:" in changed, (before, changed, unchanged)
        (url_app / "dawn.toml").write_text(url_manifest)
        msgs.append("one byte in " + rel + " changes d1, source s1 and build b1")
    for wasm in [False, True]:
        out = tdir / ("url.wasm" if wasm else "url-native")
        run([driver, "build", *(["--target", "wasm"] if wasm else []), url_app, "-o", out], env=env)
        command = ["node", "--no-warnings", ROOT / "scripts/wasm-contract/runwasi.mjs", out] if wasm else [out]
        transcript(run(command, env=env))
    if jvm_cmd is not None:
        reset_log(env)
        transcript(run([*jvm_cmd, "run", url_app], env=env))
        assert entries(env) == []
        msgs.append("url plus subdir: same package builds and runs on native, wasm and JVM")
    else:
        msgs.append("url plus subdir: same package builds and runs on native and wasm (--skip-jvm)")
    return msgs


def url_jvm_only(app, leaf, work, base_env, dawn_fast):
    env, tdir = task_env(base_env, work, "url-jvm", {"DAWN_PKG_CACHE": str(work / "cache-url-jvm")})
    archive_tree = tdir / "archive"
    shutil.copytree(leaf, archive_tree / "packages/leaf")
    hash = run([*dawn_fast, "__pkghash", archive_tree], env=env).stdout.strip()
    assert hash.startswith("d1:") and len(hash) == 67, hash
    archive = tdir / "sources.tar.gz"
    with tarfile.open(archive, "w:gz") as tar:
        tar.add(archive_tree, arcname="bundle")
    url_app = tdir / "urlapp"
    shutil.copytree(app, url_app)
    write(url_app / "dawn.toml", manifest("urlapp", ["src/stub.c"], f'''\n[deps.leaf]
url = "{archive.as_uri()}"
version = "1.0.0"
hash = "{hash}"
subdir = "packages/leaf"
'''))
    write(url_app / "src/main.dawn", '''# The identical leaf is consumed through url plus subdir.
use leaf/api
fn number() -> Int !io = extern c "f2_root" else 7
pub fn main() -> Unit !io = { if number() != 7 { panic("root header") }
  api.exercise()
}
''')
    reset_log(env)
    transcript(run([*dawn_fast, "run", url_app], env=env))
    assert entries(env) == []
    return "url plus subdir: same package runs on JVM without invoking cc"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--no-mutant", action="store_true")
    parser.add_argument("--dawnc", default=None)
    parser.add_argument("--skip-jvm", action="store_true")
    parser.add_argument("--jvm-only", action="store_true")
    args = parser.parse_args()

    if args.skip_jvm and args.jvm_only:
        print("error: --skip-jvm and --jvm-only are mutually exclusive", file=sys.stderr)
        raise SystemExit(2)
    if args.dawnc == "":
        print("error: --dawnc requires a non-empty path", file=sys.stderr)
        raise SystemExit(2)

    raw_dawnc = args.dawnc if args.dawnc is not None else os.environ.get("DAWNC_BIN", "")
    if args.jvm_only and raw_dawnc:
        print("error: --jvm-only cannot be combined with --dawnc / DAWNC_BIN", file=sys.stderr)
        raise SystemExit(2)
    if args.skip_jvm and not raw_dawnc:
        print("error: --skip-jvm requires --dawnc or DAWNC_BIN", file=sys.stderr)
        raise SystemExit(2)

    start = time.monotonic()
    jobs = detect_jobs()
    verified_dawnc = None
    if args.dawnc is not None or (args.skip_jvm and raw_dawnc):
        verified_dawnc = verify_native_dawnc(raw_dawnc)
    if args.skip_jvm:
        os.environ.pop("DAWN_SEED_CHAIN", None)
        os.environ.pop("DAWN_SEED", None)
        java_bin = dawn_fast = dawn_full = None
    else:
        java_bin, dawn_fast, dawn_full = resolve_jvm_commands()

    if not args.jvm_only:
        assert REAL_CC and REAL_WCC, "native and WASI C compilers are required"

    with tempfile.TemporaryDirectory(prefix="ffi-sources.", dir=os.environ.get("TMPDIR")) as directory:
        work = Path(directory)
        # Read-only fixture tree shared across non-mutating native/wasm/mutant tasks.
        ro_app, _, ro_leaf = fixtures(work / "ro")
        wrapper = compiler_wrapper(work)
        base_env = dict(os.environ, CC=str(wrapper), DAWN_WASM_CC=str(wrapper),
                        F2_REAL_CC=REAL_CC or "", F2_REAL_WCC=REAL_WCC or "",
                        DAWN_PKG_CACHE=str(work / "cache"),
                        ASAN_OPTIONS="detect_leaks=1:halt_on_error=1", UBSAN_OPTIONS="halt_on_error=1")
        if args.jvm_only:
            with ThreadPoolExecutor(max_workers=min(jobs, 2)) as pool:
                jvm_f = pool.submit(pos_jvm_fallbacks, dawn_fast, work, base_env)
                url_f = pool.submit(url_jvm_only, ro_app, ro_leaf, work, base_env, dawn_fast)
                ok(jvm_f.result())
                ok(url_f.result())
            print(f"ffi sources contract (--jvm-only): OK ({time.monotonic() - start:.1f}s)", flush=True)
            return

        driver = verified_dawnc or raw_dawnc
        if not driver:
            driver = work / "dawnc"
            run([DAWN, "__emitc", ROOT / "selfhost/src/nmain.dawn", "--split", work / "units"])
            run([ROOT / "scripts/cc-units.sh", "-o", driver, work / "units"])
        variants = [
            ("plain", {"DAWN_NO_INLINE_RC": "1"}, False),
            ("inline", {"DAWN_NO_INLINE_RC": ""}, True),
            ("san", {"DAWN_NO_INLINE_RC": "1", "F2_SAN": "1"}, False),
            ("san-inline", {"DAWN_NO_INLINE_RC": "", "F2_SAN": "1"}, True),
        ]
        pkghash_cmd = [driver] if args.skip_jvm else dawn_fast
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            # Start the longest build (collection_mutant) first for balanced tail latency.
            if args.no_mutant:
                mut_f = None
            elif args.skip_jvm:
                mut_f = pool.submit(collection_mutant_native, driver, ro_app, work, base_env, max(1, jobs // 2))
            else:
                mut_f = pool.submit(collection_mutant, ro_app, work, base_env, java_bin, dawn_full)
            ctrl_f = pool.submit(controls, driver, base_env, work)
            url_f = pool.submit(url_contract, driver, ro_app, ro_leaf, work, base_env,
                                pkghash_cmd, None if args.skip_jvm else dawn_fast)
            jvm_f = None if args.skip_jvm else pool.submit(pos_jvm_fallbacks, dawn_fast, work, base_env)
            variant_fs = [pool.submit(pos_native_variant, driver, ro_app, work, base_env, *v) for v in variants]
            run_f = pool.submit(pos_driver_run, driver, ro_app, work, base_env)
            test_app_f = pool.submit(pos_driver_test, driver, ro_app, "app", work, base_env)
            test_leaf_f = pool.submit(pos_driver_test, driver, ro_leaf, "leaf", work, base_env)
            emitc_f = pool.submit(pos_emitc, driver, ro_app, ro_leaf, work, base_env)
            wasm_f = pool.submit(pos_wasm, driver, ro_app, work, base_env)

            # Emit results in exact original order; any failure raises and fails closed.
            for msg in ctrl_f.result():
                ok(msg)
            if mut_f is not None:
                ok(mut_f.result())
            reference_order = None
            for vf in variant_fs:
                order, msg = vf.result()
                if reference_order is None:
                    reference_order = order
                assert order == reference_order
                ok(msg)
            ok(run_f.result())
            test_app_f.result()
            test_leaf_f.result()
            ok("package and dependency tests compile their stubs under ASan/UBSan/LSan")
            ok(emitc_f.result())
            ok(wasm_f.result())
            if jvm_f is not None:
                ok(jvm_f.result())
            for msg in url_f.result():
                ok(msg)
        assert not list((work / "ro").rglob(".dawn")), (
            "shared read-only fixture tree received unexpected .dawn artifacts"
        )
    suffix = " (--skip-jvm)" if args.skip_jvm else ""
    print(f"ffi sources contract{suffix}: OK ({time.monotonic() - start:.1f}s)", flush=True)


if __name__ == "__main__":
    main()
