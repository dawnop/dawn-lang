#!/usr/bin/env python3
"""The Playground's language service resolves `use tileir/` on native `dawnc lsp`.

The gateway (lsp_gateway.py) opens a buffer that imports tileir as the main file
of playground/lsp-tile, whose manifest names the three packages the runner's
does, and every other buffer as the untitled document it always was. This drives
the REAL native language server (`dawnc lsp`, matching production
playground/sandbox/run-lsp-sandboxed.sh, not the fake child of lsp_contract.py
and not the JVM `bin/dawn lsp`) through the gateway, with the browser's own URI,
because the fake cannot say whether `use tileir/dev` resolves.

Cases: native `dawnc` identity and Java-free sentinel negative controls pass;
the flash attention starter has no diagnostics and hover works on a tileir
name; a program that does not import tileir is analysed as before; a dependency
the visitor writes into the program is still refused (the manifest is the
gateway's); a buffer that becomes a tileir program, and stops being one, is
followed in both directions; a gateway without the project reproduces the false
errors this exists to remove (the negative control).
"""

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, HERE)
import lsp_contract as c  # noqa: E402  (the fake-child contract's WebSocket client)

SAMPLE = os.path.join(ROOT, "site", "play-ui", "samples", "flash_attn.dawn")
VERSION_FILE = os.path.join(ROOT, "selfhost", "src", "version.dawn")
PLAIN_ERROR = "pub fn main() -> Unit !io = println(nope)\n"
URI = c.URI
STEP_SECONDS = 60
JAVA_SENTINELS = ("java", "javac", "javap", "jar", "jshell")
SENTINEL_EXIT = 97


def read_sample():
    with open(SAMPLE, encoding="utf-8") as stream:
        return stream.read()


def expected_version():
    with open(VERSION_FILE, encoding="utf-8") as stream:
        for line in stream:
            match = re.match(r'^pub const VERSION: String = "([^"]+)"$', line.strip())
            if match:
                return match.group(1)
    raise AssertionError("could not read VERSION from " + VERSION_FILE)


def install_java_sentinels(work):
    """Fail closed if any child process tries to launch a JDK binary."""
    home = os.path.join(work, "sentinel-jdk")
    bin_dir = os.path.join(home, "bin")
    os.makedirs(bin_dir, exist_ok=True)
    log_path = os.path.join(work, "java-sentinel.log")
    for name in JAVA_SENTINELS:
        path = os.path.join(bin_dir, name)
        with open(path, "w", encoding="utf-8") as stream:
            stream.write(
                "#!/bin/sh\n"
                f"printf '%s\\n' \"$0 $*\" >> {shlex.quote(log_path)}\n"
                f"exit {SENTINEL_EXIT}\n"
            )
        os.chmod(path, 0o755)
    return home, bin_dir, log_path


def no_java_env(base_env, sentinel_home, sentinel_bin):
    env = dict(base_env)
    for key in ("DAWN_SEED_CHAIN", "DAWN_SEED"):
        env.pop(key, None)
    env["JAVA_HOME"] = sentinel_home
    env["PATH"] = sentinel_bin + os.pathsep + env.get("PATH", "")
    std_dir = os.path.join(ROOT, "std")
    if os.path.isdir(std_dir):
        env["DAWN_STD"] = std_dir
    return env


def sentinel_hits(log_path):
    if not os.path.exists(log_path):
        return []
    with open(log_path, encoding="utf-8") as stream:
        return [line for line in stream.read().splitlines() if line]


def verify_native_dawnc(path, want_ver, sentinel_home, sentinel_bin, sentinel_log):
    """Require a real native ELF `dawnc` matching this tree's VERSION."""
    if not path or not os.path.isfile(path) or not os.access(path, os.X_OK):
        raise ValueError(f"native dawnc is not an executable file: {path!r}")
    with open(path, "rb") as stream:
        magic = stream.read(4)
    if magic != b"\x7fELF":
        raise ValueError(f"LSP child must be a native ELF binary, not {path!r}")
    env = no_java_env(os.environ, sentinel_home, sentinel_bin)
    probe = subprocess.run([path, "--version"], cwd=ROOT, env=env,
                           capture_output=True, text=True, timeout=30)
    hits = sentinel_hits(sentinel_log)
    if hits:
        raise ValueError(f"native dawnc probe executed Java: {hits}")
    if probe.returncode != 0:
        raise ValueError(f"{path} --version exited {probe.returncode}: {probe.stderr.strip()}")
    banner = probe.stdout.strip().splitlines()[-1] if probe.stdout.strip() else ""
    want_prefix = f"dawnc {want_ver} (native)"
    if not banner.startswith(want_prefix):
        raise ValueError(f"expected {want_prefix!r} from {path}, got {banner!r}")
    return os.path.abspath(path), banner


def resolve_dawnc(explicit):
    """Find the current tree's native dawnc without using the JVM chain."""
    candidate = explicit or os.environ.get("PLAY_TEST_DAWNC") or os.environ.get("DAWNC_BIN")
    if candidate:
        return candidate if os.path.isabs(candidate) else os.path.join(ROOT, candidate)
    env = dict(os.environ)
    env.pop("DAWN_SEED", None)
    env["DAWN_SEED_CHAIN"] = "native"
    env["DAWN_NATIVE_PRINT_GENERATION"] = "1"
    probe = subprocess.run([os.path.join(ROOT, "bin", "dawn"), "--version"],
                           cwd=ROOT, env=env, capture_output=True, text=True, timeout=600)
    if probe.returncode != 0:
        raise RuntimeError(
            "could not resolve native dawnc via bin/dawn (pass --dawnc or set PLAY_TEST_DAWNC): "
            + probe.stderr.strip()
        )
    return json.loads(probe.stdout)["executable"]


def native_boundary_controls(want_ver):
    """Prove both the ELF gate and the Java sentinel go red on regressions."""
    with tempfile.TemporaryDirectory(prefix="lsp-tileir-ctrl-") as work:
        shome, sbin, slog = install_java_sentinels(work)
        try:
            verify_native_dawnc(os.path.join(ROOT, "bin", "dawn"), want_ver, shome, sbin, slog)
        except ValueError as exc:
            assert "native ELF" in str(exc), str(exc)
        else:
            raise AssertionError("JVM shell launcher bin/dawn was accepted as native dawnc")
        # A child that runs java must trip the sentinel (negative control).
        env = no_java_env(os.environ, shome, sbin)
        probe = subprocess.run(["sh", "-c", "java -version"], env=env,
                               capture_output=True, text=True)
        hits = sentinel_hits(slog)
        assert probe.returncode == SENTINEL_EXIT and hits, (probe.returncode, hits)
    c.ok("native ELF gate refuses bin/dawn and Java sentinel catches java exec (controls)")


def start_gateway(port, log_path, *, tile_main, dawnc, sentinel_home, sentinel_bin):
    env = no_java_env(os.environ, sentinel_home, sentinel_bin)
    env.update({
        "PYTHONDONTWRITEBYTECODE": "1",
        "PLAY_LSP_HOST": "127.0.0.1",
        "PLAY_LSP_PORT": str(port),
        "PLAY_LSP_ORIGINS": c.ORIGIN,
        "PLAY_LSP_MAX_SESSIONS": "1",
        "PLAY_LSP_IDLE_SECONDS": "120",
        "PLAY_LSP_LIFETIME_SECONDS": "170",
        "PLAY_LSP_SETUP_SECONDS": "15",
        "PLAY_LSP_HANDSHAKE_SECONDS": "5",
        "PLAY_LSP_UNSAFE_LOCAL": "1",
        "PLAY_LSP_CHILD": "%s lsp" % shlex.quote(dawnc),
        "PLAY_LSP_TILE_MAIN": tile_main,
    })
    gateway = subprocess.Popen(
        [sys.executable, "-B", os.environ.get("PLAY_LSP_TEST_GATEWAY", c.GATEWAY)],
        cwd=ROOT, env=env, stdout=open(log_path, "wb"), stderr=subprocess.STDOUT,
    )
    return gateway


class Session:
    def __init__(self, port):
        stream, response = c.upgrade_when_available(port, timeout=10)
        stream.settimeout(STEP_SECONDS)
        self.ws = c.WebSocket(stream)
        self.next_id = 1
        self.version = 0
        self.ws.send_json(c.rpc(0, "initialize", {"capabilities": {}}))
        reply = self.until(lambda m: m.get("id") == 0)
        assert "capabilities" in reply.get("result", {}), reply
        self.ws.send_json(c.note("initialized", {}))

    def until(self, predicate):
        while True:
            message = c.recv_reply(self.ws, "tileir contract")
            if predicate(message):
                return message

    def open(self, text):
        self.version += 1
        self.ws.send_json(c.note("textDocument/didOpen", {"textDocument": {
            "uri": URI, "languageId": "dawn", "version": self.version, "text": text}}))

    def change(self, text):
        self.version += 1
        self.ws.send_json(c.note("textDocument/didChange", {
            "textDocument": {"uri": URI, "version": self.version},
            "contentChanges": [{"text": text}]}))

    def diagnostics(self):
        """The diagnostics the server publishes for the current version."""
        want = self.version
        message = self.until(
            lambda m: m.get("method") == "textDocument/publishDiagnostics"
            and m["params"].get("version", want) == want)
        assert message["params"]["uri"] == URI, message
        return message["params"]["diagnostics"]

    def hover_at(self, text, needle):
        line, column = next(
            (i, row.index(needle) + 1)
            for i, row in enumerate(text.split("\n")) if needle in row)
        self.next_id += 1
        ident = self.next_id
        self.ws.send_json(c.rpc(ident, "textDocument/hover", {
            "textDocument": {"uri": URI}, "position": {"line": line, "character": column}}))
        return self.until(lambda m: m.get("id") == ident).get("result")

    def close(self):
        self.ws.close()


def messages(diagnostics):
    return " | ".join(d["message"].split("\n")[0] for d in diagnostics)


def with_gateway(tile_main, dawnc, body):
    port = c.free_port()
    with tempfile.TemporaryDirectory() as work:
        shome, sbin, slog = install_java_sentinels(work)
        log_path = os.path.join(work, "gateway.log")
        gateway = start_gateway(port, log_path, tile_main=tile_main, dawnc=dawnc,
                                sentinel_home=shome, sentinel_bin=sbin)
        try:
            c.wait_until(lambda: gateway.poll() is None and _listening(port), timeout=20)
            session = Session(port)
            try:
                body(session)
            finally:
                session.close()
        finally:
            gateway.terminate()
            try:
                gateway.wait(timeout=10)
            except subprocess.TimeoutExpired:
                gateway.kill()
                gateway.wait(timeout=5)
        hits = sentinel_hits(slog)
        assert not hits, ("LSP_EXECUTED_JAVA", hits)


def _listening(port):
    import socket
    try:
        socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
        return True
    except OSError:
        return False


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--self-test", action="store_true",
                        help="run the native ELF gate and Java sentinel negative controls and exit")
    parser.add_argument("--dawnc", help="path to the native dawnc ELF binary (default: PLAY_TEST_DAWNC / DAWNC_BIN / native bin/dawn)")
    args = parser.parse_args()

    want_ver = expected_version()
    if args.self_test:
        native_boundary_controls(want_ver)
        return
    with tempfile.TemporaryDirectory(prefix="lsp-tileir-probe-") as work:
        shome, sbin, slog = install_java_sentinels(work)
        dawnc, banner = verify_native_dawnc(resolve_dawnc(args.dawnc), want_ver, shome, sbin, slog)
    c.ok(f"resolved native LSP binary ({banner})")

    sample = read_sample()
    tile_main = os.path.join(ROOT, "playground", "lsp-tile", "src", "main.dawn")
    assert os.path.isfile(tile_main), tile_main

    # the project's manifest names exactly the runner's three packages
    with open(os.path.join(ROOT, "playground", "lsp-tile", "dawn.toml"), encoding="utf-8") as stream:
        manifest = stream.read()
    deps = [line.split("=")[0].strip() for line in manifest.split("[deps]", 1)[1].split("\n") if "=" in line]
    assert deps == ["tileir", "tileref", "tileinterp"], deps
    c.ok("the language service's project names the runner's three packages and no others")

    def flow(session):
        # a tileir program: no false errors, and hover knows a tileir name
        session.open(sample)
        found = session.diagnostics()
        assert found == [], ("TILEIR_FALSE_ERRORS", messages(found))
        c.ok("the flash attention starter has no diagnostics")
        hover = session.hover_at(sample, "load_cell(q)")
        assert hover and "load_cell" in json.dumps(hover), ("TILEIR_HOVER", hover)
        c.ok("hover answers on a tileir name")

        # a dependency the visitor writes is not honoured: json is not in the manifest
        session.change("use json/value.{Json}\n" + sample)
        found = session.diagnostics()
        assert found and "json" in messages(found), ("SMUGGLED_DEPENDENCY_RESOLVED", messages(found))
        c.ok("a dependency written into the program does not resolve")

        # the buffer stops being a tileir program: analysed as the untitled buffer it was
        session.change(PLAIN_ERROR)
        found = session.diagnostics()
        assert found and "nope" in messages(found) and "tileir" not in messages(found), messages(found)
        c.ok("a program that does not import tileir is analysed as before")

        # and becomes one again
        session.change(sample)
        found = session.diagnostics()
        assert found == [], ("TILEIR_FALSE_ERRORS_AFTER_SWITCH", messages(found))
        assert session.hover_at(sample, "load_cell(q)"), "hover after switching back"
        c.ok("a buffer that becomes a tileir program, again, resolves it")

    with_gateway(tile_main, dawnc, flow)
    c.ok("native dawnc lsp session executed with zero Java sentinel hits")

    # the negative control: no project, the old behaviour, false errors
    def old(session):
        session.open(sample)
        found = session.diagnostics()
        assert len(found) > 0, "the control did not reproduce the false errors"
        c.ok("without the project the same starter is full of false errors (control)")

    with_gateway("", dawnc, old)
    print("----")
    print("tileir language service (native dawnc lsp): passed")


if __name__ == "__main__":
    main()
