#!/usr/bin/env python3
"""Verify that a caller-supplied native driver is a real ELF `dawnc` binary.

Pure-native and WASM contract scripts accept `--dawnc <path>` or `DAWNC_BIN`
so callers can drive C emission without JVM bootstrap. Without this check,
passing `./bin/dawn` (a shell launcher) or an unrelated executable would either
silently invoke the JVM chain or fail downstream with an opaque subcommand
error. Refusing non-ELF files before execution guarantees the shell launcher is
never accidentally invoked during verification.
"""

import os
from pathlib import Path
import re
import subprocess
import sys

BANNER_RE = re.compile(
    r"^dawnc [0-9]+\.[0-9]+\.[0-9]+ \(native\)(?: b1:[0-9a-f]{12})?$"
)


def verify_native_dawnc(candidate):
    """Return (resolved_path, banner) for a real native ELF `dawnc`, or raise ValueError."""
    if not candidate:
        raise ValueError("native dawnc path is empty")
    path = Path(candidate)
    if not path.is_file() or not os.access(path, os.X_OK):
        raise ValueError(f"native dawnc is not an executable file: {candidate}")
    try:
        with path.open("rb") as stream:
            magic = stream.read(4)
    except OSError as exc:
        raise ValueError(f"could not read native dawnc {candidate}: {exc}") from exc
    if magic != b"\x7fELF":
        raise ValueError(
            f"native dawnc must be a native ELF binary, not {candidate}"
        )
    env = dict(os.environ)
    env.pop("DAWN_SEED_CHAIN", None)
    env.pop("DAWN_SEED", None)
    resolved = str(path.resolve())
    try:
        probe = subprocess.run(
            [resolved, "--version"],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise ValueError(f"failed to execute native dawnc {candidate}: {exc}") from exc
    if probe.returncode != 0:
        detail = (probe.stderr or probe.stdout).strip()
        raise ValueError(
            f"native dawnc --version exited {probe.returncode}: {detail}"
        )
    lines = [line.strip() for line in probe.stdout.splitlines() if line.strip()]
    if len(lines) != 1 or BANNER_RE.fullmatch(lines[0]) is None:
        raise ValueError(
            f"unexpected --version banner from native dawnc {candidate}: {probe.stdout.strip()!r}"
        )
    return resolved, lines[0]


def main(argv=None):
    args = sys.argv[1:] if argv is None else list(argv)
    if len(args) != 1:
        print("usage: native_driver_contract.py <path-to-dawnc>", file=sys.stderr)
        return 2
    try:
        resolved, _banner = verify_native_dawnc(args[0])
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    print(resolved)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
