"""Exercise native semantic boundaries with the differential's existing binary."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
import time


def check(binary, jobs=1):
    with tempfile.TemporaryDirectory(prefix="native-semantics-") as scratch:
        root = Path(scratch)
        tools = root / "tools"
        tools.mkdir()
        log = root / "calls"
        for name in ("java", "javac", "native-image", "cc", "clang", "curl"):
            tool = tools / name
            tool.write_text('#!/bin/sh\nprintf "%s\\n" "$0" >> "$TOOL_LOG"\nexit 97\n')
            tool.chmod(0o755)
        base_env = {"HOME": scratch, "PATH": str(tools), "LANG": "C.UTF-8",
                    "TOOL_LOG": str(log), "COURSIER_CACHE": str(root / "maven")}
        control = subprocess.run([str(tools / "java")], env=base_env, check=False)
        assert control.returncode == 97 and log.exists()
        log.unlink()

        def write(path, text):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)

        tasks = []

        def enqueue(fn):
            idx = len(tasks)
            tasks.append((idx, fn))

        def run_one(idx, argv, code, fragment=None, extra_check=None):
            case_log = root / f"calls-{idx}"
            case_maven = root / f"maven-{idx}"
            case_env = {**base_env, "TOOL_LOG": str(case_log),
                        "COURSIER_CACHE": str(case_maven)}
            result = subprocess.run([str(binary), *map(str, argv)], cwd=root, env=case_env,
                                    capture_output=True, timeout=20)
            assert result.returncode == code, (argv, result)
            if fragment:
                assert not result.stdout and fragment.encode() in result.stderr, (argv, result)
            if extra_check is not None:
                extra_check(result)
            assert not case_log.exists() and not case_maven.exists(), argv

        header = 'schema = 1\nname = "app"\n'
        java = '[java-deps]\napi = "fixture:api:1"\n'
        source = 'pub fn main() -> Unit !io = ()\n'

        for t_idx, transitive in enumerate((False, True)):
            base = root / f"java-cap-{t_idx}"
            app = base / "app"
            dep = base / "dep"
            write(app / "src/main.dawn", source)
            write(dep / "src/api.dawn", 'pub fn value() -> Int = 1\n')
            write(app / "dawn.toml", header + ('[deps]\ndep = "../dep"\n' if transitive else java))
            write(dep / "dawn.toml", 'schema = 1\nname = "dep"\n' + java)
            origin = dep / "dawn.toml" if transitive else app / "dawn.toml"

            def check_java_cap(result, expected_origin=origin):
                assert str(expected_origin).encode() in result.stderr, result
                assert b"native compiler" in result.stderr, result
                assert b"java -jar /path/to/dawn-selfhost.jar" in result.stderr, result

            for target in (app, app / "src/main.dawn"):
                for command in ("check", "doc", "emitc", "build", "run", "test"):
                    enqueue(lambda idx, c=command, t=target, chk=check_java_cap:
                            run_one(idx, [c, t], 2, "fixture:api:1", chk))
            # Metadata and syntax operations remain available with Java coordinates.
            enqueue(lambda idx, a=app: run_one(idx, ["fmt", "--check", a / "src/main.dawn"], 0))
            enqueue(lambda idx, a=app: run_one(idx, ["parse", a / "src/main.dawn"], 0))
            enqueue(lambda idx, a=app: run_one(idx, ["version", "-m", a], 0))
            # Give `add` its own copy so its manifest write never races read-only checks.
            add_base = root / f"java-cap-add-{t_idx}"
            add_app = add_base / "app"
            add_dep = add_base / "dep"
            write(add_app / "src/main.dawn", source)
            write(add_dep / "src/api.dawn", 'pub fn value() -> Int = 1\n')
            write(add_app / "dawn.toml",
                  header + ('[deps]\ndep = "../dep"\n' if transitive else java))
            write(add_dep / "dawn.toml", 'schema = 1\nname = "dep"\n' + java)
            enqueue(lambda idx, a=add_app: run_one(idx, ["add", "fixture:extra:1", "--dir", a], 0))

            def run_lsp_case(idx, entry=app / "src/main.dawn", expected_origin=origin):
                case_log = root / f"calls-{idx}"
                case_maven = root / f"maven-{idx}"
                case_env = {**base_env, "TOOL_LOG": str(case_log),
                            "COURSIER_CACHE": str(case_maven)}
                lsp(binary, entry, expected_origin, case_env, root)
                assert not case_log.exists() and not case_maven.exists()

            enqueue(run_lsp_case)

        for m_idx, manifest in enumerate((header, 'schema = 1\nname = "Bad-Name"\n' + java,
                                          header + '[java-deps]\napi = "bad"\n', header + '[deps\n')):
            app = root / f"manifest-{m_idx}" / "app"
            write(app / "src/main.dawn", source)
            write(app / "dawn.toml", manifest)
            code = 0 if manifest == header else 1
            for target in (app, app / "src/main.dawn"):
                enqueue(lambda idx, t=target, c=code: run_one(
                    idx, ["check", t], c,
                    extra_check=lambda r: _assert_no_native_cap(r)))

        bad_dep_base = root / "bad-dep"
        bad_dep_app = bad_dep_base / "app"
        bad_dep_dep = bad_dep_base / "dep"
        write(bad_dep_app / "src/main.dawn", source)
        write(bad_dep_dep / "src/api.dawn", 'pub fn value() -> Int = 1\n')
        write(bad_dep_app / "dawn.toml", header + java + '[deps]\ndep = "../dep"\n')
        write(bad_dep_dep / "dawn.toml", 'schema = 1\nname = "Bad-Name"\n' + java)
        for target in (bad_dep_app, bad_dep_app / "src/main.dawn"):
            enqueue(lambda idx, t=target: run_one(
                idx, ["check", t], 1, 'invalid package name `Bad-Name`',
                extra_check=lambda r: _assert_no_native_cap(r)))

        use_java_app = root / "use-java" / "app"
        write(use_java_app / "dawn.toml", header)
        write(use_java_app / "src/main.dawn",
              'use java "java.lang.String"\npub fn main() -> Unit !io = ()\n')
        enqueue(lambda idx, a=use_java_app: run_one(
            idx, ["check", a], 1, '`use java` is not available in this compiler'))

        dep_java_base = root / "dep-use-java"
        dep_java_app = dep_java_base / "app"
        dep_java_dep = dep_java_base / "dep"
        write(dep_java_app / "src/main.dawn", 'use dep/api\npub fn main() -> Unit !io = ()\n')
        write(dep_java_app / "dawn.toml", header + '[deps]\ndep = "../dep"\n')
        write(dep_java_dep / "dawn.toml", 'schema = 1\nname = "dep"\n')
        write(dep_java_dep / "src/api.dawn",
              'use java "java.lang.String"\npub fn value() -> Int = 1\n')
        enqueue(lambda idx, a=dep_java_app: run_one(
            idx, ["check", a], 1, '`use java` is not available in this compiler'))

        write(root / "no_src/dawn.toml", header + java)
        enqueue(lambda idx: run_one(
            idx, ["check", root / "no_src"], 1, 'project directory has no `src/` folder'))

        # The chosen std's directory keeps its provenance diagnostic, even if
        # a Java manifest beside it could otherwise make it look like a project.
        std = Path(__file__).resolve().parents[2] / "std"
        enqueue(lambda idx: run_one(idx, ["check", "--std", std, std], 1, "is the bundled standard library"))
        enqueue(lambda idx: run_one(idx, ["check", "--std", std, std / "list.dawn"], 0))
        java_std = root / "standard"
        shutil.copytree(std, java_std)
        write(java_std / "dawn.toml", header + java)
        enqueue(lambda idx: run_one(idx, ["check", "--std", java_std, java_std], 1, "is the bundled standard library"))
        enqueue(lambda idx: run_one(idx, ["check", "--std", java_std, java_std / "list.dawn"], 2, "fixture:api:1"))
        enqueue(lambda idx: run_one(idx, ["doc", "--std", java_std, "--stdlib"], 0))
        # The JVM compiler project itself receives no capability exception.
        enqueue(lambda idx: run_one(idx, ["check", std.parent / "selfhost/src/nmain.dawn"], 2, "org.ow2.asm:asm:9.7.1"))

        with ThreadPoolExecutor(max_workers=jobs) as pool:
            futures = [pool.submit(fn, idx) for idx, fn in tasks]
            for fut in futures:
                fut.result()
        assert not log.exists() and not (root / "maven").exists()
    print(f"OK native semantic boundary: {len(tasks)} assertions; no external tool calls")


def _assert_no_native_cap(result):
    assert b"not supported by the native compiler" not in result.stderr, result


def lsp(binary, entry, origin, env, cwd):
    with subprocess.Popen([str(binary), "lsp"], cwd=cwd, env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        buf = b""

        def send(message):
            body = json.dumps({"jsonrpc": "2.0", **message}).encode()
            proc.stdin.write(f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
            proc.stdin.flush()

        def until(predicate):
            nonlocal buf
            deadline = time.monotonic() + 20
            while True:
                end = buf.find(b"\r\n\r\n")
                if end >= 0:
                    size = int(buf[:end].split(b":", 1)[1].strip())
                    if len(buf) >= end + 4 + size:
                        message = json.loads(buf[end + 4:end + 4 + size])
                        buf = buf[end + 4 + size:]
                        if predicate(message):
                            return message
                        continue
                left = deadline - time.monotonic()
                assert left > 0 and select.select([proc.stdout], [], [], left)[0], "LSP timeout"
                chunk = os.read(proc.stdout.fileno(), 65536)
                assert chunk, "LSP closed"
                buf += chunk

        try:
            send({"id": 1, "method": "initialize", "params": {"capabilities": {}}})
            until(lambda m: m.get("id") == 1)
            send({"method": "initialized", "params": {}})
            send({"method": "textDocument/didOpen", "params": {"textDocument": {
                "uri": entry.as_uri(), "languageId": "dawn", "version": 1, "text": entry.read_text()}}})
            message = until(lambda m: m.get("method") == "textDocument/publishDiagnostics"
                            and m["params"]["uri"] == origin.as_uri())
            diagnostic = message["params"]["diagnostics"][0]
            assert diagnostic["severity"] == 1 and "fixture:api:1" in diagnostic["message"], diagnostic
            assert diagnostic["range"]["start"] == {"line": 0, "character": 0}, diagnostic
            send({"id": 2, "method": "shutdown", "params": None})
            until(lambda m: m.get("id") == 2)
            send({"method": "exit", "params": None})
            proc.stdin.close()
            assert proc.wait(timeout=10) == 0
            assert not proc.stderr.read()
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
