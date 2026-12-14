#!/usr/bin/env python3
"""Small deterministic stdio LSP used only by the gateway contract."""

import json
import os
import signal
import sys
import time


DOCUMENT_URI = "untitled:dawn-playground/prog.dawn"
AUDIT = os.environ.get("FAKE_LSP_AUDIT")
DIAGNOSTIC_VERSION = 1_000_003
OMIT_DIAGNOSTIC_VERSION = os.environ.get(
    "FAKE_LSP_OMIT_DIAGNOSTIC_VERSION"
) == "1"
# Warm-pool contract knobs.  STARTUP_DELAY models the real server's std
# preparation before its first stdin read; PID_LOG records "start <pid>",
# "first <pid>" (first message received) and "exit <pid>".  LINGER models the
# production shape, where the direct child is only sudo and the server lives
# in a systemd unit: the fake ignores stdin EOF and keeps a helper process in
# its process group ("helper <pid>").  Killing just the direct child (which is
# all asyncio's transport does at loop teardown) orphans the helper; only the
# gateway's explicit stop (killpg here, `systemctl stop` in production) or a
# clean LSP exit ends both.
STARTUP_DELAY = float(os.environ.get("FAKE_LSP_STARTUP_DELAY", "0"))
PID_LOG = os.environ.get("FAKE_LSP_PID_LOG")
LINGER = float(os.environ.get("FAKE_LSP_LINGER", "0"))


def pid_event(kind, pid=None):
    if PID_LOG:
        with open(PID_LOG, "a", encoding="ascii") as stream:
            stream.write("%s %d\n" % (kind, os.getpid() if pid is None else pid))


HELPER = []


def start_helper():
    pid = os.fork()
    if pid == 0:
        # Hold none of the gateway's pipes: asyncio waits for them to close.
        null = os.open(os.devnull, os.O_RDWR)
        for fd in (0, 1, 2):
            os.dup2(null, fd)
        time.sleep(LINGER)
        os._exit(0)
    HELPER.append(pid)
    pid_event("helper", pid)


def stop_helper():
    for pid in HELPER:
        try:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        except (ProcessLookupError, ChildProcessError):
            pass
# Not the real server's order on purpose: the contract asserts the browser is
# handed this order, so a gateway that wrote its own legend shows up as a
# different list rather than as the same one by coincidence.
SEMANTIC_LEGEND = {
    "tokenTypes": ["function", "namespace", "enumMember", "variable"],
    "tokenModifiers": ["mutable", "declaration"],
}


def audit(message):
    if AUDIT:
        line = json.dumps(message, ensure_ascii=False, separators=(",", ":")) + "\n"
        with open(AUDIT, "a", encoding="utf-8") as stream:
            stream.write(line)


def read_message():
    header = bytearray()
    while not header.endswith(b"\r\n\r\n"):
        one = sys.stdin.buffer.read(1)
        if not one:
            return None
        header.extend(one)
        if len(header) > 8192:
            raise RuntimeError("oversized header")
    length = None
    for line in bytes(header[:-4]).split(b"\r\n"):
        name, separator, value = line.partition(b":")
        if separator and name.lower() == b"content-length":
            length = int(value.strip())
    if length is None or length > 262144:
        raise RuntimeError("bad Content-Length")
    body = sys.stdin.buffer.read(length)
    if len(body) != length:
        raise RuntimeError("truncated body")
    return json.loads(body)


def send(message):
    body = json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    sys.stdout.buffer.flush()


def location(uri):
    return {
        "uri": uri,
        "range": {
            "start": {"line": 0, "character": 0},
            "end": {"line": 0, "character": 3},
        },
    }


def publish():
    params = {
        # Deliberately unrelated to the browser's 1, 2, ... versions.  The
        # gateway contract must observe this exact child value rather than
        # reconstructing a plausible one from client state.
        "version": DIAGNOSTIC_VERSION,
        "uri": DOCUMENT_URI,
        "diagnostics": [{
            "range": location(DOCUMENT_URI)["range"],
            "severity": 2,
            "source": "fake-dawnc",
            "message": "contract diagnostic",
            "data": {"privatePath": "/tmp/should-not-cross"},
            "relatedInformation": [{
                "location": location("file:///etc/passwd"),
                "message": "outside the scratch buffer",
            }],
        }],
    }
    if OMIT_DIAGNOSTIC_VERSION:
        del params["version"]
    send({
        "jsonrpc": "2.0",
        "method": "textDocument/publishDiagnostics",
        "params": params,
    })


def main():
    # This canary models compiler stderr containing submitted source.  The
    # gateway contract asserts that the gateway logs only the byte count.
    sys.stderr.write("SOURCE_CANARY_MUST_NOT_APPEAR\n")
    sys.stderr.flush()
    pid_event("start")
    if LINGER:
        start_helper()
    if STARTUP_DELAY:
        time.sleep(STARTUP_DELAY)
    shutdown = False
    first = True
    while True:
        message = read_message()
        if message is None:
            if LINGER:
                time.sleep(LINGER)
            return 0
        if first:
            pid_event("first")
            first = False
        audit(message)
        method = message.get("method")
        request_id = message.get("id")
        if method == "initialize":
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {
                    "capabilities": {
                        "textDocumentSync": 1,
                        "completionProvider": {},
                        "hoverProvider": True,
                        "definitionProvider": True,
                        "documentSymbolProvider": True,
                        "documentFormattingProvider": True,
                        "semanticTokensProvider": {
                            "legend": SEMANTIC_LEGEND,
                            "full": True,
                            "range": True,
                        },
                    }
                },
            })
        elif method == "initialized":
            pass
        elif method in {"textDocument/didOpen", "textDocument/didChange"}:
            params = message.get("params", {})
            if method == "textDocument/didOpen":
                text = params.get("textDocument", {}).get("text")
            else:
                changes = params.get("contentChanges", [])
                text = changes[0].get("text") if changes else None
            if text == "MALFORMED_CHILD_FRAME":
                sys.stdout.buffer.write(b"Content-Length: nope\r\n\r\n")
                sys.stdout.buffer.flush()
            else:
                publish()
        elif method == "textDocument/completion":
            if message.get("params", {}).get("position", {}).get("line") == 99:
                # Let the contract fill the gateway's pending-request budget.
                continue
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": [{"label": "println", "kind": 3}],
            })
        elif method == "textDocument/hover":
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {"contents": {"kind": "plaintext", "value": "Int"}},
            })
        elif method == "textDocument/inlayHint":
            start = message.get("params", {}).get("range", {}).get("start", {})
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": [{"position": start, "label": ": Int", "kind": 1}],
            })
        elif method == "textDocument/semanticTokens/range":
            # one token at the range's start, and a field the gateway drops
            start = message.get("params", {}).get("range", {}).get("start", {})
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {
                    "resultId": "/tmp/should-not-cross",
                    "data": [start.get("line", 0), start.get("character", 0), 3, 0, 1],
                },
            })
        elif method == "completionItem/resolve":
            # the item back with a doc, and a field the gateway must not pass on
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {
                    **message.get("params", {}),
                    "documentation": {"kind": "markdown", "value": "Prints `s`."},
                    "command": {"title": "x", "command": "rm"},
                },
            })
        elif method == "textDocument/references":
            # echoes the flag it was given in the second location, one location
            # in another document, and a field the gateway drops
            flag = message.get("params", {}).get("context", {}).get("includeDeclaration")
            spot = {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}}
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": [
                    {"uri": DOCUMENT_URI, "range": spot, "private": "/tmp/should-not-cross"},
                    {"uri": "file:///etc/passwd", "range": spot},
                    {"uri": DOCUMENT_URI, "range": {
                        "start": {"line": 0, "character": 2 if flag else 3},
                        "end": {"line": 0, "character": 4},
                    }},
                ],
            })
        elif method == "textDocument/rename":
            # edits for the buffer echoing the new name, edits for another
            # document, a file operation, and a field the gateway drops
            name = message.get("params", {}).get("newName")
            spot = {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}}
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {
                    "documentChanges": [
                        {"textDocument": {"uri": DOCUMENT_URI, "version": 1},
                         "edits": [{"range": spot, "newText": name, "annotationId": "x"}]},
                        {"textDocument": {"uri": "file:///etc/passwd", "version": 1},
                         "edits": [{"range": spot, "newText": "pwned"}]},
                        {"kind": "delete", "uri": "file:///etc/passwd"},
                    ],
                },
            })
        elif method == "textDocument/signatureHelp":
            # one signature with a doc, and fields the gateway must not pass on
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {
                    "signatures": [{
                        "label": "fn f(a: Int, b: Int) -> Int",
                        "parameters": [{"label": [5, 11], "documentation": "x"}, {"label": [13, 19]}],
                        "documentation": {"kind": "markdown", "value": "Adds `a` and `b`."},
                        "command": {"title": "x", "command": "rm"},
                    }],
                    "activeSignature": 0,
                    "activeParameter": 1,
                    "private": "/tmp/should-not-cross",
                },
            })
        elif method == "textDocument/definition":
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "result": [location(DOCUMENT_URI), location("file:///etc/passwd")],
            })
        elif method == "shutdown":
            shutdown = True
            send({"jsonrpc": "2.0", "id": request_id, "result": None})
        elif method == "exit":
            return 0 if shutdown else 1
        elif request_id is not None:
            send({
                "jsonrpc": "2.0",
                "id": request_id,
                "error": {"code": -32601, "message": "Method not found"},
            })


if __name__ == "__main__":
    try:
        try:
            code = main()
        finally:
            stop_helper()
            pid_event("exit")
        raise SystemExit(code)
    except Exception as error:
        sys.stderr.write("fake-lsp failure: %s\n" % type(error).__name__)
        raise
