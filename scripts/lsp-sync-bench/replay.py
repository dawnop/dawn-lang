#!/usr/bin/env python3
"""Reproducible VS Code timing replay harness for LSP scheduling (#790).

Why this file exists: scripts/lsp-liveness.py verifies deterministic queue
invariants on a tiny synthetic buffer, while scripts/lsp-sync-bench/bench.py
measures single-edit sync latency. Neither replays a realistic VS Code typing
sequence (continuous didChange interleaved with $/cancelRequest, codeAction,
documentSymbol, completion, and semanticTokens/full) against a real selfhost
workspace module such as driver/analyze or check/types.

Choices that are not obvious:

- Stdout is drained on a background thread so large semanticTokens and
  documentSymbol responses never deadlock against 70-250 KiB Full-sync
  didChange writes on the 64 KiB pipe buffer.
- Not a CI gate: wall-clock timings depend on shared runner load. Run against
  any built selfhost jar (and optionally against a baseline jar) to compare
  stop-typing-to-diagnostics latency, stale publishes, and missed cancels.
- The edit locator follows scripts/lsp-sync-bench/bench.py: every literal fn
  head must match exactly once, failing with exit status 2 before any JVM
  starts if an anchor moves.

Exit status: 0 when every checked VS Code mode stays within --max-ratio of
sync-only on the target module; 1 when a ratio is exceeded; 2 on usage or
harness error.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
JVM_OPTS = ["-Xss512m", "-Xmx2g", "-XX:+UseParallelGC"]
OPEN = ["main", "front/ast", "check/checker", "check/types", "driver/analyze", "jvm/emit"]
BARRIER = "dawn/replayBarrier"
TIMEOUT_S = 180.0

BODY_LINES = [
    "let replay_val = 12345",
    "let second_var = replay_probe_fn(1, 2)",
    "let third_check = if true { 10 } else { 20 }",
]
DECL_LINES = [
    "pub type ReplayProbeA = ProbeA1(x: Int)",
    "pub type ReplayProbeB = { a: Int, b: String }",
    "pub fn replay_pub_sig(n: Int) -> Int = n + 1",
]


class Harness(Exception):
    """Usage or environment error (exit status 2)."""


def frame(msg: dict) -> bytes:
    body = json.dumps(msg, separators=(",", ":")).encode("utf-8")
    return b"Content-Length: %d\r\n\r\n" % len(body) + body


def insert_line_at_fn(text: str, fn_name: str, snippet: str) -> tuple[str, int, int]:
    """Insert `snippet` as the first line of `fn_name`'s block body."""
    matches = list(re.finditer(r"^(?:pub(?:\([a-z]+\))? )?fn " + re.escape(fn_name) + r"\b", text, re.M))
    if len(matches) != 1:
        raise Harness(f"anchor 'fn {fn_name}': {len(matches)} matches, expected 1")
    idx = text.find("= {\n", matches[0].end())
    if idx < 0:
        raise Harness(f"fn {fn_name}: missing block body opener '= {{\\n'")
    ins = idx + 4
    line0 = text[:ins].count("\n")
    return text[:ins] + "  " + snippet + "\n" + text[ins:], line0, 2 + len(snippet)


def append_decl_at_end(base_text: str, snippet: str) -> tuple[str, int, int]:
    """Append `snippet` as a new top-level declaration at the end of the file."""
    if not base_text.endswith("\n"):
        base_text = base_text + "\n"
    line0 = base_text.count("\n")
    return base_text + snippet + "\n", line0, len(snippet)


class LspClient:
    """Async-stdout LSP client recording arrival timestamps for every frame."""

    def __init__(self, cmd: list[str], cwd: Path, env: dict[str, str]):
        self.err = tempfile.TemporaryFile()
        self.proc = subprocess.Popen(
            cmd, cwd=cwd, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err,
            start_new_session=True,
        )
        self.lock = threading.Lock()
        self.cond = threading.Condition(self.lock)
        self.frames: list[tuple[float, dict]] = []
        self.replied_ids: set[int] = set()
        self.reader_error: Exception | None = None
        self.eof = False
        self.next_id = 1
        self.reader = threading.Thread(target=self._read_loop, daemon=True)
        self.reader.start()

    def _read_loop(self) -> None:
        buf = bytearray()
        fd = self.proc.stdout.fileno()
        try:
            while True:
                chunk = os.read(fd, 1 << 16)
                now = time.monotonic()
                if not chunk:
                    with self.cond:
                        self.eof = True
                        self.cond.notify_all()
                    return
                buf.extend(chunk)
                parsed = []
                while True:
                    end = buf.find(b"\r\n\r\n")
                    if end < 0:
                        break
                    m = re.search(rb"Content-Length:\s*(\d+)", bytes(buf[:end]), re.I)
                    if m is None:
                        raise RuntimeError("frame without Content-Length")
                    stop = end + 4 + int(m.group(1))
                    if len(buf) < stop:
                        break
                    parsed.append((now, json.loads(bytes(buf[end + 4:stop]))))
                    del buf[:stop]
                if parsed:
                    with self.cond:
                        self.frames.extend(parsed)
                        for _, msg in parsed:
                            if "id" in msg and "method" not in msg and isinstance(msg.get("id"), int):
                                self.replied_ids.add(msg["id"])
                        self.cond.notify_all()
        except Exception as exc:
            with self.cond:
                self.reader_error = exc
                self.eof = True
                self.cond.notify_all()

    def send(self, msg: dict) -> None:
        try:
            self.proc.stdin.write(frame(msg))
            self.proc.stdin.flush()
        except (BrokenPipeError, OSError) as exc:
            raise Harness(f"server closed stdin: {exc}; {self.stderr_tail()}") from exc

    def notify(self, method: str, params) -> None:
        self.send({"jsonrpc": "2.0", "method": method, "params": params})

    def send_request(self, method: str, params) -> int:
        rid = self.next_id
        self.next_id += 1
        self.send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        return rid

    def wait_id(self, rid: int, deadline: float) -> tuple[float, dict]:
        seen = 0
        with self.cond:
            while True:
                for i in range(seen, len(self.frames)):
                    if self.frames[i][1].get("id") == rid:
                        return self.frames[i]
                seen = len(self.frames)
                if self.reader_error is not None:
                    raise Harness(f"reader failed: {self.reader_error}; {self.stderr_tail()}")
                if self.eof:
                    raise Harness("server exited unexpectedly: " + self.stderr_tail())
                left = deadline - time.monotonic()
                if left <= 0:
                    raise Harness(f"timed out waiting for id {rid}: " + self.stderr_tail())
                self.cond.wait(timeout=min(left, 0.1))

    def wait_publish(self, uri: str, version: int, deadline: float) -> float:
        seen = 0
        with self.cond:
            while True:
                for i in range(seen, len(self.frames)):
                    t, m = self.frames[i]
                    if (m.get("method") == "textDocument/publishDiagnostics"
                            and m["params"].get("uri") == uri
                            and m["params"].get("version") == version):
                        return t
                seen = len(self.frames)
                if self.reader_error is not None:
                    raise Harness(f"reader failed: {self.reader_error}; {self.stderr_tail()}")
                if self.eof:
                    raise Harness("server exited unexpectedly: " + self.stderr_tail())
                left = deadline - time.monotonic()
                if left <= 0:
                    raise Harness(f"timed out waiting for publish v{version}: " + self.stderr_tail())
                self.cond.wait(timeout=min(left, 0.1))

    def clear_frames(self) -> None:
        with self.cond:
            self.frames.clear()
            self.replied_ids.clear()

    def is_replied(self, rid: int) -> bool:
        with self.cond:
            return rid in self.replied_ids

    def snapshot_frames(self) -> list[tuple[float, dict]]:
        with self.cond:
            return list(self.frames)

    def barrier(self) -> float:
        rid = self.send_request(BARRIER, {})
        t, _ = self.wait_id(rid, time.monotonic() + TIMEOUT_S)
        return t

    def stderr_tail(self) -> str:
        self.err.seek(0)
        return self.err.read().decode("utf-8", "replace")[-600:]

    def close(self) -> None:
        try:
            rid = self.send_request("shutdown", None)
            self.wait_id(rid, time.monotonic() + 10.0)
            self.notify("exit", None)
            self.proc.wait(timeout=10)
        except Exception:
            pass
        if self.proc.poll() is None:
            try:
                os.killpg(self.proc.pid, 9)
            except OSError:
                pass
            self.proc.wait()
        self.err.close()


def run_mode(
    cmd: list[str],
    root: Path,
    env: dict[str, str],
    target_mod: str,
    edit_kind: str,
    fn_name: str,
    mode: str,
    lines_to_type: list[str],
    gap_s: float,
    word_pause_s: float,
    delayer_s: float,
) -> dict:
    src = root / "selfhost" / "src"
    texts = {m: (src / f"{m}.dawn").read_text(encoding="utf-8") for m in OPEN}
    uris = {m: (src / f"{m}.dawn").resolve().as_uri() for m in OPEN}
    target_uri = uris[target_mod]
    base_text = texts[target_mod]

    def make_edit(snippet: str) -> tuple[str, int, int]:
        if edit_kind == "body":
            return insert_line_at_fn(base_text, fn_name, snippet)
        return append_decl_at_end(base_text, snippet)

    # Validate anchor before launching JVM.
    make_edit("let warm = 1" if edit_kind == "body" else "pub type WarmProbe = WarmA")

    cli = LspClient(cmd, root / "selfhost", env)
    try:
        rid = cli.send_request("initialize", {"processId": None, "rootUri": None, "capabilities": {}})
        cli.wait_id(rid, time.monotonic() + TIMEOUT_S)
        cli.notify("initialized", {})
        for m in OPEN:
            cli.notify("textDocument/didOpen", {"textDocument": {
                "uri": uris[m], "languageId": "dawn", "version": 1, "text": texts[m]}})
        cli.barrier()

        wtxt, _, _ = make_edit("let warm = 1" if edit_kind == "body" else "pub type WarmProbe = WarmA")
        cli.notify("textDocument/didChange", {
            "textDocument": {"uri": target_uri, "version": 2},
            "contentChanges": [{"text": wtxt}],
        })
        cli.barrier()
        cli.notify("textDocument/didChange", {
            "textDocument": {"uri": target_uri, "version": 3},
            "contentChanges": [{"text": base_text}],
        })
        cli.barrier()

        version = 3
        edit_latencies: list[float] = []
        ws_latencies: list[float] = []
        total_publishes = 0
        total_stale_publishes = 0
        total_cancelled = 0
        total_completed = 0
        total_cancel_missed = 0
        total_keys = 0

        for line_str in lines_to_type:
            cli.clear_frames()
            version_sent_at: dict[int, float] = {}
            inflight_reqs: list[int] = []
            cancelled_ids: set[int] = set()
            pending_sync: tuple[int, str, int, int, float] | None = None
            last_key_time = time.monotonic()

            def cancel_inflight() -> None:
                nonlocal inflight_reqs
                if mode in ("vscode-c", "vscode-qs"):
                    for r in inflight_reqs:
                        if not cli.is_replied(r):
                            cancelled_ids.add(r)
                            cli.notify("$/cancelRequest", {"id": r})
                inflight_reqs = []

            def flush_sync(now_t: float) -> None:
                nonlocal pending_sync
                if pending_sync is None:
                    return
                v, txt, l0, c0, _ = pending_sync
                pending_sync = None
                cli.notify("textDocument/didChange", {
                    "textDocument": {"uri": target_uri, "version": v},
                    "contentChanges": [{"text": txt}],
                })
                version_sent_at[v] = now_t
                if mode in ("vscode-c", "vscode-qs"):
                    r1 = cli.send_request("textDocument/codeAction", {
                        "textDocument": {"uri": target_uri},
                        "range": {"start": {"line": l0, "character": c0}, "end": {"line": l0, "character": c0}},
                        "context": {"diagnostics": []},
                    })
                    r2 = cli.send_request("textDocument/documentSymbol", {
                        "textDocument": {"uri": target_uri},
                    })
                    inflight_reqs.extend([r1, r2])
                if mode == "vscode-c":
                    r3 = cli.send_request("textDocument/semanticTokens/full", {
                        "textDocument": {"uri": target_uri},
                    })
                    inflight_reqs.append(r3)
                elif mode == "vscode-qs":
                    r3 = cli.send_request("textDocument/completion", {
                        "textDocument": {"uri": target_uri},
                        "position": {"line": l0, "character": c0},
                    })
                    r4 = cli.send_request("textDocument/semanticTokens/full", {
                        "textDocument": {"uri": target_uri},
                    })
                    inflight_reqs.extend([r3, r4])

            for k in range(1, len(line_str) + 1):
                total_keys += 1
                gap = word_pause_s if (k > 1 and line_str[k - 2] == " ") else gap_s
                target_t = last_key_time + (gap if k > 1 else 0.0)
                while True:
                    now_t = time.monotonic()
                    if pending_sync is not None and now_t - pending_sync[4] >= delayer_s:
                        flush_sync(now_t)
                    if now_t >= target_t:
                        break
                    time.sleep(min(0.005, target_t - now_t))
                now_t = time.monotonic()
                last_key_time = now_t
                txt, l0, c0 = make_edit(line_str[:k])
                cancel_inflight()
                version += 1
                pending_sync = (version, txt, l0, c0, now_t)
                if mode == "vscode-qs" and (line_str[k - 1].isalnum() or line_str[k - 1] == "_"):
                    flush_sync(now_t)

            if pending_sync is not None:
                wait_until = pending_sync[4] + delayer_s
                while time.monotonic() < wait_until:
                    time.sleep(0.005)
                flush_sync(time.monotonic())

            final_v = version
            pub_t = cli.wait_publish(target_uri, final_v, time.monotonic() + TIMEOUT_S)
            bar_t = cli.barrier()
            edit_latencies.append((pub_t - last_key_time) * 1000.0)
            ws_latencies.append((bar_t - last_key_time) * 1000.0)

            for t, m in cli.snapshot_frames():
                if m.get("method") == "textDocument/publishDiagnostics" and m["params"].get("uri") == target_uri:
                    total_publishes += 1
                    pv = m["params"].get("version")
                    if pv is not None and pv < final_v:
                        if any(st_t < t for sv, st_t in version_sent_at.items() if sv > pv):
                            total_stale_publishes += 1
                elif "id" in m and "method" not in m:
                    rid_got = m.get("id")
                    if m.get("error", {}).get("code") == -32800:
                        total_cancelled += 1
                    elif "result" in m:
                        total_completed += 1
                        if rid_got in cancelled_ids:
                            total_cancel_missed += 1

            version += 1
            cli.notify("textDocument/didChange", {
                "textDocument": {"uri": target_uri, "version": version},
                "contentChanges": [{"text": base_text}],
            })
            cli.barrier()

        return {
            "module": target_mod,
            "kind": edit_kind,
            "mode": mode,
            "keys": total_keys,
            "edit_ms": [round(x, 1) for x in edit_latencies],
            "edit_median_ms": round(statistics.median(edit_latencies), 1),
            "ws_ms": [round(x, 1) for x in ws_latencies],
            "ws_median_ms": round(statistics.median(ws_latencies), 1),
            "publishes": total_publishes,
            "stale_publishes": total_stale_publishes,
            "stale_per_100_keys": round(total_stale_publishes * 100.0 / max(1, total_keys), 1),
            "cancelled_reqs": total_cancelled,
            "completed_reqs": total_completed,
            "cancel_missed": total_cancel_missed,
        }
    finally:
        cli.close()


def self_test() -> None:
    sample = "pub fn seg_ok(s: String) -> Bool = {\n  true\n}\n"
    edited, line0, col0 = insert_line_at_fn(sample, "seg_ok", "let x = 1")
    assert line0 == 1 and col0 == 11 and "  let x = 1\n  true\n" in edited
    appended, l1, c1 = append_decl_at_end(sample, "pub type T = A")
    assert l1 == 3 and c1 == 14 and appended.endswith("pub type T = A\n")
    try:
        insert_line_at_fn(sample + sample, "seg_ok", "let x = 1")
    except Harness:
        pass
    else:
        raise AssertionError("expected duplicate anchor refusal")
    # Real tree anchor check.
    analyze_text = (ROOT / "selfhost" / "src" / "driver" / "analyze.dawn").read_text(encoding="utf-8")
    insert_line_at_fn(analyze_text, "seg_ok", "let x = 1")
    print("OK: lsp-replay self-test")


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--jar", type=Path, help="selfhost compiler jar under test")
    ap.add_argument("--std", type=Path, default=ROOT / "std", help="DAWN_STD directory")
    ap.add_argument("--root", type=Path, default=ROOT, help="checkout containing selfhost/")
    ap.add_argument("--module", default="driver/analyze", choices=["driver/analyze", "check/types"])
    ap.add_argument("--kind", default="body", choices=["body", "decl"])
    ap.add_argument("--fn", default="seg_ok", help="target function for body edits")
    ap.add_argument("--gap-ms", type=float, default=80.0, help="inter-keystroke gap inside words")
    ap.add_argument("--word-pause-ms", type=float, default=280.0, help="pause after spaces (triggers 250ms Delayer)")
    ap.add_argument("--delayer-ms", type=float, default=250.0, help="VS Code Full-sync Delayer window")
    ap.add_argument("--max-ratio", type=float, default=2.0, help="maximum allowed VS Code / sync-only median ratio")
    ap.add_argument("--modes", default="sync-only,vscode-c,vscode-qs", help="comma-separated client modes")
    ap.add_argument("--self-test", action="store_true", help="check edit locators without launching a JVM")
    args = ap.parse_args(argv)

    if args.self_test:
        self_test()
        return 0
    if args.jar is None or not args.jar.is_file():
        ap.error("--jar must point to an existing compiler jar")

    env = os.environ.copy()
    env["LC_ALL"] = "C.UTF-8"
    env["LANG"] = "C.UTF-8"
    env["DAWN_STD"] = str(args.std.resolve())
    cmd = ["java", "-XX:-UsePerfData", *JVM_OPTS, "-jar", str(args.jar.resolve()), "lsp"]
    lines = BODY_LINES if args.kind == "body" else DECL_LINES
    modes = [m.strip() for m in args.modes.split(",") if m.strip()]

    try:
        results = {}
        for mode in modes:
            res = run_mode(
                cmd, args.root.resolve(), env, args.module, args.kind, args.fn, mode,
                lines, args.gap_ms / 1000.0, args.word_pause_ms / 1000.0, args.delayer_ms / 1000.0,
            )
            results[mode] = res
            print(json.dumps(res), flush=True)
    except Harness as exc:
        print(f"lsp-replay: error: {exc}", file=sys.stderr)
        return 2

    if "sync-only" in results:
        base = results["sync-only"]["edit_median_ms"]
        bad = []
        for mode, res in results.items():
            if mode == "sync-only":
                continue
            ratio = res["edit_median_ms"] / max(1.0, base)
            if ratio > args.max_ratio:
                bad.append(f"{mode} edit median {res['edit_median_ms']}ms / {base}ms = {ratio:.2f}x > {args.max_ratio:.2f}x")
        if bad:
            print("lsp-replay: FAIL " + "; ".join(bad), file=sys.stderr)
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
