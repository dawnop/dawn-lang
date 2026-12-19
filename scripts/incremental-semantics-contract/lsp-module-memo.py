#!/usr/bin/env python3
"""Prove that the LSP's answers come from the real producers.

The workspace cache mutants show that the analysis owner is the thing the
server commits and discards, and the parse mutants that the parses a load
reuses (and the line starts that ride on them) are the previous load's and
only for unchanged text; the resolver
mutant shows that a query's
positions are the ones the scheduler resolved against the declaration a body
was checked in. The owning tests use in-memory Fs/Env and can also run in the
native suite. Protocol-only comparisons would accept a server that silently
always checks.

`--shards N --shard I` selects subjects by index modulo N. With `--plan`,
it selects complete named subjects from the checked-in cost plan instead.
The no-flag invocation remains the positive and every mutant in registry
order. Each subject is one whole `dawn check` plus `dawn test`, including
its state sequences. The positive runs once across the selectors. A receipt
is written only after every selected subject passes its existing oracle;
lsp_memo_coverage.py accepts global coverage only after their full union.
A positive-less shard keeps what module-memo.py's shard note lists:
every anchor is applied before anything is built, every mutant must compile,
and a mutant counts only when its owning assertion is the failure. That the
assertions are not stuck on FAIL is a property of the tree, shown once per
run by the positive's selector over the same commit.
"""
import argparse
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from cold import HERE, ROOT, apply, configure_native_dawnc, detect_heavy_jobs, owned, run, run_in_slots
from lsp_memo_coverage import PLAN, read_plan, record

CACHE = ("lsp/server", "workspace commits its module memo with its Program and drops it on conflict")
RESOLVER = ("lsp/server", "a handler state cell answers at every spelling of it")
PARSES = ("driver/analyze", "a reusing load parses only the files whose text changed")
SOURCE = ("contract/source_snapshot", "source snapshots reject another revision before consuming code points or line starts")
POSITIONS = ("lsp/server", "source snapshots preserve cold diagnostics positions and full and range tokens across revisions")

SERVER = "selfhost/src/lsp/server.dawn"
CHECKER = "selfhost/src/check/checker.dawn"
ANALYZE = "selfhost/src/driver/analyze.dawn"


def owner_line(verdict, owner):
    module, name = owner
    return r"^" + verdict + r"\s+" + re.escape(module) + " :: " + re.escape(name)


def check_cli():
    """Exercise the shard flags and the current partitions without a compiler."""
    group = owned(runpy.run_path(str(HERE / "mutate.py"))["MUTATIONS"], "lsp-module-memo")
    subjects = len(group) + 1
    empty_shards, empty_index = str(subjects + 1), str(subjects)
    cases = [
        (['--shards', '0'], 2, 'require --shards >= 1'),
        (['--shards', '2', '--shard', '-1'], 2, 'require --shards >= 1'),
        (['--shards', '2', '--shard', '2'], 2, 'require --shards >= 1'),
        (['--shards', empty_shards, '--shard', empty_index], 2, 'the selected shard has no mutants'),
        (['--shards', empty_shards, '--check-shards'], 2, 'every shard must contain a mutant'),
    ]
    for count in [1, 2]:
        cases.append((['--shards', str(count), '--check-shards'], 0, 'unique subjects; disjoint shard sizes'))
    cases.append((['--shards', '3', '--plan', str(PLAN), '--check-shards'],
                  0, 'unique subjects; disjoint shard sizes'))
    cases.append((['--shards', '2', '--plan', str(PLAN), '--check-shards'],
                  2, 'plan shard count disagrees'))
    for args, expected, message in cases:
        result = subprocess.run([sys.executable, __file__, *args], text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if result.returncode != expected or message not in result.stdout:
            raise RuntimeError(f'CLI contract failed for {args}: {result.stdout}')
    print(f'OK: lsp module memo shard CLI contracts ({len(cases)} cases)')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--shards', type=int, default=1)
    parser.add_argument('--shard', type=int, default=0)
    parser.add_argument('--plan', type=Path,
                        help='select complete named subjects from a stable cost plan')
    parser.add_argument('--check-shards', action='store_true',
                        help='validate mutation anchors and complete disjoint shard coverage without compiling')
    parser.add_argument('--self-test', action='store_true', help='check the shard flags without compiling')
    parser.add_argument('--dawnc', default=None,
                        help='native ELF dawnc binary for zero-Java execution')
    args = parser.parse_args()
    dawnc_arg = args.dawnc
    if dawnc_arg is None and not args.self_test and not args.check_shards:
        dawnc_arg = os.environ.get('DAWNC_BIN', '') or None
    native_dawnc = None
    if dawnc_arg is not None:
        try:
            native_dawnc = configure_native_dawnc(dawnc_arg)
        except ValueError as exc:
            print('lsp-module-memo: ' + str(exc), file=sys.stderr)
            raise SystemExit(2)
    if args.self_test:
        check_cli()
        return
    if args.shards < 1 or not 0 <= args.shard < args.shards:
        parser.error('require --shards >= 1 and 0 <= --shard < --shards')
    if os.environ.get('LSP_MEMO_COVERAGE_DIR') and not args.plan:
        parser.error('coverage receipts require --plan')
    start = time.monotonic()
    paths = (SERVER, CHECKER, ANALYZE)
    originals = {path: (ROOT / path).read_text() for path in paths}
    # The mutants are the lsp-module-memo group of mutate.py, where the
    # preflight proves their anchors before any build; this is what each
    # one's failure must be owned by.
    owners = {"drop-session": CACHE, "bypass-cache": CACHE, "keep-conflict-cache": CACHE,
              "drop-parses": CACHE, "stale-parse": PARSES, "stale-line-starts": PARSES,
              "wrong-source-revision": SOURCE, "stale-source-code-points": POSITIONS,
              "stale-source-line-starts": POSITIONS,
              "resolver-drops-the-declaration": RESOLVER}
    group = owned(runpy.run_path(str(HERE / "mutate.py"))["MUTATIONS"], "lsp-module-memo")
    if list(group) != list(owners):
        raise RuntimeError(f"mutate.py's lsp-module-memo group is {list(group)}, not {list(owners)}")
    variants = [(name, owners[name], edits[0][0], edits) for name, edits in group.items()]
    subjects = [("positive", CACHE, SERVER, originals[SERVER])] + [
        (name, owner, path, apply(originals[path], edits, path)) for name, owner, path, edits in variants]
    # Every anchor was applied just above, in every shard, before the deal:
    # a drifted anchor is refused whichever shard runs.
    names = [name for name, _, _, _ in subjects]
    if len(set(names)) != len(names):
        raise RuntimeError('Duplicate LSP module memo subject identity')
    try:
        partitions = (read_plan(args.plan, names, args.shards) if args.plan else
                      [names[index::args.shards] for index in range(args.shards)])
    except (ValueError, TypeError) as error:
        parser.error(str(error))
    mutants_in = [[name for name in partition if name != "positive"] for partition in partitions]
    if args.check_shards and not all(mutants_in):
        parser.error('every shard must contain a mutant')
    if not mutants_in[args.shard]:
        parser.error('the selected shard has no mutants')
    if args.check_shards:
        covered = [name for partition in partitions for name in partition]
        if len(covered) != len(names) or set(covered) != set(names):
            raise RuntimeError('Shard coverage is incomplete or duplicated')
        print(f'OK: {len(names)} unique subjects; disjoint shard sizes ' +
              ', '.join(str(len(partition)) for partition in partitions))
        return
    by_name = {subject[0]: subject for subject in subjects}
    subjects = [by_name[name] for name in partitions[args.shard]]
    with tempfile.TemporaryDirectory(prefix="dawn-lsp-module-memo-") as temp:
        base = Path(temp)
        # Run the lightweight single-JVM `check` legs first across the full
        # worker pool, then run the multi-JVM `dawn test selfhost` legs with
        # the bounded heavy-job cap (reusing the same slot trees) so 4-vCPU
        # runners never run 8 concurrent JVMs into the 300s timeout.
        check_tasks = [(idx, name, owner, path, source) for idx, (name, owner, path, source) in enumerate(subjects)]

        def run_check(slot_root, item):
            idx, _name, _owner, path, source = item
            try:
                (slot_root / path).write_text(source)
                if native_dawnc is not None:
                    for entry in ("selfhost/src/nmain.dawn", "selfhost/src/contract/source_snapshot.dawn"):
                        status, output = run("check", slot_root / entry)
                        if status:
                            return idx, status, output
                    return idx, 0, ""
                target = slot_root / "selfhost"
                status, output = run("check", target)
                return idx, status, output
            finally:
                (slot_root / path).write_text(originals[path])

        check_by_idx = {}
        for idx, status, output in run_in_slots(base, check_tasks, run_check):
            check_by_idx[idx] = (status, output)

        for idx, (name, _owner, _path, _source) in enumerate(subjects):
            check_status, check_out = check_by_idx[idx]
            if check_status:
                raise RuntimeError(f"{name} did not compile\n{check_out}")

        def run_test(slot_root, item):
            idx, name, owner, path, source = item
            try:
                (slot_root / path).write_text(source)
                if native_dawnc is not None:
                    if name == "positive":
                        mods = ("lsp/server", "driver/analyze", "contract/source_snapshot")
                        parts = []
                        rc = 0
                        for mod in mods:
                            st, out = run("test", slot_root / "selfhost/src" / (mod + ".dawn"), timeout=600)
                            parts.append(out)
                            if st:
                                rc = st
                        return idx, rc, "\n".join(parts)
                    mod = owner[0]
                    status, output = run("test", slot_root / "selfhost/src" / (mod + ".dawn"), timeout=600)
                    return idx, status, output
                target = slot_root / "selfhost"
                status, output = run("test", target, tiered_c1=False)
                return idx, status, output
            finally:
                (slot_root / path).write_text(originals[path])

        test_by_idx = {}
        test_jobs = None if native_dawnc is not None else detect_heavy_jobs(len(subjects))
        for idx, status, output in run_in_slots(
                base, check_tasks, run_test, jobs=test_jobs):
            test_by_idx[idx] = (status, output)

        for idx, (name, owner, _path, _source) in enumerate(subjects):
            status, output = test_by_idx[idx]
            if name == "positive":
                if status or not all(re.search(owner_line("PASS", each), output, re.M)
                                     for each in (CACHE, RESOLVER, PARSES, SOURCE, POSITIONS)):
                    raise RuntimeError(f"positive failed\n{output}")
            elif not status or not re.search(
                    owner_line("FAIL", owner) + r"\n\s+assertion failed:", output, re.M):
                raise RuntimeError(f"{name} missed the owning assertion\n{output}")
            print(f"OK: lsp module memo, parses and resolver {name}", flush=True)
    if directory := os.environ.get('LSP_MEMO_COVERAGE_DIR'):
        record(Path(directory), args.shard, args.shards,
               [name for name, _, _, _ in subjects], args.plan)
    if args.shards == 1:
        print(f"OK: {len(variants)} compiling LSP session, parse and resolver mutants; elapsed={time.monotonic()-start:.2f}s")
        return
    mutants = sum(1 for name, _, _, _ in subjects if name != "positive")
    print(f"OK: {mutants} of {len(variants)} compiling LSP session, parse and resolver mutants, "
          f"shard {args.shard}/{args.shards}, "
          f"{'with' if 'positive' in partitions[args.shard] else 'without'} the positive; elapsed={time.monotonic()-start:.2f}s")


if __name__ == "__main__":
    main()
