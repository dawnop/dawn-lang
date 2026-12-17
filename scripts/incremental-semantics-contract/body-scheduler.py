#!/usr/bin/env python3
"""Compare the production body scheduler with an independently frozen one.

Keep the reference loop unchanged when production scheduling changes. Negative
controls must compile and differ in the full-product oracle, not merely crash.
"""
import os
import subprocess
import tempfile
import time
from pathlib import Path

from cold import ROOT, HERE, edit, install_probe, java_bin, run, run_in_slots


def main():
    started = time.monotonic()
    original = (ROOT / 'selfhost/src/check/checker.dawn').read_text()
    reference = (HERE / 'reference-body-scheduler.dawn.txt').read_text()
    probe_source = (HERE / 'body-scheduler-tests.dawn.txt').read_text()
    variants = [
        # The scheduler is where a declaration is opened, and opening it is
        # what puts the identifiers its body binds inside it. A scheduler that
        # does not numbers every body in the module's free pool instead, so
        # every symbol id in the module moves.
        ('allocation', 'Entered { cx = enter_decl_owner(entered, path, sp.lo, sp.hi),',
         'Entered { cx = entered,'),
        ('constant-visibility', 'executor.constant(state, owner.cx, d, declared, visible)',
         'executor.constant(state, owner.cx, d, declared, set.empty())'),
        ('method-tag', 'impl_of = imp_key }', 'impl_of = None }'),
        ('default-tag', 'default_of = Some(t) }', 'default_of = None }'),
        ('diagnostic-order', '(state, ModuleBodies { cx = cx1, functions = fns_out, constants = tconsts,',
         '(state, ModuleBodies { cx = Cx { ..cx1, diags = list.reverse(cx1.diags) }, functions = fns_out, constants = tconsts,'),
    ]
    subjects = [('positive', original)] + [(n, edit(original, a, b)) for n, a, b in variants]
    with tempfile.TemporaryDirectory(prefix='dawn-body-scheduler-') as temp:
        base = Path(temp)
        classes = base / 'classes'
        classes.mkdir()
        subprocess.run(['javac', '--release', '21', '-d', str(classes),
                        str(HERE / 'SemanticSnapshot.java'), str(HERE / 'BodySchedulerSnapshot.java')], check=True)
        oracle = base / 'snapshot.jar'
        subprocess.run(['jar', 'cf', str(oracle), '-C', str(classes), '.'], check=True)

        def init_slot(slot_root):
            fixture = install_probe(slot_root, {'reference': probe_source})
            return slot_root, fixture

        def run_subject(ctx, item):
            slot_root, fixture = ctx
            name, source = item
            target = slot_root / 'selfhost/src/check/checker.dawn'
            jar_path = slot_root / 'subject.jar'
            try:
                target.write_text(source + '\n' + reference)
                status, output = run('build', '--cp', oracle, fixture, '-o', jar_path)
                if status:
                    raise RuntimeError(name + ' did not compile\n' + output)
                result = subprocess.run(
                    [java_bin(), '-XX:-UsePerfData', '-XX:TieredStopAtLevel=1',
                     '-Xss64m', '-Xmx2g', '-XX:+UseSerialGC',
                     '-cp', str(oracle) + os.pathsep + str(jar_path),
                     'contract.BodySchedulerSnapshot'],
                    cwd=ROOT, text=True,
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
                if name == 'positive':
                    if result.returncode or 'PASS: frozen body scheduler' not in result.stdout:
                        raise RuntimeError('Positive failed\n' + result.stdout)
                elif not result.returncode or 'FAIL: frozen body scheduler' not in result.stdout:
                    raise RuntimeError(name + ' missed its product comparison\n' + result.stdout)
                return 'OK: frozen body scheduler ' + name
            finally:
                target.write_text(original)
                if jar_path.exists():
                    jar_path.unlink()

        for line in run_in_slots(base, subjects, run_subject, slot_init=init_slot):
            print(line, flush=True)
    print(f'OK: full scheduler products and {len(variants)} compiling controls, {time.monotonic() - started:.2f}s')


if __name__ == '__main__':
    main()
