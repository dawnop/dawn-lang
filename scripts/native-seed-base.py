#!/usr/bin/env python3
"""Require an event predecessor before planning or accepting external evidence.

A full fetch only brings reachable commits, so force pushes can still need an
exact fetch of event.before. No fallback can reconstruct a missing predecessor;
zero, absent and unreadable bases fail explicitly instead of trusting HEAD^.
"""

import argparse
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--event', required=True)
    parser.add_argument('--base', required=True)
    args = parser.parse_args()
    try:
        if args.event not in ('pull_request', 'push'):
            raise ValueError(f'unsupported event {args.event!r}')
        if not re.fullmatch('[0-9a-f]{40}', args.base) or args.base == '0' * 40:
            raise ValueError('a nonzero full predecessor SHA is required; zero or missing base cannot prove prior state')
        print(f'native seed event base: event={args.event} base={args.base}', flush=True)
        known = subprocess.run(['git', 'cat-file', '-e', args.base + '^{commit}'], cwd=ROOT,
                               capture_output=True)
        if known.returncode:
            print(f'native seed base: fetching exact predecessor {args.base}', flush=True)
            fetched = subprocess.run(['git', 'fetch', '--no-tags', '--depth=1', 'origin', args.base],
                                     cwd=ROOT, timeout=60)
            if fetched.returncode:
                raise ValueError(f'cannot fetch predecessor {args.base}; refusing to skip the base check')
        return subprocess.run([sys.executable, '-B', str(ROOT / 'scripts/native-seed-chain.py'),
                               'check', '--base', args.base], cwd=ROOT).returncode
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f'error: lock-base: {exc}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
