#!/usr/bin/env python3
"""Hold extern syntax, checking, backend selection and borrowing end to end.

F1 intentionally has no manifest C-source support. Compile the generated C
and our public-header-only stub together, then compare all three targets to
an independent transcript. Mutants must fail for their owning assertion or
ASan use-after-free; an unrelated build or runtime failure never counts.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import os

# JVM C emitter and independent native oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "scripts/ffi-extern-contract"
NATIVE_DRIVER_CONTRACT = ROOT / "scripts/native_driver_contract.py"
NATIVE_SOURCE_TREE = ROOT / "scripts/native-source-tree.py"
CC_UNITS = ROOT / "scripts/cc-units.sh"
DAWN = str(ROOT / "bin/dawn")
SJAR = ROOT / "build/dawn-selfhost.jar"
CC = os.environ.get("CC", "cc")
WCC = os.environ.get("DAWN_WASM_CC", "clang-20")
FLAGS = ["-std=c11", "-O1", "-g", "-fwrapv", "-fexceptions", "-fno-strict-aliasing", "-ffp-contract=off", "-pthread",
         "-Wno-parentheses-equality", "-I", str(ROOT / "runtime/c")]
SAN = ["-fsanitize=address,undefined", "-fno-omit-frame-pointer", "-fno-sanitize-recover=undefined"]
ENV = dict(os.environ, ASAN_OPTIONS="detect_leaks=1:halt_on_error=1", UBSAN_OPTIONS="halt_on_error=1")


def detect_jobs():
    raw = os.environ.get("DAWN_FFI_CONTRACT_JOBS")
    if raw:
        n = int(raw)
        if n < 1:
            raise ValueError(f"DAWN_FFI_CONTRACT_JOBS must be >= 1: {raw}")
        return n
    avail = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
    return max(1, min(avail, 4))


def run(args, *, good=True, env=None):
    r = subprocess.run(list(map(str, args)), cwd=ROOT, capture_output=True, text=True, env=env)
    if good and r.returncode:
        raise AssertionError(f"command failed ({r.returncode}): {args}\n{r.stdout}{r.stderr}")
    return r


def dawn_env(base=None):
    env = dict(os.environ if base is None else base)
    if not env.get("DAWN_STD"):
        env["DAWN_STD"] = str(ROOT / "std")
    return env


def resolve_jvm_commands():
    # Warm the selfhost JAR once, then ask bin/dawn for its exact java binary
    # so worker tasks avoid repeating the full-tree SHA-256 stamp on every call.
    run([DAWN, "--version"])
    java = run([DAWN], env=dict(os.environ, DAWN_LAUNCHER_PRINT_JAVA="1")).stdout.strip()
    assert java and SJAR.is_file(), (java, SJAR)
    fast = [java, "-XX:-UsePerfData", "-XX:TieredStopAtLevel=1", "-Xss512m", "-Xmx2g", "-XX:+UseSerialGC", "-jar", str(SJAR)]
    full = [java, "-XX:-UsePerfData", "-Xss512m", "-Xmx2g", "-XX:+UseSerialGC", "-jar", str(SJAR)]
    return java, fast, full


def ok(label):
    print("OK  " + label, flush=True)


def red(dawn_cmd, env, work, name, source, message, command="check"):
    p = work / (name.replace("-", "_") + ".dawn")
    p.write_text("# Each refusal names the boundary it is meant to exercise.\n" + source)
    r = run([*dawn_cmd, command, p], good=False, env=env)
    assert r.returncode and message in r.stdout + r.stderr, (name, r.returncode, r.stdout, r.stderr)
    return "control: " + name + " rejected for " + message


def compile_objects(work, label, flags):
    # Precompile read-only runtime and stub objects once per flag profile so
    # repeated native links (plain, inline, leaky/san/borrow-drop ASan) reuse them.
    rt_obj = work / f"dawn_rt.{label}.o"
    stub_obj = work / f"stub.{label}.o"
    run([CC, *FLAGS, *flags, "-c", ROOT / "runtime/c/dawn_rt.c", "-o", rt_obj])
    run([CC, *FLAGS, *flags, "-c", HERE / "stub.c", "-o", stub_obj])
    return rt_obj, stub_obj


def link_c(source, out, flags, rt_obj, stub_obj=None):
    inputs = [source, rt_obj] if stub_obj is None else [source, stub_obj, rt_obj]
    run([CC, *FLAGS, *flags, *inputs, "-lm", "-o", out])


def transcript(r):
    assert r.stdout == (HERE / "expected.txt").read_text(), r.stdout
    assert r.stderr == "", r.stderr


def lsp_contract(dawn_cmd, env, work):
    # Reuse framing/session helpers, not the assertions of the older corpus.
    spec = importlib.util.spec_from_file_location("semantic_contract", ROOT / "scripts/lsp-semantic-tokens.py")
    helper = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(helper)
    source = 'fn f(x: Int) -> Int !io = extern c "f" else x + 1\npub fn main() -> Unit !io = println(show(f(2)))\n'
    path = work / "editor.dawn"
    path.write_text(source)
    s = helper.Session([*dawn_cmd, "lsp"], str(work), env)
    try:
        uri = path.as_uri()
        s.notify("textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "dawn", "version": 1, "text": source}})
        pos = helper.utf16_position(source, source.index("f(2)"))
        hover = s.request("textDocument/hover", {"textDocument": {"uri": uri}, "position": pos})
        assert 'extern c "f"' in str(hover) and "fallback on the JVM backend" in str(hover), hover
        tokens = s.request("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})
        decoded = helper.decode(source, tokens["data"], s.provider["legend"])
        fallback_col = source.index("else x") + len("else ")
        assert any(token[0][0:2] == ("x", "parameter") and token[1] == (0, fallback_col, 1) for token in decoded), decoded
        bad = source.replace('extern c "f" else x + 1', 'extern c "f" else')
        s.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2}, "contentChanges": [{"text": bad}]})
        reply = s.request_msg("textDocument/hover", {"textDocument": {"uri": uri}, "position": pos})
        assert "result" in reply, reply
        assert "result" in s.request_msg("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})
    finally:
        s.close()
    return "LSP hover, fallback semantic names and malformed fallback remain responsive"


def resolve_native_driver(raw_dawnc):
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
    return probe.stdout.strip()


def stage_native_pkg(work, name, dawn_name, dawn_source, c_sources):
    pkg = work / (name + "_pkg")
    src = pkg / "src"
    src.mkdir(parents=True, exist_ok=True)
    listed = []
    for c_name, c_text in c_sources:
        (src / c_name).write_text(c_text)
        listed.append(f'"src/{c_name}"')
    (pkg / "dawn.toml").write_text(
        f'schema = 1\nname = "{name}"\n\n[native]\nsources = [{", ".join(listed)}]\n'
    )
    entry = src / dawn_name
    entry.write_text(dawn_source)
    return entry


def run_one_mutant(name, owners, java_bin, dawn_fast, dawn_full, d_env, work, san_objs_future, dawnc=None, roundtrip_target=None):
    tree = work / name
    if dawnc:
        native_entry = run([sys.executable, "-B", NATIVE_SOURCE_TREE, tree]).stdout.strip()
    else:
        shutil.copytree(ROOT / "selfhost", tree / "selfhost")
        for dep in ["compiler-plan", "packages"]:
            (tree / dep).symlink_to(ROOT / dep, target_is_directory=True)
    run([sys.executable, HERE / "mutate.py", name, tree])
    if name in owners:
        r = run([*dawn_fast, "test", tree / "selfhost/src/check/checker.dawn"], good=False, env=d_env)
        assert r.returncode and ("FAIL  check/checker :: " + owners[name]) in r.stdout, r.stdout + r.stderr
        return "mutant: " + name + " turns its owning checker test red"
    source = tree / "broken.c"
    if dawnc:
        cdir = tree / "c"
        cdir.mkdir(parents=True, exist_ok=True)
        mutant_bin = tree / "dawnc-mutant"
        run([dawnc, "emitc", native_entry, "--split", cdir], env=d_env)
        run([CC_UNITS, "-o", mutant_bin, cdir], env=dict(d_env, CC_JOBS="1"))
        run([mutant_bin, "emitc", roundtrip_target, "-o", source], env=d_env)
    else:
        jar = tree / "compiler.jar"
        run([*dawn_full, "build", tree / "selfhost", "-o", jar], env=d_env)
        run([java_bin, "-XX:-UsePerfData", "-XX:TieredStopAtLevel=1", "-Xss512m", "-Xmx2g", "-XX:+UseSerialGC",
             "-jar", jar, "__emitc", HERE / "roundtrip.dawn", "-o", source], env=d_env)
    binary = tree / "broken"
    rt_san, stub_san = san_objs_future.result()
    link_c(source, binary, SAN, rt_san, stub_san)
    r = run([binary], good=False, env=ENV)
    assert r.returncode and "AddressSanitizer: heap-use-after-free" in r.stderr, r.stdout + r.stderr
    return "mutant: dropping an extern's borrowed String turns ASan red (heap-use-after-free)"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--no-mutants", action="store_true")
    parser.add_argument("--dawnc", default=None)
    args = parser.parse_args()

    dawnc = None
    if args.dawnc == "":
        print("error: --dawnc requires a non-empty path", file=sys.stderr)
        raise SystemExit(2)
    raw_dawnc = args.dawnc if args.dawnc is not None else os.environ.get("DAWNC_BIN", "")
    if raw_dawnc:
        dawnc = resolve_native_driver(raw_dawnc)
        os.environ.pop("DAWN_SEED_CHAIN", None)
        os.environ.pop("DAWN_SEED", None)

    start = time.monotonic()
    jobs = detect_jobs()
    if dawnc:
        java_bin = None
        dawn_fast = [dawnc]
        dawn_full = [dawnc]
        emitc_subcmd = "emitc"
    else:
        java_bin, dawn_fast, dawn_full = resolve_jvm_commands()
        emitc_subcmd = "__emitc"
    d_env = dawn_env()
    with tempfile.TemporaryDirectory(prefix="ffi-extern.", dir=os.environ.get("TMPDIR")) as directory:
        work = Path(directory)
        # Refusals come first, each paired with an accepted case below.
        cases = [
            ("pub", 'pub fn f(x: Int) -> Int !io = extern c "f" else x\n', "an extern function cannot be `pub`"),
            ("implicit-pure", 'fn f() -> Int = extern c "f" else 1\n', "must declare exactly `!io`"),
            ("explicit-pure", 'fn f() -> Int !() = extern c "f" else 1\n', "must declare exactly `!io`"),
            ("named-effect", 'effect E { fn get() -> Int }\nfn f() -> Int !E = extern c "f" else 1\n', "must declare exactly `!io`"),
            ("effect-variable", 'fn f[!e]() -> Int !e = extern c "f" else 1\n', "must declare exactly `!io`"),
            ("symbol", 'fn f() -> Int !io = extern c "x__y" else 1\n', "invalid C extern symbol"),
            ("list", 'fn f(x: List[Int]) -> Int !io = extern c "f" else 1\n', "cannot cross a C extern"),
            ("unit-param", 'fn f(x: Unit) -> Int !io = extern c "f" else 1\n', "cannot cross a C extern"),
            ("result-error", 'fn f() -> Result[Int, String] !io = extern c "f" else Ok(1)\n', "cannot cross a C extern"),
            ("generic", 'fn f[T](x: T) -> Int !io = extern c "f" else 1\n', "cannot cross a C extern"),
            ("owned", 'fn f(owned x: String) -> Int !io = extern c "f" else 1\n', "expected `:`"),
            ("local", 'fn f() -> Int !io = { extern c "f" else 1 }\n', "whole body of a top-level function"),
            ("nested", 'fn f() -> Int !io = { fn g() -> Int !io = extern c "g" else 1\ng() }\n', "whole body of a top-level function"),
            ("impl", 'trait T[A] { fn f(a: A) -> Int !io }\nimpl T[Int] { fn f(a: Int) -> Int !io = extern c "f" else a }\n', "whole body of a top-level function"),
            ("trait", 'trait T[A] { fn f(a: A) -> Int !io = extern c "f" else 1 }\n', "whole body of a top-level function"),
            ("java", 'use java "java.lang.Math"\nfn f(x: Int) -> Int !io = extern c "f" else Math.abs(x)\n',
             "`use java` is not available in this compiler" if dawnc else "fallback must be portable Dawn"),
            ("fallback-type", 'fn f() -> Int !io = extern c "f" else "bad"\n', "extern fallback has type String"),
        ]
        owners = {
            "pub-open": "C extern visibility is a compiler boundary",
            "io-open": "C extern effects are explicit io and boundary types are closed",
            "symbol-open": "C extern symbols cannot enter the compiler namespace",
        }

        roundtrip_target = (
            stage_native_pkg(
                work, "roundtrip", "roundtrip.dawn",
                (HERE / "roundtrip.dawn").read_text(),
                [("stub.c", (HERE / "stub.c").read_text())],
            )
            if dawnc else (HERE / "roundtrip.dawn")
        )

        def emit_roundtrip():
            source = work / "roundtrip.c"
            run([*dawn_fast, emitc_subcmd, roundtrip_target, "-o", source], env=d_env)
            generated = source.read_text()
            assert "fallback_int" not in generated, "native retained a fallback-only function"
            for name in ["add", "text", "blob", "result", "option", "float", "bool", "unit"]:
                assert sum(line.startswith("extern ") and " DAWN_EXTERN(f1_" + name + ")(" in line for line in generated.splitlines()) == 1
            assert "extern dawn_bytes* DAWN_EXTERN(f1_blob)(dawn_bytes*);" in generated
            # Omit exactly the caller's release of the String lent to f1_text.
            # Null the owned slot as usual so frame cleanup cannot hide the leak.
            head, body = generated.split("dawn_unit dawn_roundtrip__main(void) {", 1)
            call = re.search(r"dawn_roundtrip__text\(\(\(dawn_str\*\)dawn_own\[(\d+)\]\)\)", body)
            assert call, "the borrowed String call has no owned root"
            slot = "dawn_own[" + call.group(1) + "]"
            release = "dawn_drop(" + slot + "); " + slot + " = NULL;"
            main_body, rest = body.split("\n}\n", 1)
            assert main_body.count(release) == 1
            leaky = work / "leaky.c"
            leaky.write_text(head + "dawn_unit dawn_roundtrip__main(void) {" +
                             main_body.replace(release, slot + " = NULL;") + "\n}\n" + rest)
            return source, leaky

        def check_libc(plain_objs_future):
            libc_src = '# Prefix isolation is checked by a real link, not a string search.\nfn f(x: Int) -> Int !io = extern c "system" else x\npub fn main() -> Unit !io = println(show(f(0)))\n'
            if dawnc:
                # Native emitc requires a [native] declaration matching the extern
                # symbol; stage a stub for emitc, then link without it so the
                # linker proves the emitted symbol stays in the dawn_x_ namespace.
                libc = stage_native_pkg(
                    work, "libc_probe", "libc.dawn", libc_src,
                    [("decl.c", '#include "dawn_rt.h"\nint64_t DAWN_EXTERN(system)(int64_t x) { return x; }\n')],
                )
            else:
                libc = work / "libc.dawn"
                libc.write_text(libc_src)
            source = work / "libc.c"
            run([*dawn_fast, emitc_subcmd, libc, "-o", source], env=d_env)
            rt_plain, _ = plain_objs_future.result()
            r = run([CC, *FLAGS, source, rt_plain, "-lm", "-o", work / "libc"], good=False)
            assert r.returncode and "dawn_x_system" in r.stderr, r.stderr
            return "control: a raw libc symbol cannot link through the dawn_x_ namespace"

        def check_leaky(rt_future, san_objs_future):
            _, leaky = rt_future.result()
            rt_san, stub_san = san_objs_future.result()
            link_c(leaky, work / "leaky", SAN, rt_san, stub_san)
            leak = run([work / "leaky"], good=False, env=ENV)
            assert leak.returncode and "LeakSanitizer: detected memory leaks" in leak.stderr, leak.stdout + leak.stderr
            return "control: omitting one post-borrow release turns ASan/LSan red (leak)"

        def check_native(label, flags, rt_future, objs_future):
            source, _ = rt_future.result()
            rt_obj, stub_obj = objs_future.result()
            binary = work / label
            link_c(source, binary, flags, rt_obj, stub_obj)
            transcript(run([binary], env=ENV))
            return "native " + label + ": independent transcript; borrowed inputs survive; owned results released"

        def check_jvm_fallback():
            transcript(run([*dawn_fast, "run", HERE / "roundtrip.dawn"], env=d_env))
            return "JVM fallback: independent transcript without a linked C stub"

        def check_core_dump():
            dumpdir = work / "core"
            run([*dawn_fast, "__lower", "--dump", dumpdir, HERE / "roundtrip.dawn"], env=d_env)
            dumped = "\n".join(p.read_text() for p in dumpdir.rglob("*") if p.is_file())
            assert "extern c f1_text" in dumped, dumped[-1000:]
            return "Core dump retains CExtern"

        def check_wasm(rt_future):
            probe = run([WCC, "--target=wasm32-wasip1", "-print-file-name=crt1.o"], good=False)
            triple = "wasm32-wasip1" if probe.returncode == 0 and probe.stdout.strip() != "crt1.o" and Path(probe.stdout.strip()).is_file() else "wasm32-wasi"
            for suffix, lang in [("eh.cc", ["-x", "c++", "-std=c++14", "-fno-rtti", "-fwasm-exceptions"]), ("tag.c", ["-std=c11"])]:
                run([WCC, "--target=" + triple, "-O1", *lang, "-c", ROOT / ("runtime/c/dawn_rt_wasi_" + suffix), "-o", work / (suffix + ".o")])
            source, _ = rt_future.result()
            wasm = work / "roundtrip.wasm"
            run([WCC, "--target=" + triple, "-std=c11", "-O1", "-fwrapv", "-fwasm-exceptions", "-fno-strict-aliasing", "-ffp-contract=off",
                 "-Wno-parentheses-equality", "-I", ROOT / "runtime/c", source, HERE / "stub.c", ROOT / "runtime/c/dawn_rt.c",
                 work / "eh.cc.o", work / "tag.c.o", "-lm", "-o", wasm])
            r = run(["node", "--no-warnings", ROOT / "scripts/wasm-contract/runwasi.mjs", wasm])
            transcript(r)
            return "wasm: same C stub and independent transcript"

        with ThreadPoolExecutor(max_workers=jobs) as pool:
            # Schedule prerequisites first so downstream tasks never deadlock even at jobs=1.
            plain_objs_f = pool.submit(compile_objects, work, "plain", [])
            inline_objs_f = pool.submit(compile_objects, work, "inline", ["-O2", "-DDAWN_RT_INLINE_RC"])
            san_objs_f = pool.submit(compile_objects, work, "san", SAN)
            rt_f = pool.submit(emit_roundtrip)

            # Start the longest mutant builds early (LPT scheduling) alongside shorter checks.
            mutant_fs = []
            if not args.no_mutants:
                for name in ["borrow-drop", "pub-open", "io-open", "symbol-open"]:
                    mutant_fs.append((name, pool.submit(run_one_mutant, name, owners, java_bin, dawn_fast, dawn_full, d_env, work, san_objs_f, dawnc, roundtrip_target)))

            red_fs = [pool.submit(red, dawn_fast, d_env, work, *case) for case in cases]
            if not dawnc:
                red_fs.append(pool.submit(
                    red, dawn_fast, d_env, work, "jvm-no-fallback",
                    'fn f() -> Int !io = extern c "f"\npub fn main() -> Unit = ()\n',
                    "extern function `f` has no fallback body and the JVM backend has no C", "run"))
            libc_f = pool.submit(check_libc, plain_objs_f)
            leaky_f = pool.submit(check_leaky, rt_f, san_objs_f)
            plain_f = pool.submit(check_native, "plain", [], rt_f, plain_objs_f)
            inline_f = pool.submit(check_native, "inline", ["-O2", "-DDAWN_RT_INLINE_RC"], rt_f, inline_objs_f)
            san_f = pool.submit(check_native, "san", SAN, rt_f, san_objs_f)
            jvm_f = None if dawnc else pool.submit(check_jvm_fallback)
            core_f = pool.submit(check_core_dump)
            wasm_f = pool.submit(check_wasm, rt_f)
            lsp_f = pool.submit(lsp_contract, dawn_fast, d_env, work)

            # Collect and print in exact original order; any assertion fails closed.
            for f in red_fs:
                ok(f.result())
            ok(libc_f.result())
            ok(leaky_f.result())
            ok(plain_f.result())
            ok(inline_f.result())
            ok(san_f.result())
            if jvm_f is not None:
                ok(jvm_f.result())
            ok(core_f.result())
            ok(wasm_f.result())
            ok(lsp_f.result())
            if mutant_fs:
                by_name = {name: fut for name, fut in mutant_fs}
                for name in [*owners, "borrow-drop"]:
                    ok(by_name[name].result())
    if dawnc:
        print(f"ffi extern contract: OK ({time.monotonic() - start:.1f}s; --dawnc: jvm-no-fallback and JVM fallback legs skipped under --dawnc)", flush=True)
    else:
        print(f"ffi extern contract: OK ({time.monotonic() - start:.1f}s)", flush=True)


if __name__ == "__main__":
    main()
