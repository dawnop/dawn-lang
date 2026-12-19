#!/usr/bin/env python3
"""Test SQLite through real Dawn code, package manifests and the public ABI.

Native and backend legs fit their existing CI jobs. Sanitized SQLite is built
once per compiler/target/source/options key, reused by both RC configurations
and all mutants; cold caches run the same assertions. Every mutant must build
successfully before a named assertion or sanitizer cause can kill it.
"""
import argparse
from collections import deque
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
import json
import os

# JAR build or JVM artifact oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

from fixtures import LOCK, digest, prepare, prepare_engine

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "scripts/sqlite-contract"
PACKAGE = ROOT / "packages/sqlite"
NATIVE_DRIVER_CONTRACT = ROOT / "scripts/native_driver_contract.py"
DAWN = ROOT / "bin/dawn"
CC = shutil.which(os.environ.get("CC", "clang-20")) or shutil.which("cc")
SAN = ["-fsanitize=address,undefined", "-fno-omit-frame-pointer", "-fno-sanitize-recover=undefined", "-g"]


def run(args, *, env=None, good=True, cwd=None):
    r = subprocess.run(list(map(str, args)), cwd=cwd or ROOT, env=env, capture_output=True, text=True)
    if good and r.returncode:
        raise AssertionError(f"command failed ({r.returncode}): {args}\n{r.stdout}{r.stderr}")
    return r


def ok(message):
    print("OK  " + message, flush=True)


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


def engine(work, cache, sanitized, key="sqlite"):
    flags = ["-std=c11", "-O1", "-fPIC", "-shared", "-DSQLITE_ENABLE_FTS5", * (SAN if sanitized else [])]
    identity = {"source": LOCK[key]["source_sha256"], "compiler": str(Path(CC).resolve()),
                "version": run([CC, "--version"]).stdout, "target": run([CC, "-dumpmachine"]).stdout,
                "flags": flags}
    key = hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()
    target = cache / "engine" / key
    target.mkdir(parents=True, exist_ok=True)
    library = target / "libsqlite3.so.0"
    with (target / "lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        info = target / "artifact.json"
        if library.exists() and info.exists() and json.loads(info.read_text()).get("sha256") == digest(library):
            ok("engine cache hit: " + ("san" if sanitized else "plain"))
        else:
            start = time.monotonic()
            partial = target / "engine.tmp.so"
            run([CC, *flags, work / "sqlite3.c", "-lm", "-o", partial])
            partial.replace(library)
            info.write_text(json.dumps({"identity": identity, "sha256": digest(library)}, sort_keys=True))
            ok(f"engine cold compile: {'san' if sanitized else 'plain'} {time.monotonic() - start:.2f}s")
    return library


def wrapper(work):
    path = work / "cc-wrapper"
    write(path, '''#!/usr/bin/env python3
# The driver still chooses every input and option; add instrumentation to all TUs.
import fcntl, hashlib, json, os, subprocess, sys
from pathlib import Path

args = sys.argv[1:]
with open(os.environ["F3_CC_LOG"], "a") as f:
    f.write(json.dumps(args) + "\\n")
san_flags = []
if os.environ.get("F3_SAN"):
    san_flags = ["-fsanitize=address,undefined", "-fno-omit-frame-pointer", "-fno-sanitize-recover=undefined", "-g"]
link_flags = []
if "-c" not in args and os.environ.get("F3_LOADER_OBJECT"):
    link_flags = [os.environ["F3_LOADER_OBJECT"], "-Wl,--wrap=dlopen,--wrap=dlsym"]

cache_root = os.environ.get("F3_RT_OBJ_CACHE")
rewritten_args = list(args)
if cache_root and "-c" not in args:
    rt_indices = [i for i, a in enumerate(args) if os.path.basename(a) == "dawn_rt.c"]
    if len(rt_indices) == 1:
        rt_idx = rt_indices[0]
        rt_c = Path(args[rt_idx])
        if rt_c.is_file():
            rt_dir = rt_c.parent
            compile_flags = []
            norm_flags = []
            i = 0
            while i < len(args):
                a = args[i]
                if a == "-o" and i + 1 < len(args):
                    i += 2
                    continue
                if a == "-I" and i + 1 < len(args):
                    inc = args[i + 1]
                    compile_flags.extend(["-I", inc])
                    norm_flags.extend(["-I", "<rt_dir>" if Path(inc) == rt_dir else inc])
                    i += 2
                    continue
                if a == "-pthread" or (a.startswith(("-std=", "-O", "-f", "-D", "-W", "-g", "--target=", "-m")) and not a.startswith("-Wl,")):
                    compile_flags.append(a)
                    norm_flags.append(a)
                i += 1
            h = hashlib.sha256()
            h.update(json.dumps([os.environ["F3_REAL_CC"], san_flags, norm_flags]).encode())
            for hdr_name in ("dawn_rt.c", "dawn_rt.h", "dawn_ffi.h"):
                hp = rt_dir / hdr_name
                if hp.is_file():
                    h.update(b"\\0" + hdr_name.encode() + b"\\0")
                    h.update(hp.read_bytes())
            key = h.hexdigest()
            cdir = Path(cache_root)
            cdir.mkdir(parents=True, exist_ok=True)
            cached = cdir / (key + ".o")
            with open(cdir / (key + ".lock"), "w") as lk:
                fcntl.flock(lk, fcntl.LOCK_EX)
                if not cached.is_file():
                    tmp_obj = cdir / (key + ".tmp.o")
                    cmd = [os.environ["F3_REAL_CC"], *san_flags, *compile_flags, "-c", str(rt_c), "-o", str(tmp_obj)]
                    rc = subprocess.call(cmd)
                    if rc != 0:
                        if tmp_obj.exists():
                            tmp_obj.unlink()
                        sys.exit(rc)
                    tmp_obj.replace(cached)
            rewritten_args[rt_idx] = str(cached)

sys.exit(subprocess.call([os.environ["F3_REAL_CC"], *san_flags, *link_flags, *rewritten_args]))
''')
    path.chmod(0o755)
    return path


def native_package(work, name, simple, probe, mode="all"):
    tree = work / name
    shutil.copytree(PACKAGE, tree / "packages/sqlite")
    pkg = tree / "packages/sqlite"
    native = (HERE / "native.dawn").read_text()
    if mode in ("fts", "commit"):
        native = native[:native.index("pub fn main()")]
        native += '''pub fn main() -> Unit !io = {
  let result: Result[Unit, ForeignError] = with_db(":memory:", db => {
    FOCUSED_CALL
    Ok(())
  })
  demand(result)
  println("sqlite native: OK")
}
'''.replace("FOCUSED_CALL", "exercise_fts(db, simple_path(), probe_path())" if mode == "fts" else "exercise_commit_failure(db)")
    source = pkg / "src/sqlite.dawn"
    source.write_text(source.read_text() + "\n" + native + "\n" + (HERE / "fts.dawn").read_text() +
                      '\nfn simple_path() -> String = ' + json.dumps(str(simple)) +
                      '\nfn probe_path() -> String = ' + json.dumps(str(probe)) +
                      '\nfn test_path() -> String = ' + json.dumps(str(tree / "fixture.db")) + "\n")
    return tree, pkg


def build(driver, pkg, binary, env, inline=False, sanitized=False):
    current = dict(env, DAWN_NO_INLINE_RC="" if inline else "1", F3_SAN="1" if sanitized else "",
                   F3_CC_LOG=str(Path(binary).with_name(Path(binary).name + ".cc.jsonl")))
    Path(current["F3_CC_LOG"]).write_text("")
    run([driver, "build", pkg / "src/sqlite.dawn", "-o", binary], env=current)
    rows = [json.loads(line) for line in Path(current["F3_CC_LOG"]).read_text().splitlines()]
    stubs = [row for row in rows if "-c" in row and any(a.endswith("sqlite_stub.c") for a in row)]
    assert len(stubs) == 1, rows
    assert ("-DDAWN_RT_INLINE_RC" in stubs[0]) == inline, stubs
    return current


def execute(binary, env, loader, library=None, mode=None, good=True):
    current = dict(env)
    if library:
        current["F3_SQLITE_LIBRARY"] = str(library)
    if mode:
        current["F3_LOADER_MODE"] = mode
    return run([binary], env=current, good=good, cwd=binary.parent)


def ordered_cases(items, jobs, worker):
    """Bound independent private cases and expose results in registry order."""
    if jobs not in (1, 2):
        raise ValueError("SQLite native jobs must be one or two")
    if jobs == 1:
        for item in items:
            yield worker(item)
        return
    iterator = iter(items)
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        pending = deque()
        try:
            for _ in range(jobs):
                item = next(iterator, None)
                if item is not None:
                    pending.append(pool.submit(worker, item))
            while pending:
                result = pending.popleft().result()
                yield result
                item = next(iterator, None)
                if item is not None:
                    pending.append(pool.submit(worker, item))
        finally:
            for future in pending:
                future.cancel()


def native(driver, work, cache, env, jobs=1):
    simple = prepare(cache / "downloads", work)
    probe = work / "sql_gate.so"
    loader = work / "loader.o"
    baseline_source = work / "baseline-source"
    prepare_engine(cache / "downloads", baseline_source, "baseline")
    if jobs > 1:
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            f_probe = pool.submit(run, [CC, "-shared", "-fPIC", "-I", work, HERE / "sql_gate.c", "-o", probe])
            f_loader = pool.submit(run, [CC, "-c", HERE / "loader.c", "-o", loader])
            f_plain = pool.submit(engine, work, cache, False)
            f_san = pool.submit(engine, work, cache, True)
            f_base = pool.submit(engine, baseline_source, cache, False, "baseline")
            f_probe.result()
            f_loader.result()
            plain = f_plain.result()
            san = f_san.result()
            baseline = f_base.result()
    else:
        run([CC, "-shared", "-fPIC", "-I", work, HERE / "sql_gate.c", "-o", probe])
        run([CC, "-c", HERE / "loader.c", "-o", loader])
        plain = engine(work, cache, False)
        san = engine(work, cache, True)
        baseline = engine(baseline_source, cache, False, "baseline")
    env = dict(env, F3_LOADER_OBJECT=str(loader))
    # The two loader failures are standalone executions of the actual open entry.
    tree = work / "loader-failures"
    shutil.copytree(PACKAGE, tree)
    source = tree / "src/sqlite.dawn"
    source.write_text(source.read_text() + '''
pub fn main() -> Unit !io = match sq_open(":memory:", false) {
  Err(e) -> println(e.kind)
  Ok(db) -> { let _ = sq_close(db)
    panic("loader unexpectedly accepted") }
}
''')
    binary = work / "loader-check"
    current = build(driver, tree, binary, env)
    for mode, expected in [("no-library", "sqlite.no_library"), ("no-symbol", "sqlite.no_symbol")]:
        r = execute(binary, current, loader, mode=mode)
        assert r.stdout == expected + "\n" and r.stderr == "", (mode, r.stdout, r.stderr)
        ok("loader failure Result: " + expected)
    failures = {
        "static": r"AddressSanitizer: heap-use-after-free",
        "column-delayed": r"AddressSanitizer: heap-use-after-free",
        "leak-finalize": r"LeakSanitizer: detected memory leaks",
        "double-finalize": r"AddressSanitizer: (heap-use-after-free|attempting double-free)|sqlite3.c:[0-9]+:[0-9]+: runtime error:",
        "stale-token": "panic: token-not-reused",
        "parent": "panic: parent-handle: accepted",
        "row-state": "panic: column-before-row: sqlite.no_memory",
        "bind-range": "panic: wide-bind: sqlite.error",
        "column-range": "panic: negative-column: accepted",
        "utf8": "panic: utf8: accepted",
        "text-nul": "panic: value-5",
        "int-width": "panic: value-0",
        "null": "panic: value-6",
        "empty-label": "panic: sqlite.statement_state",
        "path-nul": "panic: nul-path: accepted",
        "sql-nul": "panic: nul-sql: accepted",
        "entry-nul": "panic: nul-entry: sqlite.extension",
        "empty-path": "panic: sqlite.embedded_nul",
        "autocommit": "panic: error-data-rollback",
        "panic-rollback": "panic: panic-rollback",
        "commit-rollback": "panic: commit-error-rollback",
        "nested-rollback": "panic: nested: accepted",
        "sql-load": "sql load_extension was enabled during C loading",
        "no-simple": "no such tokenizer: simple",
        "swallow-extension": "panic: empty-entry: accepted",
    }
    def mutant_case(item):
        name, expected = item
        mode = "fts" if name == "no-simple" else "commit" if name == "commit-rollback" else "all"
        tree, pkg = native_package(work, "mutant-" + name, simple, probe, mode)
        run([sys.executable, HERE / "mutate.py", name, tree])
        # A mutant compiler or C syntax failure is never evidence of detection.
        binary = tree / "program"
        current = build(driver, pkg, binary, env, sanitized=True)
        r = execute(binary, current, loader, san, good=False)
        log_dir = Path(os.environ.get("SQLITE_CONTRACT_LOG_DIR", work))
        log_dir.mkdir(parents=True, exist_ok=True)
        (log_dir / (name + ".log")).write_text(r.stdout + r.stderr)
        assert r.returncode and re.search(expected, r.stdout + r.stderr), (name, expected, r.returncode, r.stdout, r.stderr)
        return "negative control " + name + ": exit " + str(r.returncode) + ", " + expected
    for message in ordered_cases(failures.items(), jobs, mutant_case):
        ok(message)
    cleanup_pkg = work / "cleanup-panic"
    shutil.copytree(PACKAGE, cleanup_pkg)
    source = cleanup_pkg / "src/sqlite.dawn"
    source.write_text(source.read_text() + "\n" + (HERE / "cleanup_panic.dawn").read_text())
    binary = work / "cleanup-panic-program"
    current = build(driver, cleanup_pkg, binary, env, sanitized=True)
    r = execute(binary, current, loader, san)
    assert r.stdout == "cleanup panic preserved\n", (r.stdout, r.stderr)
    assert r.stderr.startswith("sqlite cleanup: sqlite.invalid_handle: ") and r.stderr.count("\n") == 1, r.stderr
    ok("panic cleanup failure is reported while the original panic survives")
    # Only after proving each detector can turn red do we accept the originals.
    positives = [
        ("plain", None, False, False),
        ("baseline", baseline, False, False),
        ("inline", plain, False, True),
        ("san", san, True, False),
        ("san-inline", san, True, True),
    ]

    def positive_case(item):
        label, library, sanitized, inline = item
        tree, pkg = native_package(work, "positive-" + label, simple, probe)
        binary = tree / "program"
        current = build(driver, pkg, binary, env, inline=inline, sanitized=sanitized)
        r = execute(binary, current, loader, library)
        assert r.stdout == "sqlite native: OK\n" and r.stderr == "", (r.stdout, r.stderr)
        return "native " + label + ": values, handles, cleanup, transactions, WAL/BUSY and real simple FTS"

    for message in ordered_cases(positives, jobs, positive_case):
        ok(message)


def fallback_package(work, name):
    tree = work / name
    pkg = tree / "packages/sqlite"
    shutil.copytree(PACKAGE, pkg)
    source = pkg / "src/sqlite.dawn"
    text = source.read_text()
    entries = re.findall(r'fn (sq_[a-z_]+)\(([^\n]*)\) -> Result\[([^\n]+), ForeignError\] !io =\s*extern c "(sqlite_[a-z_]+)" else', text)
    c_symbols = set(re.findall(r'DAWN_EXTERN\((sqlite_[a-z_]+)\)', (pkg / "src/sqlite_stub.c").read_text()))
    assert entries and {row[3] for row in entries} == c_symbols, "every extern and C entry must be covered"
    calls = []
    for fn, params, ret, symbol in entries:
        args = []
        for param in params.split(", "):
            typ = param.split(": ", 1)[1]
            args.append({"Int": "123", "Float": "1.5", "Bool": "false", "String": '"value"', "Option[String]": "None"}[typ])
        calls.append('  refuse(' + fn + '(' + ", ".join(args) + '), "' + symbol + '")')
    extra = '''
fn refuse[T](result: Result[T, ForeignError], label: String) -> Unit = match result {
  Err(e) -> if e.kind != "sqlite.unsupported_backend" { panic(label ++ ": " ++ e.kind) }
  Ok(_) -> panic(label ++ ": unsupported entry returned Ok")
}
fn empty_result() -> Result[Unit, ForeignError] = Ok(())
pub fn main() -> Unit !io = {
'''+ "\n".join(calls) + '''
  refuse(query(123, "select 1", [], [ColInt]), "public-query")
  refuse(execute(123, "select 1", []), "public-execute")
  refuse(execute_changes(123, "insert into t values(1)", []), "public-changes")
  refuse(last_id(123), "public-last-id")
  refuse(busy_timeout(123, 1), "public-timeout")
  refuse(in_transaction(123), "public-state")
  refuse(with_tx(123, Immediate, () => empty_result()), "public-transaction")
  refuse(with_db(":memory:", _db => empty_result()), "public-connection")
  refuse(load_extension(123, "missing", None), "public-load")
  println("sqlite unsupported: ''' + str(len(entries)) + ''' entries OK")
}
'''
    source.write_text(text + extra)
    return tree, pkg, "sqlite unsupported: " + str(len(entries)) + " entries OK\n"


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


def backends(driver, work, env, host_cmd=None, java_bin="java", *, run_jvm=True, run_wasi=True):
    dawn_cmd = list(host_cmd) if host_cmd else [DAWN]
    mutants = []
    if run_jvm:
        mutants.append("jvm-success")
    if run_wasi:
        mutants.append("wasi-success")
    for mutant in mutants:
        tree, pkg, expected = fallback_package(work, mutant)
        run([sys.executable, HERE / "mutate.py", mutant, tree])
        if mutant == "jvm-success":
            jar = tree / "fallback.jar"
            run([*dawn_cmd, "build", pkg / "src/sqlite.dawn", "-o", jar], env=env)
            r = run([java_bin, "-XX:-UsePerfData", "-jar", jar], env=env, good=False)
            cause = "sqlite_busy_timeout: unsupported entry returned Ok"
        else:
            wasm = tree / "fallback.wasm"
            run([driver, "build", "--target", "wasm", pkg / "src/sqlite.dawn", "-o", wasm], env=env)
            r = run(["node", "--no-warnings", ROOT / "scripts/wasm-contract/runwasi.mjs", wasm], env=env, good=False)
            cause = "sqlite_open: unsupported entry returned Ok"
        assert r.returncode and cause in r.stdout + r.stderr, (mutant, r.stdout, r.stderr)
        ok("negative control " + mutant + ": " + cause)
    tree, pkg, expected = fallback_package(work, "unsupported")
    if run_jvm:
        Path(env["F3_CC_LOG"]).write_text("")
        r = run([*dawn_cmd, "run", pkg / "src/sqlite.dawn"], env=env)
        assert r.stdout == expected and r.stderr == "", (r.stdout, r.stderr)
        assert Path(env["F3_CC_LOG"]).read_text() == "", "JVM must not invoke cc"
        ok("JVM: every extern and public operation returns stable unsupported without cc")
    if run_wasi:
        wasm = tree / "program.wasm"
        run([driver, "build", "--target", "wasm", pkg / "src/sqlite.dawn", "-o", wasm], env=env)
        r = run(["node", "--no-warnings", ROOT / "scripts/wasm-contract/runwasi.mjs", wasm], env=env)
        assert r.stdout == expected and r.stderr == "", (r.stdout, r.stderr)
        ok("WASI: compile the real stub and execute every unsupported entry")
        url_consumer(driver, work, env, host_cmd=[driver] if not run_jvm else dawn_cmd)


def url_consumer(driver, work, env, host_cmd=None):
    dawn_cmd = list(host_cmd) if host_cmd else [DAWN]
    archive_tree = work / "archive-tree"
    shutil.copytree(PACKAGE, archive_tree / "packages/sqlite")
    hash = run([*dawn_cmd, "__pkghash", archive_tree], env=env).stdout.strip()
    archive = work / "package.tar.gz"
    with tarfile.open(archive, "w:gz") as tf:
        tf.add(archive_tree, arcname="archive")
    app = work / "consumer"
    source = '''# Consume the safe API as a downstream application would.
use sqlite/sqlite
pub fn main() -> Unit !io = {
  let result: Result[sqlite.Rows, ForeignError] = sqlite.with_db(":memory:", db =>
    sqlite.query(db, "select 42 as answer", [], [sqlite.ColInt]))
  match result {
    Ok(rows) -> match rows.rows[0][0] {
      sqlite.Integer(42) -> println("sqlite consumer: OK")
      _ -> panic("consumer value")
    }
    Err(e) -> panic(e.kind)
  }
}
'''
    write(app / "src/main.dawn", source)
    for kind, dep in [("path", '[deps]\nsqlite = ' + json.dumps(str(PACKAGE)) + "\n"),
                      ("url", '[deps.sqlite]\nurl = ' + json.dumps(archive.as_uri()) + '\nversion = "0.1.0"\nhash = ' + json.dumps(hash) + '\nsubdir = "packages/sqlite"\n')]:
        write(app / "dawn.toml", 'schema = 1\nname = "consumer"\nversion = "1.0.0"\n' + dep)
        binary = work / (kind + "-consumer")
        run([driver, "build", app, "-o", binary], env=env)
        r = run([binary], env=env)
        assert r.stdout == "sqlite consumer: OK\n" and r.stderr == "", (kind, r.stdout, r.stderr)
        ok("native " + kind + "/subdir consumer: real query through public package API")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    backend = parser.add_mutually_exclusive_group()
    backend.add_argument("--native", action="store_true")
    backend.add_argument("--backends", action="store_true")
    parser.add_argument("--native-jobs", type=int, choices=(1, 2), default=1)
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
    if args.jvm_only and args.native:
        print("error: --jvm-only cannot be combined with --native", file=sys.stderr)
        raise SystemExit(2)
    if args.skip_jvm and not raw_dawnc:
        print("error: --skip-jvm requires --dawnc or DAWNC_BIN", file=sys.stderr)
        raise SystemExit(2)

    start = time.monotonic()
    verified_dawnc = None
    if args.dawnc is not None or (args.skip_jvm and raw_dawnc):
        verified_dawnc = verify_native_dawnc(raw_dawnc)
    if args.skip_jvm:
        os.environ.pop("DAWN_SEED_CHAIN", None)
        os.environ.pop("DAWN_SEED", None)
        dawn_java = None
        host_build_cmd = None
        host_probe_cmd = None
    else:
        run([DAWN, "--version"])
        dawn_java = run([DAWN], env={**os.environ, "DAWN_LAUNCHER_PRINT_JAVA": "1"}).stdout.strip()
        host_jar = ROOT / "build/dawn-selfhost.jar"
        host_build_cmd = [dawn_java, "-XX:-UsePerfData", "-Xss512m", "-Xmx2g", "-XX:TieredStopAtLevel=1", "-jar", host_jar]
        host_probe_cmd = [dawn_java, "-XX:-UsePerfData", "-Xss512m", "-Xmx2g", "-XX:+UseSerialGC", "-XX:TieredStopAtLevel=1", "-jar", host_jar]

    cache = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "dawn/sqlite-contract"
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="sqlite-contract.", dir=os.environ.get("TMPDIR")) as directory:
        work = Path(directory)
        env = dict(os.environ, CC=str(wrapper(work)), F3_REAL_CC=CC or "", F3_CC_LOG=str(work / "cc.jsonl"),
                   F3_RT_OBJ_CACHE=str(work / "rt-obj-cache"),
                   DAWN_PKG_CACHE=str(work / "pkg-cache"), ASAN_OPTIONS="detect_leaks=1:halt_on_error=1",
                   UBSAN_OPTIONS="halt_on_error=1")
        if args.jvm_only:
            backends(None, work, env, host_cmd=host_probe_cmd, java_bin=dawn_java, run_jvm=True, run_wasi=False)
            print(f"sqlite contract (--jvm-only): OK ({time.monotonic() - start:.2f}s)", flush=True)
            return

        driver = verified_dawnc or raw_dawnc
        if not driver:
            jar = work / "nmain.jar"
            run([*host_build_cmd, "build", ROOT / "selfhost/src/nmain.dawn", "-o", jar])
            driver = work / "dawnc"
            write(
                driver,
                "#!/bin/sh\n"
                f'exec {shlex.quote(dawn_java)} -XX:-UsePerfData -XX:+UseSerialGC -XX:TieredStopAtLevel=1 '
                f'-Djava.io.tmpdir="$TMPDIR" -Xss512m -Xmx2g -jar {shlex.quote(str(jar))} "$@"\n',
            )
            driver.chmod(0o755)
        if not args.backends:
            native(driver, work, cache, env, args.native_jobs)
        if not args.native:
            backends(driver, work, env, host_cmd=host_probe_cmd, java_bin=dawn_java or "java",
                     run_jvm=not args.skip_jvm, run_wasi=True)
    suffix = " (--skip-jvm)" if args.skip_jvm else ""
    print(f"sqlite contract{suffix}: OK ({time.monotonic() - start:.2f}s)", flush=True)


if __name__ == "__main__":
    main()
