#!/usr/bin/env python3
"""End-to-end native Unix socketpair contract for web/exchange.finish_stdio_exchange.

Exercises the exact systemd Accept=yes topology (stdin and stdout bound to the
same AF_UNIX SOCK_STREAM socket):

  1. halfclose-drain: the peer sends a request header whose Content-Length
     exceeds MAX_BODY (64 bytes) and keeps its write half open. The server
     answers 413 immediately, calls finish_stdio_exchange(262144, 5000), and
     half-closes stdout so the peer observes the full 413 response plus EOF
     within 2 s while the server is still alive draining stdin. The peer then
     writes 128 KiB of late body bytes without seeing ECONNRESET/EPIPE and
     closes its write half; the server drains and exits 0 promptly.
  2. time-bound: with --finish-stdio-short (max_ms=300), the peer keeps its
     write half open and silent after receiving 413 + EOF; the server exits 0
     once the time budget elapses rather than hanging.
"""
import argparse
import socket
import subprocess
import sys
import time


OVERLIMIT_HEAD = (
    b"POST /echo HTTP/1.1\r\n"
    b"Host: contract\r\n"
    b"Content-Length: 131072\r\n"
    b"Connection: close\r\n"
    b"\r\n"
)


def reap(proc, timeout=5.0):
    try:
        return proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        return None


def recv_until_eof(sock, timeout):
    sock.settimeout(timeout)
    buf = bytearray()
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            return bytes(buf)
        buf.extend(chunk)


def check_halfclose_drain(binary):
    parent_sock, child_sock = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    proc = None
    try:
        proc = subprocess.Popen(
            [binary, "--finish-stdio"],
            stdin=child_sock.fileno(),
            stdout=child_sock.fileno(),
            stderr=subprocess.PIPE,
            pass_fds=(),
        )
        child_sock.close()
        child_sock = None

        parent_sock.sendall(OVERLIMIT_HEAD)
        try:
            resp = recv_until_eof(parent_sock, timeout=2.0)
        except socket.timeout:
            proc.kill()
            reap(proc)
            proc = None
            print("FAIL halfclose-drain: peer did not receive EOF within 2.0 s after 413 response")
            return False

        if not resp.startswith(b"HTTP/1.1 413 ") or b"\r\n\r\n" not in resp:
            print(f"FAIL halfclose-drain: unexpected response {resp[:200]!r}")
            return False

        # Send 128 KiB of late request body after receiving EOF on the response
        # side; finish_stdio_exchange must absorb it so the peer sees no reset.
        late = b"L" * 131072
        try:
            parent_sock.settimeout(5.0)
            parent_sock.sendall(late)
            parent_sock.shutdown(socket.SHUT_WR)
        except OSError as exc:
            print(f"FAIL halfclose-drain: peer write failed while server drained: {exc}")
            return False

        t0 = time.monotonic()
        code = reap(proc, timeout=5.0)
        elapsed = time.monotonic() - t0
        err = proc.stderr.read().decode("utf-8", "replace")
        proc = None
        if code != 0:
            print(f"FAIL halfclose-drain: child exit {code}, stderr={err[:300]!r}")
            return False
        print(f"OK   halfclose-drain: 413 + EOF observed while draining 128 KiB cleanly (exit 0 in {elapsed:.3f}s)")
        return True
    finally:
        if child_sock is not None:
            child_sock.close()
        parent_sock.close()
        if proc is not None:
            proc.kill()
            reap(proc)


def check_time_bound(binary):
    parent_sock, child_sock = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    proc = None
    try:
        proc = subprocess.Popen(
            [binary, "--finish-stdio-short"],
            stdin=child_sock.fileno(),
            stdout=child_sock.fileno(),
            stderr=subprocess.PIPE,
            pass_fds=(),
        )
        child_sock.close()
        child_sock = None

        t0 = time.monotonic()
        parent_sock.sendall(OVERLIMIT_HEAD)
        try:
            resp = recv_until_eof(parent_sock, timeout=2.0)
        except socket.timeout:
            proc.kill()
            reap(proc)
            proc = None
            print("FAIL time-bound: peer did not receive EOF within 2.0 s after 413 response")
            return False

        if not resp.startswith(b"HTTP/1.1 413 "):
            print(f"FAIL time-bound: unexpected response {resp[:200]!r}")
            return False

        # Leave parent write side open and silent; server must stop on max_ms=300.
        code = reap(proc, timeout=3.0)
        elapsed = time.monotonic() - t0
        err = proc.stderr.read().decode("utf-8", "replace")
        proc = None
        if code != 0:
            print(f"FAIL time-bound: child exit {code} after {elapsed:.3f}s, stderr={err[:300]!r}")
            return False
        if elapsed < 0.15 or elapsed > 2.5:
            print(f"FAIL time-bound: unexpected exit time {elapsed:.3f}s (expected ~0.3s)")
            return False
        print(f"OK   time-bound: silent peer exited 0 on max_ms budget in {elapsed:.3f}s")
        return True
    finally:
        if child_sock is not None:
            child_sock.close()
        parent_sock.close()
        if proc is not None:
            proc.kill()
            reap(proc)


CASES = {
    "halfclose-drain": check_halfclose_drain,
    "time-bound": check_time_bound,
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("binary")
    ap.add_argument("--only")
    args = ap.parse_args()
    names = args.only.split(",") if args.only else list(CASES.keys())
    ok = True
    for name in names:
        if name not in CASES:
            print(f"FAIL unknown case: {name}")
            return 2
        if not CASES[name](args.binary):
            ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
