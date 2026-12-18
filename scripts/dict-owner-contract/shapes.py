#!/usr/bin/env python3
"""Pin dictionary constructor and slot identity with compiling mutants.

Run the actual lowering test in private subjects. A missing dictionary suffix
and a missing slot suffix are separate defects: the former mislinks the
constructor, while the latter can reuse code that reads another class's fields.
Compilation failures do not count as detecting either defect.

The mutation anchors live in mutate.py beside this script, where
mutation-anchor-preflight.py proves them exactly-once before any build; this
script reads them from there and applies them in memory, still refusing a
drifted one before it copies or builds anything.
"""
import argparse
import os

# JVM CLI regression oracle; keep this consumer independent of the default chain.
os.environ["DAWN_SEED_CHAIN"] = "jar"
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
_SCRIPTS_DIR = str(Path(__file__).resolve().parents[1])
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)

from native_driver_contract import verify_native_dawnc

DAWN = os.environ.get('DAWN_BIN', str(ROOT / 'bin/dawn'))
SUBJECT = 'selfhost/src/ir/lower.dawn'
OWNER = 'dictionary constructors and slots keep their argument shape in either request order'


def strip_java_deps(manifest: Path) -> None:
    lines = []
    skipping = False
    for line in manifest.read_text(encoding='utf-8').splitlines(True):
        stripped = line.strip()
        if stripped.startswith('['):
            skipping = (stripped == '[java-deps]')
        if not skipping:
            lines.append(line)
    manifest.write_text(''.join(lines), encoding='utf-8')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--dawnc', help='verified native dawnc binary (or set DAWNC_BIN)')
    args = parser.parse_args()
    dawnc = None
    dawnc_raw = args.dawnc if args.dawnc is not None else os.environ.get('DAWNC_BIN')
    if dawnc_raw is not None:
        try:
            dawnc, _ = verify_native_dawnc(dawnc_raw)
        except ValueError as err:
            print(f'dict-owner-contract/shapes: {err}', file=sys.stderr)
            raise SystemExit(2)

    started = time.monotonic()
    original = (ROOT / SUBJECT).read_text()
    variants = runpy.run_path(str(Path(__file__).with_name('mutate.py')))['MUTATIONS']
    subjects = [('positive', original)]
    for name, edits in variants.items():
        source = original
        for rel, old, new in edits:
            if rel != SUBJECT or source.count(old) != 1:
                raise RuntimeError(f'{name}: expected one mutation anchor in {SUBJECT}')
            source = source.replace(old, new)
        subjects.append((name, source))
    with tempfile.TemporaryDirectory(prefix='dawn-dictionary-shapes-') as temp:
        root = Path(temp)
        for directory in ('selfhost', 'compiler-plan'):
            shutil.copytree(ROOT / directory, root / directory,
                            ignore=shutil.ignore_patterns('build', '.dawn'))
        (root / 'packages').symlink_to(ROOT / 'packages', target_is_directory=True)
        if dawnc is not None:
            strip_java_deps(root / 'selfhost' / 'dawn.toml')
        for name, source in subjects:
            (root / SUBJECT).write_text(source)
            if dawnc is not None:
                cmd = [dawnc, 'test', '-O0', '--std', str(ROOT / 'std'), str(root / SUBJECT)]
            else:
                cmd = [DAWN, 'test', str(root / SUBJECT)]
            result = subprocess.run(cmd, cwd=ROOT,
                                    text=True, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, timeout=300)
            if name == 'positive':
                valid = result.returncode == 0 and 'test(s) passed' in result.stdout
            else:
                valid = (result.returncode != 0 and re.search(
                    r'^FAIL\s+ir/lower :: ' + re.escape(OWNER) + r'\n\s+assertion failed:',
                    result.stdout, re.M) and not re.search(r'^error:', result.stdout, re.M))
            if not valid:
                raise RuntimeError(f'{name}: did not reach its expected assertion\n{result.stdout}')
            print('OK: dictionary constructor ' + name, flush=True)
    print(f'OK: {len(variants)} compiling dictionary-shape controls, {time.monotonic() - started:.2f}s')


if __name__ == '__main__':
    main()
