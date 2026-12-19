#!/usr/bin/env python3
"""Require the real body scheduler to consume every executor result.

Private compiling mutations bypass each role or discard its threaded state.
Assertions must fail in the ordered scheduler fixture, not during compilation
or through an unrelated exception. The frozen-loop gate owns cold equivalence.
"""
import argparse
import os
import re
import runpy
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from cold import HERE, ROOT, apply, configure_native_dawnc, owned, run, run_in_slots


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--dawnc', default=None,
                        help='native ELF dawnc binary for zero-Java execution')
    args = parser.parse_args()
    dawnc = args.dawnc if args.dawnc is not None else (os.environ.get('DAWNC_BIN', '') or None)
    if dawnc is not None:
        try:
            configure_native_dawnc(dawnc)
        except ValueError as exc:
            print('body-executor: ' + str(exc), file=sys.stderr)
            raise SystemExit(2)
    started = time.monotonic()
    original = (ROOT / 'selfhost/src/check/checker.dawn').read_text()
    owner = 'body executor threads current state through every scheduled role'
    # The controls are the body-executor group of mutate.py, where the
    # preflight proves their anchors before any build: each role bypassed,
    # each role reset to the module's initial state, and the inferred
    # groups entered with the header context.
    group = owned(runpy.run_path(str(HERE / 'mutate.py'))['MUTATIONS'], 'body-executor')
    subjects = [('positive', original)] + [
        (name, apply(original, edits, 'selfhost/src/check/checker.dawn')) for name, edits in group.items()]
    failure = re.compile(r'^FAIL\s+check/checker :: ' + re.escape(owner) +
                         r'\n\s+assertion failed:', re.M)
    with tempfile.TemporaryDirectory(prefix='dawn-body-executor-') as temp:
        def run_subject(slot_root, item):
            name, source = item
            target = slot_root / 'selfhost/src/check/checker.dawn'
            try:
                target.write_text(source)
                status, output = run('test', target)
                if name == 'positive':
                    if status or 'test(s) passed' not in output:
                        raise RuntimeError('Positive failed\n' + output)
                elif not status or not failure.search(output) or re.search(r'^error:', output, re.M):
                    raise RuntimeError(name + ' missed its assertion owner\n' + output)
                return 'OK: body executor ' + name
            finally:
                target.write_text(original)

        for line in run_in_slots(Path(temp), subjects, run_subject):
            print(line, flush=True)
    print(f'OK: {len(subjects) - 1} compiling body executor controls, {time.monotonic() - started:.2f}s')


if __name__ == '__main__':
    main()
