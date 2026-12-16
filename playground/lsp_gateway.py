#!/usr/bin/env python3
"""Bounded WebSocket-to-stdio bridge for the Playground's native LSP.

One accepted WebSocket owns one ``dawnc lsp`` process.  This file deliberately
does not turn the LSP server into a multi-tenant process: the process boundary
is the session boundary, so request ids, lifecycle state and diagnostics can
never be routed to another browser by mistake.

There is no server-side WebSocket API in the JDK used by ``packages/web`` and
the repository has no pinned WebSocket dependency.  The gateway therefore
implements only the small RFC 6455 server surface it needs, in the Python
standard library already used by the repository's deployment checks:

* one bounded HTTP upgrade on a loopback listener;
* masked text messages, fragmentation, ping/pong and close;
* no extensions, binary messages, cookies or application-level sessions.

Every public limit has a hard ceiling below.  Environment variables are
range-checked, and the production unit pins the intended public policy.

``dawnc lsp`` spends about two seconds preparing its embedded std before it
reads its first message, and none of that work depends on the session.  So
the gateway may start that same sandboxed command before a browser arrives
(``WarmSandboxPool``).  A warm child has never received a byte: a connection
takes it out of the pool, owns it alone, and it is destroyed when the
connection ends, exactly like a cold one.  It is never handed back.  Warm and
active children share one budget, ``max_sessions``, so the slice ceiling of
the cold-start design still holds (docs/playground-lsp-design.md §12).
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import binascii
import hashlib
import importlib.util
import json
import logging
import math
import os
import secrets
import shlex
import signal
import struct
import sys
import time
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, NoReturn


LOG = logging.getLogger("dawn-play-lsp")

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
SUBPROTOCOL = "dawn-lsp-v1"
DOCUMENT_URI = "untitled:dawn-playground/prog.dawn"

# A program that imports tileir needs the runner's fixed project to resolve
# `use tileir/` (playground/src/play/exec.dawn stages it the same way for /run).
# The browser's one URI never changes; what the child is told does: such a
# buffer is opened as `src/main.dawn` of playground/lsp-tile, a project whose
# manifest names exactly the two packages the runner's does, and every other
# buffer stays the untitled one. The test is the runner's and the page's
# (play/contract.dawn `wants_tileir`, compile-state.ts `wantsTileir`).
TILE_MARKER = "use tileir/"


def wants_tileir(text: str) -> bool:
    return TILE_MARKER in text

HARD_MAX_SESSIONS = 2
HARD_SOURCE_BYTES = 65_536
HARD_MESSAGE_BYTES = 262_144
HARD_HEADER_BYTES = 8_192
HARD_IDLE_SECONDS = 600
HARD_LIFETIME_SECONDS = 1_800
HARD_SETUP_SECONDS = 15
HARD_HANDSHAKES = 32
HARD_FRAMES_PER_MESSAGE = 64
HARD_CONTROL_FRAMES_PER_MESSAGE = 32
HARD_PENDING_REQUESTS = 16
HARD_MESSAGES_PER_SESSION = 20_000
HARD_IO_SECONDS = 5
MESSAGE_BURST = 64.0
MESSAGE_RATE_PER_SECOND = 10.0
# run-lsp-sandboxed.sh pins RuntimeMaxSec=31m on every transient unit.  That
# clock starts when the unit starts, not when a connection claims it, so a
# warm child's age is subtracted from the session it ends up serving.
SANDBOX_RUNTIME_SECONDS = 31 * 60
SANDBOX_RUNTIME_MARGIN_SECONDS = 30
# A pool child older than this is retired and replaced.  The ceiling keeps a
# claimed child at least 1860 - 30 - 1200 = 630 seconds of session.
HARD_WARM_MAX_AGE_SECONDS = 1_200
# A child that dies before it is claimed, or a spawn that fails, delays the
# next refill: 1, 2, 4 ... seconds, capped, so a broken binary is not
# restarted in a tight loop.  A claim or an age retirement resets it.
WARM_BACKOFF_INITIAL_SECONDS = 1.0
WARM_BACKOFF_MAX_SECONDS = 60.0
# Peer close reasons are client-chosen text: logged as a short JSON string.
CLOSE_REASON_LOG_CHARS = 64

DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 8088
DEFAULT_MAX_SESSIONS = 2
DEFAULT_SOURCE_BYTES = HARD_SOURCE_BYTES
DEFAULT_MESSAGE_BYTES = HARD_MESSAGE_BYTES
DEFAULT_IDLE_SECONDS = HARD_IDLE_SECONDS
DEFAULT_LIFETIME_SECONDS = HARD_LIFETIME_SECONDS
DEFAULT_SETUP_SECONDS = HARD_SETUP_SECONDS
DEFAULT_HANDSHAKE_SECONDS = 5
DEFAULT_PING_SECONDS = 30
DEFAULT_SHUTDOWN_SECONDS = 2
DEFAULT_WARM_POOL_SIZE = 1
DEFAULT_WARM_MAX_AGE_SECONDS = 600
DEFAULT_SANDBOX = "/opt/dawn/playground/sandbox/run-lsp-sandboxed.sh"
HTTP_TOKEN_CHARS = frozenset(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~"
)
MAX_JSONRPC_INTEGER = 9_007_199_254_740_991
# A semantic token legend is a short list of short names (the server's is 13
# types and 4 modifiers). Modifiers are bits of one integer, and sixteen of
# them keep that integer to five digits like every other one in a token.
MAX_LEGEND_TYPES = 64
MAX_LEGEND_MODIFIERS = 16
MAX_LEGEND_NAME = 32
# The widest one semantic-tokens integer can be once encoded: five digits
# (lines, columns and lengths stay under the 65,536-byte source cap, the type
# under 64, the modifier bits under 2**16), and a comma.
SEMANTIC_INT_BYTES = 6


def _site_origin() -> str:
    """The default Origin: the public site's, DAWN_SITE_ORIGIN.

    Named once, in scripts/repo.env, and read through scripts/repo_env.py,
    which takes DAWN_SITE_ORIGIN from the environment first (the production
    unit's EnvironmentFile= sets it). Loaded by path because the unit runs
    this file with `python3 -I`, which keeps its directory off sys.path; the
    deployed root is laid out like the repository (/opt/dawn/playground/ and
    /opt/dawn/scripts/, shipped by playground/deploy/redeploy.sh).
    """
    path = Path(__file__).resolve().parent.parent / "scripts" / "repo_env.py"
    spec = importlib.util.spec_from_file_location("repo_env", path)
    if spec is None or spec.loader is None or not path.is_file():
        raise SystemExit(f"PLAY_LSP_ORIGINS is unset and {path} is missing")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.site_origin()


class GatewayError(Exception):
    """A client protocol failure that becomes a WebSocket close."""

    def __init__(self, code: int, reason: str):
        super().__init__(reason)
        self.code = code
        self.reason = reason


class ChildProtocolError(Exception):
    """The child stopped speaking bounded LSP framing/JSON."""


def _env_int(name: str, default: int, *, minimum: int, maximum: int) -> int:
    raw = os.environ.get(name)
    if raw is None:
        return default
    try:
        value = int(raw, 10)
    except ValueError as exc:
        raise SystemExit(f"{name} must be an integer, got {raw!r}") from exc
    if not minimum <= value <= maximum:
        raise SystemExit(f"{name} must be in {minimum}..{maximum}, got {value}")
    return value


def _env_bool(name: str, default: bool = False) -> bool:
    raw = os.environ.get(name)
    if raw is None:
        return default
    if raw == "1":
        return True
    if raw == "0":
        return False
    raise SystemExit(f"{name} must be 0 or 1, got {raw!r}")


def _tile_uri() -> str:
    """The file URI of the tileir project's main file: PLAY_LSP_TILE_MAIN
    (empty: none, the untitled buffer for every program), or
    playground/lsp-tile/src/main.dawn beside this file when it is there."""
    raw = os.environ.get("PLAY_LSP_TILE_MAIN")
    if raw == "":
        return ""
    path = Path(raw) if raw else Path(__file__).resolve().parent / "lsp-tile" / "src" / "main.dawn"
    if not path.is_absolute() or not path.is_file() or not (path.parent.parent / "dawn.toml").is_file():
        if raw:
            raise SystemExit("PLAY_LSP_TILE_MAIN must be an absolute file inside a project with a dawn.toml")
        return ""
    return path.as_uri()


@dataclass(frozen=True)
class Config:
    host: str
    port: int
    origins: frozenset[str]
    max_sessions: int
    source_bytes: int
    message_bytes: int
    idle_seconds: int
    lifetime_seconds: int
    setup_seconds: int
    handshake_seconds: int
    ping_seconds: int
    shutdown_seconds: int
    unsafe_local: bool
    child_argv: tuple[str, ...]
    sandbox_script: str
    # The file URI of the tileir project's `src/main.dawn`, or "" when this
    # deploy has no such project (a tileir buffer is then the untitled one, as
    # before).
    tile_uri: str = ""
    # Unclaimed warm children kept ready (0 disables the pool) and how long
    # one may wait before it is replaced.
    warm_pool_size: int = 0
    warm_max_age_seconds: int = DEFAULT_WARM_MAX_AGE_SECONDS

    @staticmethod
    def from_env() -> "Config":
        origins_raw = os.environ.get("PLAY_LSP_ORIGINS")
        if origins_raw is None:
            origins_raw = _site_origin()
        origins = frozenset(item.strip() for item in origins_raw.split(",") if item.strip())
        if not origins:
            raise SystemExit("PLAY_LSP_ORIGINS must name at least one exact Origin")

        unsafe = _env_bool("PLAY_LSP_UNSAFE_LOCAL")
        child_raw = os.environ.get("PLAY_LSP_CHILD", "")
        if unsafe:
            if not child_raw:
                raise SystemExit("PLAY_LSP_UNSAFE_LOCAL=1 requires PLAY_LSP_CHILD")
            child_argv = tuple(shlex.split(child_raw))
            if not child_argv:
                raise SystemExit("PLAY_LSP_CHILD is empty")
        else:
            if child_raw:
                raise SystemExit("PLAY_LSP_CHILD is only allowed with PLAY_LSP_UNSAFE_LOCAL=1")
            child_argv = ()

        host = os.environ.get("PLAY_LSP_HOST", DEFAULT_HOST)
        if host not in {"127.0.0.1", "::1"}:
            raise SystemExit("PLAY_LSP_HOST must be a numeric loopback address")
        sandbox_script = os.environ.get("PLAY_LSP_SANDBOX_SCRIPT", DEFAULT_SANDBOX)
        if not unsafe and (
            not os.path.isabs(sandbox_script)
            or not os.path.isfile(sandbox_script)
            or not os.access(sandbox_script, os.X_OK)
        ):
            raise SystemExit(
                "PLAY_LSP_SANDBOX_SCRIPT must be an absolute executable file"
            )

        max_sessions = _env_int(
            "PLAY_LSP_MAX_SESSIONS",
            DEFAULT_MAX_SESSIONS,
            minimum=1,
            maximum=HARD_MAX_SESSIONS,
        )
        warm_pool_size = _env_int(
            "PLAY_LSP_WARM_POOL_SIZE",
            min(DEFAULT_WARM_POOL_SIZE, max_sessions),
            minimum=0,
            maximum=HARD_MAX_SESSIONS,
        )
        if warm_pool_size > max_sessions:
            # Warm and active children share one budget; a larger pool could
            # only ever be partly filled.
            raise SystemExit(
                "PLAY_LSP_WARM_POOL_SIZE must not exceed PLAY_LSP_MAX_SESSIONS"
            )
        return Config(
            host=host,
            port=_env_int("PLAY_LSP_PORT", DEFAULT_PORT, minimum=1, maximum=65_535),
            origins=origins,
            max_sessions=max_sessions,
            source_bytes=_env_int(
                "PLAY_LSP_SOURCE_BYTES",
                DEFAULT_SOURCE_BYTES,
                minimum=1,
                maximum=HARD_SOURCE_BYTES,
            ),
            message_bytes=_env_int(
                "PLAY_LSP_MESSAGE_BYTES",
                DEFAULT_MESSAGE_BYTES,
                minimum=1_024,
                maximum=HARD_MESSAGE_BYTES,
            ),
            idle_seconds=_env_int(
                "PLAY_LSP_IDLE_SECONDS",
                DEFAULT_IDLE_SECONDS,
                minimum=1,
                maximum=HARD_IDLE_SECONDS,
            ),
            lifetime_seconds=_env_int(
                "PLAY_LSP_LIFETIME_SECONDS",
                DEFAULT_LIFETIME_SECONDS,
                minimum=2,
                maximum=HARD_LIFETIME_SECONDS,
            ),
            setup_seconds=_env_int(
                "PLAY_LSP_SETUP_SECONDS",
                DEFAULT_SETUP_SECONDS,
                minimum=1,
                maximum=HARD_SETUP_SECONDS,
            ),
            handshake_seconds=_env_int(
                "PLAY_LSP_HANDSHAKE_SECONDS",
                DEFAULT_HANDSHAKE_SECONDS,
                minimum=1,
                maximum=30,
            ),
            ping_seconds=_env_int(
                "PLAY_LSP_PING_SECONDS",
                DEFAULT_PING_SECONDS,
                minimum=1,
                maximum=60,
            ),
            shutdown_seconds=_env_int(
                "PLAY_LSP_SHUTDOWN_SECONDS",
                DEFAULT_SHUTDOWN_SECONDS,
                minimum=1,
                maximum=10,
            ),
            unsafe_local=unsafe,
            child_argv=child_argv,
            sandbox_script=sandbox_script,
            tile_uri=_tile_uri(),
            warm_pool_size=warm_pool_size,
            warm_max_age_seconds=_env_int(
                "PLAY_LSP_WARM_MAX_AGE_SECONDS",
                DEFAULT_WARM_MAX_AGE_SECONDS,
                minimum=1,
                maximum=HARD_WARM_MAX_AGE_SECONDS,
            ),
        )


@dataclass(frozen=True)
class Upgrade:
    key: str
    origin: str


def _header_tokens(values: list[str]) -> set[str]:
    return {
        token.strip().lower()
        for value in values
        for token in value.split(",")
        if token.strip()
    }


def _header_items(values: list[str]) -> list[str]:
    return [
        token.strip()
        for value in values
        for token in value.split(",")
        if token.strip()
    ]


def _one(headers: dict[str, list[str]], name: str) -> str:
    values = headers.get(name, [])
    if len(values) != 1:
        raise ValueError(f"expected one {name} header")
    return values[0]


def parse_upgrade(block: bytes, config: Config) -> Upgrade:
    """Parse one already-bounded HTTP/1.1 WebSocket upgrade."""

    try:
        text = block.decode("iso-8859-1")
    except UnicodeDecodeError as exc:  # latin-1 is total; kept as an invariant
        raise ValueError("header is not ISO-8859-1") from exc
    lines = text.split("\r\n")
    if len(lines) < 3 or lines[-2:] != ["", ""]:
        raise ValueError("incomplete HTTP header")
    request = lines[0].split(" ")
    if request != ["GET", "/lsp", "HTTP/1.1"]:
        raise ValueError("expected GET /lsp HTTP/1.1")

    headers: dict[str, list[str]] = {}
    for line in lines[1:-2]:
        if not line or line[0] in " \t" or ":" not in line:
            raise ValueError("malformed HTTP header line")
        name, value = line.split(":", 1)
        if not name or any(ch not in HTTP_TOKEN_CHARS for ch in name):
            raise ValueError("malformed HTTP header name")
        headers.setdefault(name.lower(), []).append(value.strip(" \t"))

    if not _one(headers, "host"):
        raise ValueError("missing Host")
    if _header_tokens(headers.get("upgrade", [])) != {"websocket"}:
        raise ValueError("missing WebSocket Upgrade")
    if "upgrade" not in _header_tokens(headers.get("connection", [])):
        raise ValueError("missing Connection: Upgrade")
    if _one(headers, "sec-websocket-version") != "13":
        raise ValueError("WebSocket version must be 13")
    origin = _one(headers, "origin")
    if origin not in config.origins:
        raise PermissionError("Origin is not allowed")
    # WebSocket subprotocol names are case-sensitive (unlike HTTP field names
    # and the Upgrade/Connection tokens checked above).
    if SUBPROTOCOL not in _header_items(headers.get("sec-websocket-protocol", [])):
        raise PermissionError(f"{SUBPROTOCOL} subprotocol is required")
    if "content-length" in headers or "transfer-encoding" in headers:
        raise ValueError("upgrade request must not carry a body")

    key = _one(headers, "sec-websocket-key")
    try:
        decoded = base64.b64decode(key, validate=True)
    except (binascii.Error, ValueError) as exc:
        raise ValueError("invalid Sec-WebSocket-Key") from exc
    if len(decoded) != 16:
        raise ValueError("Sec-WebSocket-Key must decode to 16 bytes")
    return Upgrade(key=key, origin=origin)


async def read_upgrade(reader: asyncio.StreamReader, config: Config) -> bytes:
    data = bytearray()
    while b"\r\n\r\n" not in data:
        if len(data) >= HARD_HEADER_BYTES:
            raise ValueError("HTTP header exceeds 8192 bytes")
        piece = await reader.read(min(1024, HARD_HEADER_BYTES - len(data)))
        if not piece:
            raise ValueError("EOF during HTTP header")
        data.extend(piece)
    end = data.index(b"\r\n\r\n") + 4
    if end != len(data):
        # A browser sends no bytes after the upgrade until it has received 101.
        # Refusing pipelined bytes keeps the protocol boundary unambiguous.
        raise ValueError("bytes followed the WebSocket upgrade")
    return bytes(data)


async def http_reply(
    writer: asyncio.StreamWriter,
    status: int,
    reason: str,
    body: str,
    *,
    retry_after: int | None = None,
) -> None:
    payload = body.encode("utf-8")
    lines = [
        f"HTTP/1.1 {status} {reason}\r\n",
        "Connection: close\r\n",
        "Content-Type: text/plain; charset=utf-8\r\n",
        f"Content-Length: {len(payload)}\r\n",
    ]
    if retry_after is not None:
        lines.append(f"Retry-After: {retry_after}\r\n")
    lines.append("\r\n")
    writer.write("".join(lines).encode("ascii") + payload)
    await asyncio.wait_for(writer.drain(), timeout=HARD_IO_SECONDS)


async def accept_upgrade(writer: asyncio.StreamWriter, upgrade: Upgrade) -> None:
    # RFC 6455 mandates SHA-1 here as a protocol checksum, not for security.
    digest = hashlib.sha1(
        (upgrade.key + WS_GUID).encode("ascii"), usedforsecurity=False
    ).digest()
    accept = base64.b64encode(digest).decode("ascii")
    writer.write(
        (
            "HTTP/1.1 101 Switching Protocols\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Accept: {accept}\r\n"
            f"Sec-WebSocket-Protocol: {SUBPROTOCOL}\r\n"
            "\r\n"
        ).encode("ascii")
    )
    await asyncio.wait_for(writer.drain(), timeout=HARD_IO_SECONDS)


def close_reason_for_log(reason: str) -> str:
    """A peer's close reason as one JSON string that cannot forge a log line.

    The reason is up to 123 bytes of client-chosen UTF-8.  Every character
    that is not printable (C0/C1 controls, line and paragraph separators,
    bidi and other format characters) becomes ``?``; the result is cut to a
    fixed length and JSON-quoted with ASCII escapes, so it can contain neither
    a newline nor an unquoted ``key=value`` field.
    """
    cleaned = "".join(ch if ch.isprintable() else "?" for ch in reason)
    return json.dumps(cleaned[:CLOSE_REASON_LOG_CHARS], ensure_ascii=True)


class WebSocket:
    def __init__(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        max_message: int,
    ) -> None:
        self.reader = reader
        self.writer = writer
        self.max_message = max_message
        self._write_lock = asyncio.Lock()
        self._closed = False
        self.last_pong = time.monotonic()
        # The (code, reason) of the peer's close frame once one has arrived;
        # 1005 stands for a close frame without a status (RFC 6455 §7.4.1).
        self.peer_close: tuple[int, str] | None = None

    async def _send_frame(self, opcode: int, payload: bytes = b"") -> None:
        if len(payload) < 126:
            header = bytes((0x80 | opcode, len(payload)))
        elif len(payload) <= 0xFFFF:
            header = bytes((0x80 | opcode, 126)) + struct.pack("!H", len(payload))
        else:
            header = bytes((0x80 | opcode, 127)) + struct.pack("!Q", len(payload))
        async with self._write_lock:
            if self._closed and opcode != 0x8:
                return
            self.writer.write(header + payload)
            await asyncio.wait_for(self.writer.drain(), timeout=HARD_IO_SECONDS)

    async def send_text(self, body: bytes) -> None:
        if len(body) > self.max_message:
            raise ChildProtocolError("child JSON exceeds gateway message cap")
        try:
            body.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise ChildProtocolError("child JSON is not UTF-8") from exc
        await self._send_frame(0x1, body)

    async def send_ping(self) -> None:
        await self._send_frame(0x9, b"dawn")

    async def close(self, code: int = 1000, reason: str = "") -> None:
        if self._closed:
            return
        self._closed = True
        safe = reason.encode("utf-8")[:123]
        # Never cut in the middle of a UTF-8 sequence.
        safe = safe.decode("utf-8", errors="ignore").encode("utf-8")
        try:
            await self._send_frame(0x8, struct.pack("!H", code) + safe)
        except (ConnectionError, BrokenPipeError, asyncio.TimeoutError):
            pass

    async def _read_frame(self) -> tuple[bool, int, bytes]:
        first = await self.reader.readexactly(2)
        b0, b1 = first
        fin = bool(b0 & 0x80)
        if b0 & 0x70:
            raise GatewayError(1002, "WebSocket extensions are disabled")
        opcode = b0 & 0x0F
        if not b1 & 0x80:
            raise GatewayError(1002, "client frames must be masked")
        length = b1 & 0x7F
        if length == 126:
            length = struct.unpack("!H", await self.reader.readexactly(2))[0]
            if length < 126:
                raise GatewayError(1002, "non-minimal WebSocket length")
        elif length == 127:
            raw = await self.reader.readexactly(8)
            if raw[0] & 0x80:
                raise GatewayError(1002, "invalid WebSocket length")
            length = struct.unpack("!Q", raw)[0]
            if length < 65_536:
                raise GatewayError(1002, "non-minimal WebSocket length")
        control = opcode >= 0x8
        if control and (not fin or length > 125):
            raise GatewayError(1002, "invalid WebSocket control frame")
        if length > self.max_message:
            raise GatewayError(1009, "WebSocket message is too large")
        mask = await self.reader.readexactly(4)
        payload = bytearray(await self.reader.readexactly(length))
        for index in range(length):
            payload[index] ^= mask[index & 3]
        return fin, opcode, bytes(payload)

    async def recv_text(self) -> bytes | None:
        opcode0: int | None = None
        parts: list[bytes] = []
        size = 0
        frames = 0
        control_frames = 0
        while True:
            fin, opcode, payload = await self._read_frame()
            frames += 1
            if frames > HARD_FRAMES_PER_MESSAGE:
                raise GatewayError(1008, "too many WebSocket frames")
            if opcode == 0x8:
                if len(payload) == 1:
                    raise GatewayError(1002, "invalid close payload")
                code = 1000
                reason = ""
                received = 1005
                if payload:
                    code = struct.unpack("!H", payload[:2])[0]
                    if (
                        code < 1000
                        or code > 4999
                        or code in {1004, 1005, 1006, 1015}
                        or 1016 <= code <= 2999
                    ):
                        raise GatewayError(1002, "invalid close code")
                    try:
                        reason = payload[2:].decode("utf-8")
                    except UnicodeDecodeError as exc:
                        raise GatewayError(1007, "close reason is not UTF-8") from exc
                    received = code
                self.peer_close = (received, reason)
                await self.close(code, reason)
                return None
            if opcode == 0x9:
                control_frames += 1
                if control_frames > HARD_CONTROL_FRAMES_PER_MESSAGE:
                    raise GatewayError(1008, "too many WebSocket control frames")
                await self._send_frame(0xA, payload)
                continue
            if opcode == 0xA:
                control_frames += 1
                if control_frames > HARD_CONTROL_FRAMES_PER_MESSAGE:
                    raise GatewayError(1008, "too many WebSocket control frames")
                self.last_pong = time.monotonic()
                continue
            if opcode == 0x2:
                raise GatewayError(1003, "binary messages are not supported")
            if opcode == 0x1:
                if opcode0 is not None:
                    raise GatewayError(1002, "new data frame inside fragmented message")
                opcode0 = opcode
            elif opcode == 0x0:
                if opcode0 is None:
                    raise GatewayError(1002, "continuation without a data frame")
            else:
                raise GatewayError(1002, "unsupported WebSocket opcode")
            size += len(payload)
            if size > self.max_message:
                raise GatewayError(1009, "WebSocket message is too large")
            parts.append(payload)
            if fin:
                body = b"".join(parts)
                try:
                    body.decode("utf-8")
                except UnicodeDecodeError as exc:
                    raise GatewayError(1007, "text message is not UTF-8") from exc
                return body


def _no_duplicate_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for key, value in pairs:
        if key in out:
            raise ValueError(f"duplicate JSON field: {key}")
        out[key] = value
    return out


def _reject_json_constant(value: str) -> NoReturn:
    raise ValueError(f"non-JSON numeric constant: {value}")


def _validate_json_value(value: Any) -> None:
    """Reject non-finite numbers and unpaired UTF-16 surrogates."""

    if isinstance(value, str):
        value.encode("utf-8")
    elif isinstance(value, float):
        if not math.isfinite(value):
            raise ValueError("non-finite JSON number")
    elif isinstance(value, list):
        for item in value:
            _validate_json_value(item)
    elif isinstance(value, dict):
        for key, item in value.items():
            key.encode("utf-8")
            _validate_json_value(item)


def parse_json(body: bytes, *, client: bool) -> dict[str, Any]:
    try:
        value = json.loads(
            body,
            object_pairs_hook=_no_duplicate_object,
            parse_constant=_reject_json_constant,
        )
        _validate_json_value(value)
    except (
        UnicodeDecodeError,
        UnicodeEncodeError,
        json.JSONDecodeError,
        RecursionError,
        ValueError,
    ) as exc:
        if client:
            raise GatewayError(1007, "message is not strict JSON") from exc
        raise ChildProtocolError("child emitted invalid JSON") from exc
    if not isinstance(value, dict) or value.get("jsonrpc") != "2.0":
        if client:
            raise GatewayError(1008, "expected a JSON-RPC 2.0 object")
        raise ChildProtocolError("child emitted a non-JSON-RPC object")
    return value


def valid_id(value: Any) -> bool:
    return (
        isinstance(value, int)
        and not isinstance(value, bool)
        and abs(value) <= MAX_JSONRPC_INTEGER
    ) or (
        isinstance(value, str) and not value.startswith("gateway:") and len(value) <= 128
    )


def require_params(message: dict[str, Any]) -> dict[str, Any]:
    params = message.get("params")
    if not isinstance(params, dict):
        raise GatewayError(1008, "method params must be an object")
    return params


def require_document(params: dict[str, Any]) -> dict[str, Any]:
    document = params.get("textDocument")
    if not isinstance(document, dict) or document.get("uri") != DOCUMENT_URI:
        raise GatewayError(1008, "only the Playground document URI is allowed")
    return document


def require_position(params: dict[str, Any]) -> dict[str, int]:
    return position_value(params.get("position"))


def require_range(params: dict[str, Any]) -> dict[str, dict[str, int]]:
    """An inlay request's range: two positions, rebuilt so nothing else crosses."""
    value = params.get("range")
    if not isinstance(value, dict):
        raise GatewayError(1008, "range must be an object")
    return {"start": position_value(value.get("start")), "end": position_value(value.get("end"))}


def semantic_legend_value(provider: Any) -> dict[str, list[str]] | None:
    """The child's semantic tokens legend, or None when it offers none.

    The legend crosses as the child sent it, in its order: the browser decodes
    a token's type by looking its index up here, so a legend the gateway wrote
    itself would mis-colour every token the day the server's order moved
    (docs/lsp-references-design.md §T2). A child that offers no legend, or one
    that is not a short list of short names, gets no semantic tokens surface
    at all; the Playground then keeps its grammar colours.
    """
    if not isinstance(provider, dict):
        return None
    legend = provider.get("legend")
    if not isinstance(legend, dict):
        return None
    if provider.get("range") is not True:
        return None
    types = legend.get("tokenTypes")
    modifiers = legend.get("tokenModifiers")

    def names(value: Any, limit: int) -> list[str] | None:
        if not isinstance(value, list) or len(value) > limit:
            return None
        for name in value:
            if (
                not isinstance(name, str)
                or not 0 < len(name) <= MAX_LEGEND_NAME
                or not name.isascii()
                or not name.isalpha()
            ):
                return None
        return list(value)

    safe_types = names(types, MAX_LEGEND_TYPES)
    safe_modifiers = names(modifiers, MAX_LEGEND_MODIFIERS)
    if not safe_types or safe_modifiers is None:
        return None
    return {"tokenTypes": safe_types, "tokenModifiers": safe_modifiers}


def semantic_tokens_value(result: Any) -> Any:
    """A semantic tokens reply as the browser may read it: the `data` array
    of non-negative integers and nothing else (no `resultId`: there is no
    delta to ask for with it)."""
    if result is None:
        return None
    if not isinstance(result, dict):
        raise ChildProtocolError("semantic tokens result is not an object")
    data = result.get("data")
    if not isinstance(data, list) or len(data) % 5 != 0:
        raise ChildProtocolError("semantic tokens data is not a list of 5-tuples")
    for value in data:
        if (
            not isinstance(value, int)
            or isinstance(value, bool)
            or value < 0
            or value > 2_147_483_647
        ):
            raise ChildProtocolError("semantic tokens data holds a non-integer")
    return {"data": data}


def utf16_length(text: str) -> int:
    return len(text.encode("utf-16-le")) // 2


def utf16_index(line: str, character: int) -> int:
    """The str index of a UTF-16 column within one line, clamped to its end."""
    units = 0
    for index, char in enumerate(line):
        if units >= character:
            return index
        units += 2 if ord(char) > 0xFFFF else 1
    return len(line)


def semantic_range_budget(message_bytes: int) -> int:
    """How many UTF-8 bytes of source one range request may cover.

    Every token is a name that starts inside the range and is followed by at
    least one other byte before the next name starts, so a span of n bytes
    holds at most n // 2 + 1 tokens, each five integers. Kept a kilobyte short
    of the message cap for the envelope (a request id may be 128 characters).
    """
    return max(0, (message_bytes - 1024) // (5 * SEMANTIC_INT_BYTES) * 2 - 2)


def clamp_range(
    text: str, wanted: dict[str, dict[str, int]], budget: int
) -> dict[str, dict[str, int]]:
    """The requested range, cut short where it would cover more than `budget`
    UTF-8 bytes of `text`.

    The reply to a range request only grows with the source it covers, and a
    reply over the message cap is a child protocol error that ends the
    session. Cutting the range keeps the reply under the cap, and the cut
    lands at the end of a viewport-sized prefix, which is what the browser
    asked for. Lines are split on LF, as the browser and the server do.
    """
    lines = text.split("\n")
    start = wanted["start"]
    end = wanted["end"]
    if (end["line"], end["character"]) <= (start["line"], start["character"]):
        return {"start": dict(start), "end": dict(start)}
    if start["line"] >= len(lines):
        return {"start": dict(start), "end": dict(end)}
    first = lines[start["line"]]
    begin = utf16_index(first, start["character"])
    used = 0
    line = start["line"]
    column = begin
    end_line = min(end["line"], len(lines) - 1)
    while True:
        current = lines[line]
        stop = utf16_index(current, end["character"]) if line == end_line else len(current)
        while column < stop:
            size = len(current[column].encode("utf-8"))
            if used + size > budget:
                return {
                    "start": dict(start),
                    "end": {"line": line, "character": utf16_length(current[:column])},
                }
            used += size
            column += 1
        if line >= end_line:
            return {"start": dict(start), "end": dict(end)}
        used += 1
        if used > budget:
            return {
                "start": dict(start),
                "end": {"line": line, "character": utf16_length(current)},
            }
        line += 1
        column = 0


# What a completion item may carry back to `completionItem/resolve`: a label
# and kind no longer than the server ever sends, and the `data` the server put
# on it (docs/lsp-hover-design.md §D7), which names the Playground document and
# at most a module path. A module path is segments of word characters joined
# by `/`, so nothing that reads as a file path or a URI fits in it.
MAX_COMPLETION_LABEL = 256
MAX_MODULE_PATH = 256
MODULE_PATH_CHARS = frozenset(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_/"
)


def completion_item_value(params: dict[str, Any]) -> dict[str, Any]:
    """A resolve request's item, rebuilt so only label, kind and data cross.

    The browser sends the item back whole, and everything it holds besides
    those three (detail, sortText, anything a client adds) is either what the
    server sent or what the server does not read; neither needs to reach it.
    """
    label = params.get("label")
    if not isinstance(label, str) or not label or len(label) > MAX_COMPLETION_LABEL:
        raise GatewayError(1008, "completion item label must be a short string")
    item: dict[str, Any] = {"label": label}
    kind = params.get("kind")
    if kind is not None:
        if not isinstance(kind, int) or isinstance(kind, bool) or not 1 <= kind <= 25:
            raise GatewayError(1008, "completion item kind must be an LSP kind")
        item["kind"] = kind
    data = params.get("data")
    if data is None:
        return item
    if not isinstance(data, dict) or data.get("uri") != DOCUMENT_URI:
        raise GatewayError(1008, "completion item data must name the Playground document")
    safe: dict[str, Any] = {"uri": DOCUMENT_URI}
    module = data.get("module")
    if module is not None:
        if (
            not isinstance(module, str)
            or not module
            or len(module) > MAX_MODULE_PATH
            or not set(module) <= MODULE_PATH_CHARS
            or "" in module.split("/")
        ):
            raise GatewayError(1008, "completion item module must be a module path")
        safe["module"] = module
    item["data"] = safe
    return item


def resolved_item_value(result: Any) -> Any:
    """The resolved item, as the browser may read it: the item it sent and a
    Markdown or plain-text `documentation`. Anything else the server added
    (an edit, a command) is not part of the Playground's surface."""
    if result is None:
        return None
    if not isinstance(result, dict) or not isinstance(result.get("label"), str):
        raise ChildProtocolError("completion resolve result is not an item")
    safe = {key: result[key] for key in ("label", "kind", "detail", "data") if key in result}
    documentation = result.get("documentation")
    if isinstance(documentation, dict):
        if documentation.get("kind") in {"markdown", "plaintext"} and isinstance(
            documentation.get("value"), str
        ):
            safe["documentation"] = {
                "kind": documentation["kind"],
                "value": documentation["value"],
            }
    elif isinstance(documentation, str):
        safe["documentation"] = documentation
    return safe


MAX_REFERENCES = 1_000


def references_value(result: Any) -> Any:
    """A references reply as the browser may read it (docs/play-lsp-client-design.md,
    cut 4): the locations inside the Playground buffer, rebuilt to a URI and a
    range, at most MAX_REFERENCES of them. A location in any other document is
    dropped, as for definition, and extra fields never cross."""
    if result is None:
        return None
    if not isinstance(result, list):
        raise ChildProtocolError("references result is not a list")
    safe = []
    for location in result:
        if not isinstance(location, dict) or location.get("uri") != DOCUMENT_URI:
            continue
        span = location.get("range")
        if not isinstance(span, dict):
            raise ChildProtocolError("references location has no range")
        try:
            rebuilt = {"start": position_value(span.get("start")), "end": position_value(span.get("end"))}
        except GatewayError as exc:
            raise ChildProtocolError("references range is malformed") from exc
        safe.append({"uri": DOCUMENT_URI, "range": rebuilt})
        if len(safe) == MAX_REFERENCES:
            break
    return safe


MAX_RENAME_EDITS = 1_000
MAX_RENAME_NAME = 256
MAX_RENAME_TEXT = 256


def rename_edit_value(edit: Any) -> dict[str, Any]:
    if not isinstance(edit, dict):
        raise ChildProtocolError("rename edit is not an object")
    span = edit.get("range")
    text = edit.get("newText")
    if not isinstance(span, dict) or not isinstance(text, str):
        raise ChildProtocolError("rename edit has no range or text")
    if len(text) > MAX_RENAME_TEXT:
        raise ChildProtocolError("rename edit text is too long")
    try:
        rebuilt = {"start": position_value(span.get("start")), "end": position_value(span.get("end"))}
    except GatewayError as exc:
        raise ChildProtocolError("rename range is malformed") from exc
    return {"range": rebuilt, "newText": text}


def rename_value(result: Any, request_id: Any) -> dict[str, Any]:
    """A rename reply as the browser may read it (docs/play-lsp-client-design.md,
    cut 5): a WorkspaceEdit in either shape (`changes` or `documentChanges`)
    reduced to the edits of the Playground buffer, rebuilt as a range and a
    text under `changes`. Edits for any other document and file operations are
    dropped. A rename with more than MAX_RENAME_EDITS edits is answered with an
    error rather than cut: half a rename would break the program."""
    if result is None:
        return {"jsonrpc": "2.0", "id": request_id, "result": None}
    if not isinstance(result, dict):
        raise ChildProtocolError("rename result is not an object")
    raw: list[Any] = []
    document_changes = result.get("documentChanges")
    changes = result.get("changes")
    if isinstance(document_changes, list):
        for entry in document_changes:
            if not isinstance(entry, dict):
                raise ChildProtocolError("rename document change is not an object")
            document = entry.get("textDocument")
            if not isinstance(document, dict) or document.get("uri") != DOCUMENT_URI:
                continue
            edits = entry.get("edits")
            if not isinstance(edits, list):
                raise ChildProtocolError("rename edits are not a list")
            raw.extend(edits)
    elif isinstance(changes, dict):
        edits = changes.get(DOCUMENT_URI)
        if edits is not None:
            if not isinstance(edits, list):
                raise ChildProtocolError("rename edits are not a list")
            raw.extend(edits)
    elif document_changes is not None or changes is not None:
        raise ChildProtocolError("rename result has no edits")
    if len(raw) > MAX_RENAME_EDITS:
        return {
            "jsonrpc": "2.0",
            "id": request_id,
            "error": {"code": -32803, "message": "rename would make too many edits for the Playground"},
        }
    return {
        "jsonrpc": "2.0",
        "id": request_id,
        "result": {"changes": {DOCUMENT_URI: [rename_edit_value(edit) for edit in raw]}},
    }


MAX_SIGNATURES = 4
MAX_SIGNATURE_LABEL = 2_048
MAX_SIGNATURE_PARAMETERS = 64
MAX_SIGNATURE_DOC = 16_384


def signature_int(value: Any) -> bool:
    return (
        isinstance(value, int)
        and not isinstance(value, bool)
        and 0 <= value <= 2_147_483_647
    )


def signature_help_value(result: Any) -> Any:
    """A signature help reply as the browser may read it (docs/play-lsp-client-design.md,
    cut 3): at most a few signatures, each a bounded `label`, parameter labels
    given as [start, end) offsets inside it, and a markdown or plain-text
    `documentation`. Everything else the server adds is not part of the
    Playground's surface. A signature over a bound is left out rather than
    ending the session; a reply with none left is null."""
    if result is None:
        return None
    if not isinstance(result, dict) or not isinstance(result.get("signatures"), list):
        raise ChildProtocolError("signature help result is not an object with signatures")
    signatures = []
    for entry in result["signatures"][:MAX_SIGNATURES]:
        if not isinstance(entry, dict) or not isinstance(entry.get("label"), str):
            raise ChildProtocolError("signature help signature is malformed")
        label = entry["label"]
        if not label or len(label) > MAX_SIGNATURE_LABEL:
            continue
        units = utf16_length(label)
        parameters = []
        raw = entry.get("parameters", [])
        if not isinstance(raw, list):
            raise ChildProtocolError("signature help parameters is not a list")
        for parameter in raw[:MAX_SIGNATURE_PARAMETERS]:
            span = parameter.get("label") if isinstance(parameter, dict) else None
            if (
                not isinstance(span, list)
                or len(span) != 2
                or not all(signature_int(n) for n in span)
                or span[0] > span[1]
                or span[1] > units
            ):
                raise ChildProtocolError("signature help parameter label is not an offset pair")
            parameters.append({"label": [span[0], span[1]]})
        safe: dict[str, Any] = {"label": label, "parameters": parameters}
        documentation = entry.get("documentation")
        if isinstance(documentation, dict):
            if (
                documentation.get("kind") in {"markdown", "plaintext"}
                and isinstance(documentation.get("value"), str)
                and len(documentation["value"]) <= MAX_SIGNATURE_DOC
            ):
                safe["documentation"] = {
                    "kind": documentation["kind"],
                    "value": documentation["value"],
                }
        elif isinstance(documentation, str) and len(documentation) <= MAX_SIGNATURE_DOC:
            safe["documentation"] = documentation
        signatures.append(safe)
    if not signatures:
        return None
    out: dict[str, Any] = {"signatures": signatures}
    for key in ("activeSignature", "activeParameter"):
        value = result.get(key)
        if value is not None:
            if not signature_int(value):
                raise ChildProtocolError(f"signature help {key} is not a non-negative integer")
            out[key] = value
    return out


def position_value(position: Any) -> dict[str, int]:
    if not isinstance(position, dict):
        raise GatewayError(1008, "position must be an object")
    line = position.get("line")
    character = position.get("character")
    if (
        not isinstance(line, int)
        or isinstance(line, bool)
        or line < 0
        or not isinstance(character, int)
        or isinstance(character, bool)
        or character < 0
        or line > 2_147_483_647
        or character > 2_147_483_647
    ):
        raise GatewayError(1008, "position must contain non-negative integers")
    return {"line": line, "character": character}


def compact_json(message: dict[str, Any]) -> bytes:
    return json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


# What the browser may call; anything else is a method the gateway does not
# offer. `textDocument/semanticTokens/range` is offered only once the child
# has handed over a legend, so it is added per session (offered_methods).
CLIENT_METHODS = frozenset({
    "initialize",
    "initialized",
    "textDocument/didOpen",
    "textDocument/didChange",
    "textDocument/completion",
    "textDocument/hover",
    "textDocument/definition",
    "textDocument/signatureHelp",
    "textDocument/references",
    "textDocument/rename",
    "textDocument/inlayHint",
    "completionItem/resolve",
})
# JSON-RPC 2.0 §5.1. The message is the specification's own wording and
# never names the method: what the client sent is not echoed back.
METHOD_NOT_FOUND = {"code": -32601, "message": "Method not found"}


@dataclass(frozen=True)
class ClientReply:
    """A message the gateway answers itself; it never reaches the child."""

    body: bytes


class ClientProtocol:
    """Validate and narrow one browser's LSP view to one scratch buffer."""

    def __init__(
        self,
        source_bytes: int,
        message_bytes: int = HARD_MESSAGE_BYTES,
        tile_uri: str = "",
    ) -> None:
        self.source_bytes = source_bytes
        # which document the child holds: the browser's untitled buffer, or the
        # tileir project's main file (see TILE_MARKER)
        self.tile_uri = tile_uri
        self.in_project = False
        self.sync: str | None = None
        self.range_budget = semantic_range_budget(message_bytes)
        self.text = ""
        self.semantic_legend: dict[str, list[str]] | None = None
        self.state = "new"
        self.initialize_id: int | str | None = None
        self.version = -1
        self.pending: dict[int | str, str] = {}

    def _request_id(self, message: dict[str, Any]) -> int | str:
        value = message.get("id")
        if not valid_id(value):
            raise GatewayError(1008, "request id must be a bounded string or integer")
        if value in self.pending or value == self.initialize_id:
            raise GatewayError(1008, "request id is already pending")
        return value

    def offered_methods(self) -> frozenset[str]:
        if self.semantic_legend is None:
            return CLIENT_METHODS
        return CLIENT_METHODS | {"textDocument/semanticTokens/range"}

    def _not_offered(self, message: dict[str, Any]) -> ClientReply | None:
        """A method outside the allowlist, answered the way the LSP
        specification asks (3.17, "$ Notifications and Requests"): a
        notification is dropped, `$/` ones included, and a request gets
        MethodNotFound under its own id (JSON-RPC 2.0 §5.1). Neither reaches
        the child, moves the lifecycle or ends the session. Generic LSP
        clients send `$/cancelRequest` whenever a request goes stale, so a
        close here would end every such session within seconds. The id is
        still checked: an answer must go to an id the client can match, and
        not to one a forwarded request is waiting on."""
        if "id" not in message:
            return None
        request_id = self._request_id(message)
        return ClientReply(
            compact_json(
                {"jsonrpc": "2.0", "id": request_id, "error": METHOD_NOT_FOUND}
            )
        )

    def _source(self, value: Any) -> str:
        if not isinstance(value, str):
            raise GatewayError(1008, "document text must be a string")
        if len(value.encode("utf-8")) > self.source_bytes:
            raise GatewayError(1009, "Dawn source is too large")
        return value

    def child_uri(self) -> str:
        return self.tile_uri if self.in_project else DOCUMENT_URI

    def _project_wanted(self) -> bool:
        return bool(self.tile_uri) and wants_tileir(self.text)

    def _retarget(self, value: Any, source: str, target: str) -> Any:
        """`value` with every `uri` field that is `source` made `target`, and
        the same for the keys of a rename's `changes`. Only those fields: the
        buffer's text may contain any string at all."""
        if isinstance(value, list):
            return [self._retarget(item, source, target) for item in value]
        if not isinstance(value, dict):
            return value
        out: dict[str, Any] = {}
        for key, item in value.items():
            if key == "changes" and isinstance(item, dict):
                out[key] = {
                    (target if k == source else k): self._retarget(v, source, target)
                    for k, v in item.items()
                }
            elif key == "uri" and item == source:
                out[key] = target
            else:
                out[key] = self._retarget(item, source, target)
        return out

    def from_client(self, body: bytes) -> bytes | list[bytes] | ClientReply | None:
        """What the child is sent (one message, or the close and open of a
        buffer that changed kind), a ClientReply the gateway answers itself,
        or None for a notification it drops."""
        out = self._from_client(body)
        sync, self.sync = self.sync, None
        if not isinstance(out, bytes):
            return out
        wanted = self._project_wanted()
        if sync == "open":
            self.in_project = wanted
        elif sync == "change" and wanted != self.in_project:
            old = self.child_uri()
            self.in_project = wanted
            return [
                compact_json({
                    "jsonrpc": "2.0",
                    "method": "textDocument/didClose",
                    "params": {"textDocument": {"uri": old}},
                }),
                compact_json({
                    "jsonrpc": "2.0",
                    "method": "textDocument/didOpen",
                    "params": {
                        "textDocument": {
                            "uri": self.child_uri(),
                            "languageId": "dawn",
                            "version": self.version,
                            "text": self.text,
                        }
                    },
                }),
            ]
        if not self.in_project:
            return out
        return compact_json(self._retarget(json.loads(out), DOCUMENT_URI, self.tile_uri))

    def _from_client(self, body: bytes) -> bytes | ClientReply | None:
        message = parse_json(body, client=True)
        method = message.get("method")
        if not isinstance(method, str):
            raise GatewayError(1008, "client messages must name a method")
        if method not in self.offered_methods():
            return self._not_offered(message)

        if method == "initialize":
            if self.state != "new":
                raise GatewayError(1008, "initialize is only allowed once")
            request_id = self._request_id(message)
            self.initialize_id = request_id
            self.state = "initialize-sent"
            return compact_json(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "method": "initialize",
                    "params": {
                        "processId": None,
                        "rootUri": None,
                        # The browser applies a completion list's
                        # itemDefaults.data, so the server names the document
                        # once per list instead of once per item (§D7.2).
                        "capabilities": {
                            "general": {"positionEncodings": ["utf-16"]},
                            "textDocument": {
                                "completion": {"completionList": {"itemDefaults": ["data"]}}
                            },
                        },
                        "clientInfo": {"name": "dawn-playground", "version": "1"},
                    },
                }
            )

        if method == "initialized":
            if self.state != "initialize-done" or "id" in message:
                raise GatewayError(1008, "initialized is out of order")
            self.state = "initialized"
            return compact_json({"jsonrpc": "2.0", "method": "initialized", "params": {}})

        if method == "textDocument/didOpen":
            if self.state != "initialized" or "id" in message:
                raise GatewayError(1008, "didOpen is out of order")
            params = require_params(message)
            document = require_document(params)
            version = document.get("version")
            if not isinstance(version, int) or isinstance(version, bool) or version < 0:
                raise GatewayError(1008, "didOpen version must be a non-negative integer")
            if version > 2_147_483_647:
                raise GatewayError(1008, "didOpen version is too large")
            text = self._source(document.get("text"))
            self.version = version
            self.text = text
            self.state = "open"
            self.sync = "open"
            return compact_json(
                {
                    "jsonrpc": "2.0",
                    "method": method,
                    "params": {
                        "textDocument": {
                            "uri": DOCUMENT_URI,
                            "languageId": "dawn",
                            "version": version,
                            "text": text,
                        }
                    },
                }
            )

        if self.state != "open":
            raise GatewayError(1008, "document is not open")

        if method == "textDocument/didChange":
            if "id" in message:
                raise GatewayError(1008, "didChange must be a notification")
            params = require_params(message)
            document = require_document(params)
            version = document.get("version")
            if (
                not isinstance(version, int)
                or isinstance(version, bool)
                or version <= self.version
                or version > 2_147_483_647
            ):
                raise GatewayError(1008, "didChange version must increase")
            changes = params.get("contentChanges")
            if (
                not isinstance(changes, list)
                or len(changes) != 1
                or not isinstance(changes[0], dict)
            ):
                raise GatewayError(1008, "didChange must contain one Full sync")
            if set(changes[0]) != {"text"}:
                raise GatewayError(1008, "incremental didChange is not allowed")
            text = self._source(changes[0].get("text"))
            self.version = version
            self.text = text
            self.sync = "change"
            return compact_json(
                {
                    "jsonrpc": "2.0",
                    "method": method,
                    "params": {
                        "textDocument": {"uri": DOCUMENT_URI, "version": version},
                        "contentChanges": [{"text": text}],
                    },
                }
            )

        if method in {
            "textDocument/completion",
            "textDocument/hover",
            "textDocument/definition",
            "textDocument/signatureHelp",
        }:
            if len(self.pending) >= HARD_PENDING_REQUESTS:
                raise GatewayError(1008, "too many pending LSP requests")
            request_id = self._request_id(message)
            params = require_params(message)
            require_document(params)
            position = require_position(params)
            self.pending[request_id] = method
            return compact_json(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "method": method,
                    "params": {
                        "textDocument": {"uri": DOCUMENT_URI},
                        "position": position,
                    },
                }
            )

        # References add the one flag the server reads (docs/play-lsp-client-design.md,
        # cut 4); a missing `context` means no declaration, as the server reads it.
        if method == "textDocument/references":
            if len(self.pending) >= HARD_PENDING_REQUESTS:
                raise GatewayError(1008, "too many pending LSP requests")
            request_id = self._request_id(message)
            params = require_params(message)
            require_document(params)
            position = require_position(params)
            context = params.get("context")
            include = context.get("includeDeclaration", False) if isinstance(context, dict) else False
            if not isinstance(include, bool):
                raise GatewayError(1008, "includeDeclaration must be a boolean")
            self.pending[request_id] = method
            return compact_json(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "method": method,
                    "params": {
                        "textDocument": {"uri": DOCUMENT_URI},
                        "position": position,
                        "context": {"includeDeclaration": include},
                    },
                }
            )

        # Rename adds the new name (docs/play-lsp-client-design.md, cut 5).
        # prepareRename is not offered: the editor takes the word under the cursor.
        if method == "textDocument/rename":
            if len(self.pending) >= HARD_PENDING_REQUESTS:
                raise GatewayError(1008, "too many pending LSP requests")
            request_id = self._request_id(message)
            params = require_params(message)
            require_document(params)
            position = require_position(params)
            new_name = params.get("newName")
            if not isinstance(new_name, str) or not 0 < len(new_name) <= MAX_RENAME_NAME:
                raise GatewayError(1008, "newName must be a short non-empty string")
            self.pending[request_id] = method
            return compact_json(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "method": method,
                    "params": {
                        "textDocument": {"uri": DOCUMENT_URI},
                        "position": position,
                        "newName": new_name,
                    },
                }
            )

        # Inlay hints name a range rather than a position; the editor asks for
        # what is on screen after a scroll or an edit settles
        # (docs/lsp-hover-design.md §A4).
        if method == "textDocument/inlayHint":
            if len(self.pending) >= HARD_PENDING_REQUESTS:
                raise GatewayError(1008, "too many pending LSP requests")
            request_id = self._request_id(message)
            params = require_params(message)
            require_document(params)
            hint_range = require_range(params)
            self.pending[request_id] = method
            return compact_json(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "method": method,
                    "params": {
                        "textDocument": {"uri": DOCUMENT_URI},
                        "range": hint_range,
                    },
                }
            )

        # Semantic tokens for what is on screen (docs/lsp-references-design.md
        # §T2). Only `range`: `full` is not offered, because its reply grows
        # with the whole buffer, and the range is cut to what keeps the reply
        # under the message cap. Offered only when the child handed over a
        # legend (offered_methods); otherwise it is answered -32601 above.
        if method == "textDocument/semanticTokens/range":
            if len(self.pending) >= HARD_PENDING_REQUESTS:
                raise GatewayError(1008, "too many pending LSP requests")
            request_id = self._request_id(message)
            params = require_params(message)
            require_document(params)
            token_range = clamp_range(self.text, require_range(params), self.range_budget)
            self.pending[request_id] = method
            return compact_json(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "method": method,
                    "params": {
                        "textDocument": {"uri": DOCUMENT_URI},
                        "range": token_range,
                    },
                }
            )

        # A completion item's doc is fetched when the list shows that item
        # (docs/lsp-hover-design.md §D7). The request is about an item, not a
        # position, so it carries no document but the one in its data.
        if method == "completionItem/resolve":
            if len(self.pending) >= HARD_PENDING_REQUESTS:
                raise GatewayError(1008, "too many pending LSP requests")
            request_id = self._request_id(message)
            item = completion_item_value(require_params(message))
            self.pending[request_id] = method
            return compact_json(
                {"jsonrpc": "2.0", "id": request_id, "method": method, "params": item}
            )

        # Every offered method returned above; reaching here means
        # CLIENT_METHODS grew without a branch, which must not forward.
        raise GatewayError(1008, "method is not allowed")

    def from_child(self, body: bytes) -> bytes | None:
        message = parse_json(body, client=False)
        if "method" in message and self.tile_uri:
            # The other document of the two the child may hold: one the buffer
            # has just stopped being. Whatever it still publishes is late, not
            # an escape, and the browser never knew that URI.
            stale = DOCUMENT_URI if self.in_project else self.tile_uri
            params = message.get("params")
            if (
                message.get("method") == "textDocument/publishDiagnostics"
                and isinstance(params, dict)
                and params.get("uri") == stale
            ):
                return None
        if self.in_project:
            message = self._retarget(message, self.tile_uri, DOCUMENT_URI)
            params = message.get("params")
            if (
                message.get("method") == "textDocument/publishDiagnostics"
                and isinstance(params, dict)
                and params.get("uri") != DOCUMENT_URI
            ):
                # a project is a workspace: it may publish for the files of
                # its packages too, which the browser has no buffer for
                return None
        if "method" in message:
            if message.get("method") != "textDocument/publishDiagnostics":
                raise ChildProtocolError("child emitted an unexpected notification/request")
            params = message.get("params")
            if (
                self.state != "open"
                or not isinstance(params, dict)
                or params.get("uri") != DOCUMENT_URI
                or not isinstance(params.get("diagnostics"), list)
            ):
                raise ChildProtocolError("child diagnostics escaped the Playground URI")
            # Workspace-related information can contain locations in other
            # files.  A Playground session exposes one buffer only, so remove
            # those optional cross-file links before returning diagnostics.
            diagnostics = []
            for diagnostic in params["diagnostics"]:
                if not isinstance(diagnostic, dict):
                    raise ChildProtocolError("child emitted a malformed diagnostic")
                diagnostics.append({
                    key: value
                    for key, value in diagnostic.items()
                    if key not in {"relatedInformation", "data"}
                })
            safe_params: dict[str, Any] = {
                "uri": DOCUMENT_URI,
                "diagnostics": diagnostics,
            }
            if "version" in params:
                version = params["version"]
                if (
                    not isinstance(version, int)
                    or isinstance(version, bool)
                    or version < -2_147_483_648
                    or version > 2_147_483_647
                ):
                    raise ChildProtocolError(
                        "child emitted an invalid diagnostics version"
                    )
                safe_params["version"] = version
            return compact_json(
                {
                    "jsonrpc": "2.0",
                    "method": "textDocument/publishDiagnostics",
                    "params": safe_params,
                }
            )

        response_id = message.get("id")
        if response_id == self.initialize_id and self.state == "initialize-sent":
            self.initialize_id = None
            if "error" in message:
                self.state = "initialize-failed"
                return compact_json(
                    {
                        "jsonrpc": "2.0",
                        "id": response_id,
                        "error": {
                            "code": -32002,
                            "message": "language service initialization failed",
                        },
                    }
                )
            result = message.get("result")
            if (
                not isinstance(result, dict)
                or not isinstance(result.get("capabilities"), dict)
            ):
                raise ChildProtocolError("child emitted a malformed initialize result")
            self.state = "initialize-done"
            # Advertise the gateway's deliberately narrower surface, not every
            # feature the native server happens to implement.
            capabilities: dict[str, Any] = {
                "positionEncoding": "utf-16",
                "textDocumentSync": 1,
                "completionProvider": {
                    "resolveProvider": True,
                    "triggerCharacters": ["!"],
                },
                "hoverProvider": True,
                "definitionProvider": True,
                "signatureHelpProvider": {"triggerCharacters": ["(", ","]},
                "referencesProvider": True,
                "renameProvider": True,
                "inlayHintProvider": True,
            }
            self.semantic_legend = semantic_legend_value(
                result["capabilities"].get("semanticTokensProvider")
            )
            if self.semantic_legend is not None:
                capabilities["semanticTokensProvider"] = {
                    "legend": self.semantic_legend,
                    "range": True,
                    "full": False,
                }
            return compact_json(
                {
                    "jsonrpc": "2.0",
                    "id": response_id,
                    "result": {"capabilities": capabilities},
                }
            )
        if response_id not in self.pending:
            raise ChildProtocolError("child answered an unknown request id")
        method = self.pending.pop(response_id)
        if method == "textDocument/definition" and "result" in message:
            result = message["result"]
            if not isinstance(result, list):
                raise ChildProtocolError("definition result is not a list")
            safe = []
            for location in result:
                if isinstance(location, dict) and location.get("uri") == DOCUMENT_URI:
                    safe.append(location)
            message = {**message, "result": safe}
        if method == "textDocument/references" and "result" in message:
            message = {**message, "result": references_value(message["result"])}
        if method == "textDocument/rename" and "result" in message:
            message = rename_value(message["result"], response_id)
        if method == "textDocument/signatureHelp" and "result" in message:
            message = {**message, "result": signature_help_value(message["result"])}
        if method == "completionItem/resolve" and "result" in message:
            message = {**message, "result": resolved_item_value(message["result"])}
        if method == "textDocument/semanticTokens/range" and "result" in message:
            message = {**message, "result": semantic_tokens_value(message["result"])}
        return compact_json(message)


async def read_lsp_body(reader: asyncio.StreamReader, max_body: int) -> bytes:
    header = bytearray()
    while not header.endswith(b"\r\n\r\n"):
        if len(header) >= HARD_HEADER_BYTES:
            raise ChildProtocolError("child LSP header exceeds 8192 bytes")
        one = await reader.read(1)
        if not one:
            if not header:
                raise EOFError
            raise ChildProtocolError("child EOF inside LSP header")
        header.extend(one)
    lengths: list[int] = []
    for line in bytes(header[:-4]).split(b"\r\n"):
        if b":" not in line:
            raise ChildProtocolError("child emitted a malformed LSP header")
        name, raw = line.split(b":", 1)
        if name.lower() == b"content-length":
            value = raw.strip(b" \t")
            if not value or not value.isdigit():
                raise ChildProtocolError("child emitted an invalid Content-Length")
            lengths.append(int(value, 10))
    if not lengths or any(value != lengths[0] for value in lengths):
        raise ChildProtocolError("child emitted missing/conflicting Content-Length")
    length = lengths[0]
    if length > max_body:
        raise ChildProtocolError("child LSP body exceeds gateway message cap")
    try:
        return await reader.readexactly(length)
    except asyncio.IncompleteReadError as exc:
        raise ChildProtocolError("child EOF inside LSP body") from exc


def lsp_frame(body: bytes) -> bytes:
    return f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body


def child_argv(config: Config, unit_id: str) -> tuple[str, ...]:
    """The one fixed command for a child; nothing in it comes from a session."""
    if config.unsafe_local:
        return config.child_argv
    return ("/usr/bin/sudo", "-n", config.sandbox_script, "run", unit_id)


async def spawn_child(config: Config, unit_id: str) -> asyncio.subprocess.Process:
    return await asyncio.create_subprocess_exec(
        *child_argv(config, unit_id),
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
        start_new_session=True,
    )


def process_alive(proc: asyncio.subprocess.Process) -> bool:
    """False once the child has exited, even before asyncio has reaped it."""
    if proc.returncode is not None:
        return False
    try:
        with open(f"/proc/{proc.pid}/stat", "rb") as stream:
            stat = stream.read()
    except OSError:
        # Unreadable is not dead: procfs may hide the root-owned sudo child
        # (hidepid).  Signal 0 still tells "gone" from "not ours to signal".
        try:
            os.kill(proc.pid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        return True
    end = stat.rfind(b")")
    return stat[end + 2 : end + 3] not in (b"Z", b"X")


def session_lifetime_seconds(configured: int, child_age: float) -> float:
    """A session's absolute deadline, measured from when it is admitted.

    The transient unit's RuntimeMaxSec started when the child did, so a
    session on a warm child ends cleanly (1001) before systemd would kill the
    child under it.
    """
    left = SANDBOX_RUNTIME_SECONDS - SANDBOX_RUNTIME_MARGIN_SECONDS - child_age
    return max(1.0, min(float(configured), left))


async def stop_child(
    config: Config,
    unit_id: str,
    proc: asyncio.subprocess.Process,
    label: str,
    *,
    lsp_shutdown: bool,
) -> None:
    """Stop one child and return only once it is gone (or admission-held)."""
    if proc.returncode is None and proc.stdin is not None:
        try:
            if lsp_shutdown:
                shutdown = compact_json(
                    {
                        "jsonrpc": "2.0",
                        "id": "gateway:shutdown",
                        "method": "shutdown",
                        "params": {},
                    }
                )
                exiting = compact_json(
                    {"jsonrpc": "2.0", "method": "exit", "params": {}}
                )
                proc.stdin.write(lsp_frame(shutdown) + lsp_frame(exiting))
                await asyncio.wait_for(
                    proc.stdin.drain(), timeout=config.shutdown_seconds
                )
        except (BrokenPipeError, ConnectionError, asyncio.TimeoutError):
            pass
        finally:
            proc.stdin.close()
    try:
        await asyncio.wait_for(proc.wait(), timeout=config.shutdown_seconds)
        return
    except asyncio.TimeoutError:
        pass

    if not config.unsafe_local:
        try:
            stopper = await asyncio.create_subprocess_exec(
                "/usr/bin/sudo",
                "-n",
                config.sandbox_script,
                "stop",
                unit_id,
                stdout=asyncio.subprocess.DEVNULL,
                stderr=asyncio.subprocess.DEVNULL,
            )
            try:
                await asyncio.wait_for(
                    stopper.wait(), timeout=config.shutdown_seconds + 4
                )
            except asyncio.TimeoutError:
                # sudo has changed all of its uids to root, so this
                # unprivileged gateway cannot signal it.  The transient
                # service's TimeoutStopSec and BindsTo remain authoritative.
                LOG.warning("%s sandbox-stop-command-timeout", label)
            else:
                if stopper.returncode != 0:
                    LOG.warning(
                        "%s sandbox-stop-command-rc=%d",
                        label,
                        stopper.returncode,
                    )
        except OSError:
            LOG.warning("%s sandbox-stop-launch-failed", label)
    else:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    try:
        await asyncio.wait_for(proc.wait(), timeout=config.shutdown_seconds)
    except asyncio.TimeoutError:
        if not config.unsafe_local:
            # Fail closed on admission.  RuntimeMaxSec/BindsTo remain the
            # authority for a wedged unit, but the gateway must not count
            # its slot as free while the owning systemd-run process still
            # exists.  In ordinary operation the explicit stop above
            # makes this wait complete immediately.
            LOG.error("%s sandbox-process-did-not-stop admission-held", label)
            await proc.wait()
            return
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            await asyncio.wait_for(proc.wait(), timeout=config.shutdown_seconds)
        except asyncio.TimeoutError:
            LOG.error("%s local-child-did-not-stop", label)


@dataclass(eq=False)
class SandboxChild:
    """One child process and the transient unit id it was started under."""

    unit_id: str
    proc: asyncio.subprocess.Process
    spawned: float
    # warm: in the pool, untouched; claimed: owned by one session for good;
    # retiring: being stopped (and then released) by the pool.
    state: str = "warm"
    watcher: asyncio.Task[Any] | None = field(default=None, repr=False)


class WarmSandboxPool:
    """Single-use, pre-started children under one shared child budget.

    ``children`` counts every live slot: claimed children until their session
    has reaped them, warm ones, ones being spawned and ones being retired.  It
    never exceeds ``max_sessions``.  Everything here runs on the one event loop
    and a claim never awaits, so two connections cannot take the same child.
    """

    def __init__(
        self,
        config: Config,
        spawn: Any = spawn_child,
    ) -> None:
        self.config = config
        self.size = config.warm_pool_size
        self.max_age = float(config.warm_max_age_seconds)
        self.capacity = config.max_sessions
        self._spawn = spawn
        self.children = 0
        self.entries: deque[SandboxChild] = deque()
        self.spawning = 0
        self.failures = 0
        self.backoff_until = 0.0
        self.closing = False
        self._changed_event = asyncio.Event()
        self._tasks: set[asyncio.Task[Any]] = set()
        self._maintainer: asyncio.Task[Any] | None = None

    # Notification: every waiter takes the current event before awaiting,
    # and every change sets it and starts a new one.
    def _changed(self) -> None:
        self._changed_event.set()
        self._changed_event = asyncio.Event()

    async def _wait_changed(self, timeout: float | None) -> None:
        event = self._changed_event
        try:
            await asyncio.wait_for(event.wait(), timeout)
        except asyncio.TimeoutError:
            pass

    def _track(self, coroutine: Any, name: str) -> asyncio.Task[Any]:
        task = asyncio.create_task(coroutine, name=name)
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)
        return task

    def start(self) -> None:
        if self.size > 0 and self._maintainer is None:
            self._maintainer = asyncio.create_task(self._maintain(), name="warm-pool")

    def release(self) -> None:
        """A child's slot is free: its process has been reaped."""
        self.children -= 1
        self._changed()

    def _record_failure(self) -> None:
        self.failures += 1
        delay = min(
            WARM_BACKOFF_MAX_SECONDS,
            WARM_BACKOFF_INITIAL_SECONDS * 2 ** (self.failures - 1),
        )
        self.backoff_until = time.monotonic() + delay
        LOG.warning("warm-backoff failures=%d delay_ms=%d", self.failures, int(delay * 1000))

    def try_claim(self) -> SandboxChild | None:
        """Take the oldest live warm child out of the pool, or None.

        Liveness is guarded before claim only. Once claimed, a child belongs to
        its session and any later exit ends that session with close code 1011,
        matching the cold-start boundary.
        """
        while self.entries:
            child = self.entries.popleft()
            if not process_alive(child.proc):
                # Stopped and released like any retirement, so a child that
                # was wrongly judged dead still cannot outlive its slot.
                LOG.warning("warm=%s discarded-dead pid=%s", child.unit_id, child.proc.pid)
                self._record_failure()
                self._retire(child, "dead")
                continue
            child.state = "claimed"
            if child.watcher is not None:
                child.watcher.cancel()
            self.failures = 0
            self._changed()
            return child
        return None

    async def acquire(self, cold_unit_id: str, timeout: float) -> tuple[SandboxChild, bool]:
        """A child for one admitted session, and whether it came from the pool.

        With no warm child, start one cold under ``cold_unit_id``; if retiring
        children still hold the budget, wait for them rather than exceed it.
        """
        deadline = time.monotonic() + timeout
        while True:
            child = self.try_claim()
            if child is not None:
                return child, True
            if self.children < self.capacity:
                self.children += 1
                try:
                    proc = await self._spawn(self.config, cold_unit_id)
                except BaseException:
                    self.release()
                    raise
                return SandboxChild(cold_unit_id, proc, time.monotonic(), "claimed"), False
            left = deadline - time.monotonic()
            if left <= 0:
                raise GatewayError(1013, "language service busy")
            await self._wait_changed(left)

    async def _watch(self, child: SandboxChild) -> None:
        await child.proc.wait()
        if child.state != "warm":
            return
        try:
            self.entries.remove(child)
        except ValueError:
            pass
        child.state = "exited"
        LOG.warning(
            "warm=%s exited-unclaimed rc=%s age_ms=%d",
            child.unit_id,
            child.proc.returncode,
            int((time.monotonic() - child.spawned) * 1000),
        )
        self._record_failure()
        self.release()

    def _retire(self, child: SandboxChild, reason: str) -> None:
        child.state = "retiring"
        if child.watcher is not None:
            child.watcher.cancel()
        self._track(self._retire_child(child, reason), f"warm-retire-{child.unit_id}")

    async def _retire_child(self, child: SandboxChild, reason: str) -> None:
        try:
            await stop_child(
                self.config,
                child.unit_id,
                child.proc,
                f"warm={child.unit_id}",
                lsp_shutdown=False,
            )
        finally:
            LOG.info(
                "warm=%s warm-retire reason=%s age_ms=%d rc=%s",
                child.unit_id,
                reason,
                int((time.monotonic() - child.spawned) * 1000),
                child.proc.returncode,
            )
            if reason == "age":
                self.failures = 0
            self.release()

    def _wants_child(self) -> bool:
        return (
            not self.closing
            and len(self.entries) + self.spawning < self.size
            and self.children < self.capacity
        )

    async def _refill_one(self) -> None:
        unit_id = secrets.token_hex(16)
        self.children += 1
        self.spawning += 1
        try:
            proc = await self._spawn(self.config, unit_id)
        except Exception as exc:
            LOG.warning("warm-spawn-failed kind=%s", type(exc).__name__)
            self._record_failure()
            self.release()
            return
        finally:
            self.spawning -= 1
        child = SandboxChild(unit_id, proc, time.monotonic())
        LOG.info("warm=%s warm-spawn pid=%s", unit_id, proc.pid)
        if self.closing:
            self._retire(child, "shutdown")
            return
        self.entries.append(child)
        child.watcher = self._track(self._watch(child), f"warm-watch-{unit_id}")
        self._changed()

    async def _maintain(self) -> None:
        while not self.closing:
            now = time.monotonic()
            for child in list(self.entries):
                if now - child.spawned >= self.max_age:
                    self.entries.remove(child)
                    self._retire(child, "age")
            if self._wants_child() and now >= self.backoff_until:
                try:
                    await self._refill_one()
                except Exception:
                    # Never let one surprise end refilling for good; back off.
                    LOG.exception("warm-refill-failure")
                    self._record_failure()
                continue
            waits = [child.spawned + self.max_age - now for child in self.entries]
            if self._wants_child():
                waits.append(self.backoff_until - now)
            await self._wait_changed(max(0.01, min(waits)) if waits else None)

    def begin_close(self) -> None:
        """Stop refilling and start retiring every warm child."""
        self.closing = True
        while self.entries:
            self._retire(self.entries.popleft(), "shutdown")
        self._changed()

    async def aclose(self) -> None:
        """Return once no child the pool started, warm or retiring, is alive."""
        self.begin_close()
        if self._maintainer is not None:
            await asyncio.gather(self._maintainer, return_exceptions=True)
        # The maintainer may have finished one last spawn and retired it.
        while self.entries:
            self._retire(self.entries.popleft(), "shutdown")
        while self._tasks:
            await asyncio.gather(*list(self._tasks), return_exceptions=True)


class Session:
    def __init__(
        self,
        session_id: str,
        config: Config,
        ws: WebSocket,
        pool: WarmSandboxPool,
    ) -> None:
        self.id = session_id
        self.config = config
        self.ws = ws
        self.pool = pool
        self.protocol = ClientProtocol(config.source_bytes, config.message_bytes, config.tile_uri)
        self.child: SandboxChild | None = None
        self.proc: asyncio.subprocess.Process | None = None
        self.started = time.monotonic()
        # Phase timings for the end-of-session line; never message contents.
        self.pool_hit = False
        self.acquire_ms = 0
        self.warm_age_ms = 0
        self.init_started: float | None = None
        self.init_ms: int | None = None
        self.message_count = 0
        self.message_tokens = MESSAGE_BURST
        self.message_updated = self.started

    def consume_message_budget(self) -> None:
        now = time.monotonic()
        elapsed = now - self.message_updated
        self.message_updated = now
        self.message_tokens = min(
            MESSAGE_BURST,
            self.message_tokens + elapsed * MESSAGE_RATE_PER_SECOND,
        )
        self.message_count += 1
        if self.message_count > HARD_MESSAGES_PER_SESSION:
            raise GatewayError(1008, "session message limit reached")
        if self.message_tokens < 1.0:
            raise GatewayError(1008, "session message rate exceeded")
        self.message_tokens -= 1.0

    async def start_child(self) -> None:
        began = time.monotonic()
        child, hit = await self.pool.acquire(self.id, self.config.setup_seconds)
        self.child = child
        self.proc = child.proc
        self.pool_hit = hit
        claimed = time.monotonic()
        self.acquire_ms = int((claimed - began) * 1000)
        if hit:
            self.warm_age_ms = int((claimed - child.spawned) * 1000)
            LOG.info(
                "session=%s child-claim warm=%s pid=%s warm_age_ms=%d",
                self.id,
                child.unit_id,
                child.proc.pid,
                self.warm_age_ms,
            )
        else:
            LOG.info("session=%s child-start pid=%s", self.id, child.proc.pid)

    async def client_to_child(self) -> None:
        assert self.proc is not None and self.proc.stdin is not None
        while True:
            try:
                body = await asyncio.wait_for(
                    self.ws.recv_text(), timeout=self.config.idle_seconds
                )
            except asyncio.TimeoutError as exc:
                raise GatewayError(1001, "session idle timeout") from exc
            if body is None:
                return
            self.consume_message_budget()
            before = self.protocol.state
            narrowed = self.protocol.from_client(body)
            if before == "new" and self.protocol.state == "initialize-sent":
                self.init_started = time.monotonic()
            if narrowed is None:
                continue
            if isinstance(narrowed, ClientReply):
                await self.ws.send_text(narrowed.body)
                continue
            for part in narrowed if isinstance(narrowed, list) else [narrowed]:
                self.proc.stdin.write(lsp_frame(part))
            try:
                await asyncio.wait_for(
                    self.proc.stdin.drain(), timeout=HARD_IO_SECONDS
                )
            except asyncio.TimeoutError as exc:
                raise ChildProtocolError("child stopped reading stdin") from exc

    async def child_to_client(self) -> None:
        assert self.proc is not None and self.proc.stdout is not None
        while True:
            try:
                body = await read_lsp_body(self.proc.stdout, self.config.message_bytes)
            except EOFError:
                raise ChildProtocolError("child closed stdout")
            before = self.protocol.state
            narrowed = self.protocol.from_child(body)
            if (
                before == "initialize-sent"
                and self.protocol.state != before
                and self.init_started is not None
            ):
                self.init_ms = int((time.monotonic() - self.init_started) * 1000)
            if narrowed is not None:
                await self.ws.send_text(narrowed)

    async def drain_stderr(self) -> None:
        assert self.proc is not None and self.proc.stderr is not None
        total = 0
        try:
            while True:
                chunk = await self.proc.stderr.read(4096)
                if not chunk:
                    return
                total += len(chunk)
        finally:
            # Compiler stderr can contain the submitted program.  Record only
            # metadata, never code or a full protocol body.
            if total:
                LOG.warning("session=%s child-stderr bytes=%d", self.id, total)

    async def heartbeat(self) -> None:
        while True:
            await asyncio.sleep(self.config.ping_seconds)
            if time.monotonic() - self.ws.last_pong > self.config.ping_seconds * 3:
                raise GatewayError(1001, "WebSocket heartbeat timeout")
            await self.ws.send_ping()

    async def lifetime(self) -> NoReturn:
        assert self.child is not None
        await asyncio.sleep(
            session_lifetime_seconds(
                self.config.lifetime_seconds,
                time.monotonic() - self.child.spawned,
            )
        )
        raise GatewayError(1001, "session lifetime reached")

    async def setup_deadline(self) -> NoReturn:
        """Require the one scratch buffer to be open promptly after upgrade."""

        await asyncio.sleep(self.config.setup_seconds)
        if self.protocol.state != "open":
            raise GatewayError(1001, "session setup timeout")
        # The deadline is satisfied.  Stay pending so this guard cannot win
        # Session.run's FIRST_COMPLETED wait after a successful didOpen.
        await asyncio.Event().wait()
        raise AssertionError("unreachable")

    async def graceful_child_stop(self) -> None:
        if self.child is None:
            return
        await stop_child(
            self.config,
            self.child.unit_id,
            self.child.proc,
            f"session={self.id}",
            lsp_shutdown=self.protocol.state in {"initialize-done", "initialized", "open"},
        )
        # Reaped: the child's slot goes back to the shared budget.  The child
        # itself never goes back to the pool.
        self.child = None
        self.pool.release()

    async def run(self) -> None:
        tasks: list[asyncio.Task[Any]] = []
        close_code = 1000
        close_reason = ""
        try:
            await self.start_child()
            assert self.proc is not None
            client_task = asyncio.create_task(
                self.client_to_child(), name=f"{self.id}-client"
            )
            child_task = asyncio.create_task(
                self.child_to_client(), name=f"{self.id}-child"
            )
            stderr_task = asyncio.create_task(
                self.drain_stderr(), name=f"{self.id}-stderr"
            )
            heartbeat_task = asyncio.create_task(
                self.heartbeat(), name=f"{self.id}-heartbeat"
            )
            lifetime_task = asyncio.create_task(
                self.lifetime(), name=f"{self.id}-lifetime"
            )
            setup_task = asyncio.create_task(
                self.setup_deadline(), name=f"{self.id}-setup"
            )
            wait_task = asyncio.create_task(self.proc.wait(), name=f"{self.id}-wait")
            tasks = [
                client_task,
                child_task,
                stderr_task,
                heartbeat_task,
                lifetime_task,
                setup_task,
                wait_task,
            ]
            done, _ = await asyncio.wait(
                [
                    client_task,
                    child_task,
                    heartbeat_task,
                    lifetime_task,
                    setup_task,
                    wait_task,
                ],
                return_when=asyncio.FIRST_COMPLETED,
            )

            # A clean client close wins races with the subprocess shutting
            # down.  Every other early child exit is a service failure.
            if client_task in done and not client_task.cancelled():
                error = client_task.exception()
                if error is None:
                    return
                raise error
            for task in done:
                if task.cancelled():
                    continue
                error = task.exception()
                if error is not None:
                    raise error
            if wait_task in done:
                raise ChildProtocolError(f"LSP child exited {self.proc.returncode}")
            if child_task in done:
                raise ChildProtocolError("LSP child output ended")
        except GatewayError as exc:
            close_code, close_reason = exc.code, exc.reason
            LOG.info("session=%s client-close code=%d reason=%s", self.id, exc.code, exc.reason)
        except (
            ChildProtocolError,
            BrokenPipeError,
            ConnectionError,
            asyncio.IncompleteReadError,
        ) as exc:
            close_code, close_reason = 1011, "language service stopped"
            LOG.warning("session=%s child-failure kind=%s", self.id, type(exc).__name__)
        except Exception:
            close_code, close_reason = 1011, "language service stopped"
            LOG.exception("session=%s unexpected-failure", self.id)
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            await self.ws.close(close_code, close_reason)
            await self.graceful_child_stop()
            if self.ws.peer_close is not None:
                close_by = "client"
                close_code, close_reason = self.ws.peer_close
            else:
                close_by = "gateway"
            LOG.info(
                "session=%s end child_rc=%s lifetime_ms=%d pool_hit=%s"
                " acquire_ms=%d warm_age_ms=%d init_ms=%s"
                " close_by=%s close_code=%d close_reason=%s",
                self.id,
                self.proc.returncode if self.proc else None,
                int((time.monotonic() - self.started) * 1000),
                "true" if self.pool_hit else "false",
                self.acquire_ms,
                self.warm_age_ms,
                "-" if self.init_ms is None else self.init_ms,
                close_by,
                close_code,
                close_reason_for_log(close_reason),
            )


class Gateway:
    def __init__(self, config: Config) -> None:
        self.config = config
        self.active = 0
        self.handshakes = 0
        self.connection_tasks: set[asyncio.Task[Any]] = set()
        self.pool = WarmSandboxPool(config)

    async def connection(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        connection_task = asyncio.current_task()
        if connection_task is not None:
            self.connection_tasks.add(connection_task)
        session_id = ""
        admitted = False
        handshaking = False
        try:
            # Do not queue an unbounded number of slow HTTP upgrades behind a
            # semaphore: reject above the hard handshake budget immediately.
            if self.handshakes >= HARD_HANDSHAKES:
                await http_reply(
                    writer,
                    503,
                    "Service Unavailable",
                    "Too many WebSocket handshakes\n",
                    retry_after=2,
                )
                return
            self.handshakes += 1
            handshaking = True
            try:
                block = await asyncio.wait_for(
                    read_upgrade(reader, self.config),
                    timeout=self.config.handshake_seconds,
                )
                upgrade = parse_upgrade(block, self.config)
            except PermissionError:
                await http_reply(writer, 403, "Forbidden", "WebSocket origin/subprotocol refused\n")
                return
            except (ValueError, asyncio.TimeoutError):
                await http_reply(writer, 400, "Bad Request", "Invalid WebSocket upgrade\n")
                return

            if self.active >= self.config.max_sessions:
                LOG.info(
                    "connection-refused reason=busy active=%d", self.active
                )
                await http_reply(
                    writer,
                    503,
                    "Service Unavailable",
                    "Language service busy\n",
                    retry_after=2,
                )
                return
            self.active += 1
            admitted = True
            session_id = secrets.token_hex(16)
            await accept_upgrade(writer, upgrade)
            self.handshakes -= 1
            handshaking = False

            peer = writer.get_extra_info("peername")
            LOG.info("session=%s accept peer=%s active=%d", session_id, peer, self.active)
            ws = WebSocket(reader, writer, self.config.message_bytes)
            await Session(session_id, self.config, ws, self.pool).run()
        except (ConnectionError, BrokenPipeError, asyncio.IncompleteReadError):
            if session_id:
                LOG.info("session=%s socket-ended", session_id)
        except Exception:
            LOG.exception("session=%s connection-failure", session_id or "pre-handshake")
        finally:
            try:
                if handshaking:
                    self.handshakes -= 1
                if admitted:
                    self.active -= 1
                writer.close()
                try:
                    await asyncio.wait_for(
                        writer.wait_closed(), timeout=HARD_IO_SECONDS
                    )
                except (ConnectionError, BrokenPipeError, asyncio.TimeoutError):
                    pass
            finally:
                # Cancellation can be reinjected at wait_closed(); never leave
                # a completed task in the shutdown ownership set.
                if connection_task is not None:
                    self.connection_tasks.discard(connection_task)

    async def serve(self) -> None:
        server = await asyncio.start_server(
            self.connection,
            self.config.host,
            self.config.port,
            limit=HARD_HEADER_BYTES + 1,
        )
        sockets = server.sockets or []
        bound = ", ".join(str(sock.getsockname()) for sock in sockets)
        LOG.info(
            "listening=%s max_sessions=%d source_bytes=%d message_bytes=%d"
            " warm_pool_size=%d warm_max_age_s=%d",
            bound,
            self.config.max_sessions,
            self.config.source_bytes,
            self.config.message_bytes,
            self.config.warm_pool_size,
            self.config.warm_max_age_seconds,
        )
        self.pool.start()
        stop = asyncio.Event()
        stop_requested = [False]
        previous_signals: dict[signal.Signals, Any] = {}

        def request_stop(_signum: int, _frame: Any) -> None:
            # Keep the signal handler reentrancy-safe. signal_tick observes
            # this flag in normal task context and begins Session cleanup.
            stop_requested[0] = True

        for signum in (signal.SIGTERM, signal.SIGINT):
            try:
                previous_signals[signum] = signal.signal(signum, request_stop)
            except (OSError, ValueError):
                # Signal handlers may only be installed by the main thread;
                # asyncio.run still cancels tasks during ordinary teardown.
                pass

        # start_server() is already accepting; there is deliberately no
        # serve_forever() task. From Python 3.14 (CPython gh-123720), a
        # cancelled serve_forever() calls Server.close_clients(), and
        # Server.close() cancels serve_forever() itself. Either way every
        # accepted transport is closed under the Sessions before their
        # finally blocks can send the WebSocket close frame and reap the
        # child, so a SIGTERM would drop clients with no 1000 close.
        # Listener ownership stays here: close() stops accepting, the
        # connection tasks below are drained, then wait_closed().
        stop_task = asyncio.create_task(stop.wait(), name="gateway-stop")

        async def signal_tick() -> None:
            # Some Python/event-loop combinations do not wake the selector
            # promptly for a caught signal after subprocess activity.  This
            # timer guarantees the reentrancy-safe flag is observed anyway.
            while not stop_requested[0]:
                await asyncio.sleep(1)
            stop.set()

        signal_task = asyncio.create_task(signal_tick(), name="gateway-signal-tick")
        try:
            await stop_task
        finally:
            LOG.info("gateway stop requested")
            server.close()
            stop_task.cancel()
            signal_task.cancel()
            # No refill from here on: a session ending below must not start a
            # new warm child.  Warm children start retiring now, alongside the
            # sessions, and aclose() below waits for every one of them.
            self.pool.begin_close()

            # Cancel accepted connections only after the listener is closed;
            # each Session finally block then closes its WebSocket and child.
            # asyncio.Server.wait_closed() can wait for those callbacks, so it
            # must come after the owned connection tasks have been reaped.
            LOG.info("gateway stopping connections=%d", len(self.connection_tasks))
            while self.connection_tasks:
                self.connection_tasks = {
                    task for task in self.connection_tasks if not task.done()
                }
                if not self.connection_tasks:
                    break
                connections = list(self.connection_tasks)
                for task in connections:
                    task.cancel()
                await asyncio.gather(*connections, return_exceptions=True)
                LOG.info("gateway stopped-connection-batch count=%d", len(connections))
            await self.pool.aclose()
            LOG.info("gateway stopped-warm-pool children=%d", self.pool.children)
            await server.wait_closed()
            await asyncio.gather(
                stop_task, signal_task, return_exceptions=True
            )
            for signum, previous in previous_signals.items():
                signal.signal(signum, previous)
            LOG.info("gateway stopped")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-config", action="store_true", help="validate environment and exit")
    args = parser.parse_args()
    logging.basicConfig(
        level=os.environ.get("PLAY_LSP_LOG_LEVEL", "INFO"),
        format="%(asctime)s %(levelname)s %(name)s %(message)s",
    )
    config = Config.from_env()
    if args.check_config:
        print("dawn-play-lsp config ok")
        return
    try:
        asyncio.run(Gateway(config).serve())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
