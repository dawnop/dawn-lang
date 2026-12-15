#!/usr/bin/env python3
"""Hold every native SourcePlan producer the site uses to the JVM's, byte for byte.

The site's receipts bind input trees through the SourcePlan input manifest
(`dawn-source-inputs-v1`), and until D12-3 the only comparison of a JVM and a
native producer of that manifest on real projects was one line in the cold
branch of `site/inputs.py prepare`. That branch is what D12-3 removes, and the
native producers left behind (the `site_source_inputs` helper and the native
driver's hidden `__source-inputs`) are compiled from the same
compiler-plan source by the same dawnc, so their agreement with each other is
not independent evidence. The JVM driver is, which is why this comparison
lives in scripts/site-dist-diff.sh, the site's explicit JVM oracle, and not in
production preparation (docs/site-prepare-native-design.md, section 3).

For each project: query the native producers, then the JVM, then the native
producers again. A native answer that changed between its two queries means an
input moved while this ran; that aborts with status 2, never reported as a
producer disagreement. Otherwise every producer must print the JVM's bytes, and
a project the documentation bundle covers must have recorded those same bytes.

The comparison proves it can fail before it is trusted: `selftest` runs it on
stand-in producers and requires a tampered JVM answer, a tampered answer from
each native producer, a tampered bundle record and a moving input to fail, each
for its own reason.

    python3 site/source-plan-oracle.py selftest
    python3 site/source-plan-oracle.py compare --dawn bin/dawn --dawnc DAWNC \\
        [--helper site/build/native/site_source_inputs] [--bundle RECEIPT] [PROJECT...]
"""

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
HEADER = b'dawn-source-inputs-v1\n'


class Moved(Exception):
    """An input changed between two queries of the same producer."""


class Differs(Exception):
    """Two producers, or a producer and a recorded receipt, disagree."""


def default_projects(root):
    packages = sorted(p.parent.relative_to(root).as_posix() for p in (root / 'packages').glob('*/dawn.toml'))
    return ['selfhost', 'site/source-inputs', 'site', *packages]


def run(argv, root, env):
    result = subprocess.run([str(a) for a in argv], cwd=root, env=env, capture_output=True)
    if result.returncode != 0 or not result.stdout.startswith(HEADER):
        raise Differs(f'{argv[0]} failed on {argv[-1]} (exit {result.returncode}): '
                      + result.stderr.decode('utf-8', 'replace')[-1000:])
    return result.stdout


def producers(dawn, dawnc, helper, root):
    env = dict(os.environ)
    # JVM SourcePlan oracle; this leg must never follow the native default.
    env['DAWN_SEED_CHAIN'] = 'jar'
    native_env = dict(os.environ)
    jvm = ('JVM dawn', lambda project: run([dawn, '__source-inputs', '--base', root, project], root, env))
    native = [('native dawnc', lambda project: run([dawnc, '__source-inputs', '--base', root, project],
                                                   root, native_env))]
    if helper is not None:
        native.append(('native site_source_inputs', lambda project: run([helper, root, project], root, native_env)))
    return jvm, native


def first_difference(left, right):
    a, b = left.splitlines(), right.splitlines()
    for index, (x, y) in enumerate(zip(a, b)):
        if x != y:
            return f'line {index + 1}: {x!r} vs {y!r}'
    return f'line {min(len(a), len(b)) + 1}: one manifest ends ({len(a)} vs {len(b)} lines)'


def compare(projects, jvm, native, recorded):
    """recorded: {project: manifest text} from the documentation bundle receipt."""
    for project in projects:
        before = [(name, query(project)) for name, query in native]
        reference = jvm[1](project)
        after = [(name, query(project)) for name, query in native]
        for (name, first), (_, second) in zip(before, after):
            if first != second:
                raise Moved(f'{project}: {name} answered differently before and after the JVM query')
        for name, answer in before:
            if answer != reference:
                raise Differs(f'{project}: {name} differs from {jvm[0]}, {first_difference(reference, answer)}')
        if project in recorded and recorded[project].encode() != reference:
            raise Differs(f'{project}: the documentation bundle recorded a manifest that differs from '
                          f'{jvm[0]}, {first_difference(reference, recorded[project].encode())}')
    return len(projects)


def bundle_records(path):
    if path is None:
        return {}
    receipt = json.loads(Path(path).read_bytes())
    if receipt.get('schema') != 'dawn-doc-bundle-v1':
        raise Differs(f'{path}: unsupported bundle receipt')
    return {item['directory']: item['source_inputs'] for item in receipt['targets']}


# ---- self-test ----

def selftest():
    """Every way the comparison can go wrong must be caught, each for its reason."""
    manifest = 'dawn-source-inputs-v1\nR\tF\tapp/dawn.toml\nR\tT\tapp/src\n'
    tampered = 'dawn-source-inputs-v1\nR\tF\tapp/dawn.toml\n'
    with tempfile.TemporaryDirectory(prefix='source-plan-oracle-') as temporary:
        work = Path(temporary)
        # Stand-in producers: print the manifest named by an environment
        # variable, so each case can tamper with exactly one side.
        def stand_in(name, variable):
            path = work / name
            path.write_text('#!/bin/sh\n'
                            f'count="{work}/{name}.count"\n'
                            'n=$(($(cat "$count" 2>/dev/null || echo 0) + 1)); echo "$n" > "$count"\n'
                            f'if [ "$n" -gt 1 ] && [ -n "${{{variable}_SECOND:-}}" ]; then '
                            f'printf "%s" "${variable}_SECOND"; else printf "%s" "${variable}"; fi\n'
                            f'exit "${{{variable}_EXIT:-0}}"\n')
            path.chmod(0o755)
            return path
        dawn = stand_in('dawn', 'ORACLE_JVM')
        dawnc = stand_in('dawnc', 'ORACLE_DAWNC')
        helper = stand_in('helper', 'ORACLE_HELPER')
        cases = {
            'agreement': ({}, {}, None),
            'tampered JVM answer': ({'ORACLE_JVM': tampered}, {}, Differs),
            'tampered native dawnc answer': ({'ORACLE_DAWNC': tampered}, {}, Differs),
            'tampered helper answer': ({'ORACLE_HELPER': tampered}, {}, Differs),
            'tampered bundle record': ({}, {'app': tampered}, Differs),
            'input moved between queries': ({'ORACLE_DAWNC_SECOND': tampered}, {}, Moved),
            # Every producer agrees on these, so only the failure check can refuse them.
            'producers agree on a non-manifest': (
                {'ORACLE_JVM': 'not a manifest\n', 'ORACLE_DAWNC': 'not a manifest\n',
                 'ORACLE_HELPER': 'not a manifest\n'}, {'app': 'not a manifest\n'}, Differs),
            'producers agree but exit nonzero': (
                {'ORACLE_JVM_EXIT': '3', 'ORACLE_DAWNC_EXIT': '3', 'ORACLE_HELPER_EXIT': '3'}, {}, Differs),
        }
        passed = 0
        saved = dict(os.environ)
        try:
            for label, (variables, record, expected) in cases.items():
                for count in work.glob('*.count'):
                    count.unlink()
                os.environ.update({'ORACLE_JVM': manifest, 'ORACLE_DAWNC': manifest,
                                   'ORACLE_HELPER': manifest})
                for side in ('ORACLE_JVM', 'ORACLE_DAWNC', 'ORACLE_HELPER'):
                    os.environ.pop(side + '_SECOND', None)
                    os.environ.pop(side + '_EXIT', None)
                os.environ.update(variables)
                recorded = {'app': manifest, **record}
                jvm, native = producers(dawn, dawnc, helper, work)
                try:
                    compare(['app'], jvm, native, recorded)
                except (Differs, Moved) as error:
                    if expected is None or type(error) is not expected:
                        raise SystemExit(f'FAIL: oracle self-test {label}: unexpected {error!r}')
                else:
                    if expected is not None:
                        raise SystemExit(f'FAIL: oracle self-test {label}: accepted')
                passed += 1
        finally:
            os.environ.clear()
            os.environ.update(saved)
    print(f'OK: SourcePlan oracle self-test, {passed} cases')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest='command', required=True)
    sub.add_parser('selftest')
    cmp = sub.add_parser('compare')
    cmp.add_argument('--dawn', type=Path, required=True, help='the launcher whose jar chain is the reference')
    cmp.add_argument('--dawnc', type=Path, required=True, help='the prepared native driver')
    cmp.add_argument('--helper', type=Path, help='the site_source_inputs helper, while it exists')
    cmp.add_argument('--bundle', type=Path, help='the documentation bundle receipt to hold to the JVM')
    cmp.add_argument('projects', nargs='*')
    args = parser.parse_args()
    if args.command == 'selftest':
        selftest()
        return 0
    projects = args.projects or default_projects(ROOT)
    jvm, native = producers(args.dawn.absolute(), args.dawnc.absolute(),
                            args.helper.absolute() if args.helper else None, ROOT)
    try:
        count = compare(projects, jvm, native, bundle_records(args.bundle))
    except Moved as error:
        print('ABORT: an input moved while the SourcePlan oracle ran: ' + str(error), file=sys.stderr)
        return 2
    except Differs as error:
        print('FAIL: SourcePlan producers disagree: ' + str(error), file=sys.stderr)
        return 1
    names = ', '.join(name for name, _ in native)
    print(f'OK: {count} SourcePlan input manifest(s) identical on the JVM and {names}'
          + (', and in the bundle receipt' if args.bundle else ''))
    return 0


if __name__ == '__main__':
    sys.exit(main())
