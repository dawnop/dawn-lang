#!/usr/bin/env python3
"""Compare warm sessions with the frozen cold loop and prove real cache hits.

The session reuses a module's step when its input and what it read of the
carry it enters with are unchanged (docs/lsp-module-memo-design.md): the
surfaces its `use` lines name, the program-wide impl table, and the intern
table for digest collisions. The mutants below each weaken one part of that
rule, the early cutoff that lets an edited module's importers keep their steps
(and the order and grafted tables its export surface is compared by), the
position view rebuilt around reused steps, or the export surface the
comparison reads. Each mutation is built
before either owning assertion is evaluated. Runtime linkage errors and
timeouts never substitute for a cache-contract failure.

`--shards N --shard I` splits the engine mutants by index modulo N.
The no-flag invocation is unchanged:
one positive subject and all engine mutants, in the order of its group in mutate.py.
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

from cold import ROOT, HERE, OWNER, apply, detect_heavy_jobs, edit, install_probe, java_bin, owned, run, run_in_slots


def owning_assertion(output):
    return bool(re.search(
        r"^FAIL\s+contract/module_memo :: module memo [^\n]*\n\s+assertion failed:", output, re.M))


def check_cli():
    """Exercise actual CLI parsing and current-source partitions without a compiler."""
    cases = [
        (['--shards', '0'], 2, 'require --shards >= 1'),
        (['--shards', '2', '--shard', '-1'], 2, 'require --shards >= 1'),
        (['--shards', '2', '--shard', '2'], 2, 'require --shards >= 1'),
        (['--shards', '30', '--shard', '29'], 2, 'selected shard has no engine mutants'),
        (['--shards', '30', '--check-shards'], 2, 'every shard must contain engine mutants'),
    ]
    for count in [1, 2, 3]:
        cases.append((['--shards', str(count), '--check-shards'], 0, 'unique mutants; disjoint shard sizes'))
    for args, expected, message in cases:
        result = subprocess.run([sys.executable, __file__, *args], text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if result.returncode != expected or message not in result.stdout:
            raise RuntimeError(f'CLI contract failed for {args}: {result.stdout}')
    print(f'OK: module memo shard CLI contracts ({len(cases)} cases)')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--shards', type=int, default=1)
    parser.add_argument('--shard', type=int, default=0)
    parser.add_argument('--check-shards', action='store_true',
                        help='validate mutation anchors and complete disjoint shard coverage without compiling')
    parser.add_argument('--self-test', action='store_true', help='check shard CLI contracts without compiling')
    args = parser.parse_args()
    if args.self_test:
        check_cli()
        return
    if args.shards < 1 or not 0 <= args.shard < args.shards:
        parser.error('require --shards >= 1 and 0 <= --shard < --shards')
    started = time.monotonic()
    assert owning_assertion("FAIL  contract/module_memo :: module memo control\n      assertion failed: expected hit\n")
    assert not owning_assertion("FAIL  contract/module_memo :: module memo control\n      NoSuchMethodError\n")
    assert not owning_assertion("FAIL  elsewhere :: module memo control\n      assertion failed: x\n")
    reference = (HERE / "reference-tests.dawn.txt").read_text()
    reference = edit(reference, "use std/io\n",
                     "use std/io\nuse driver/incremental\n")
    # both calls below are replaced, and an import nothing uses is an error
    reference = edit(reference, "LocDiag, analyze_program, analyze_reference}",
                     "LocDiag, analyze_reference}")
    reference = edit(reference, "    for loaded in cases {\n      for opts in [ct_default(), ct_fuel(0)] {",
                     "    for opts in [ct_default(), ct_fuel(0)] {\n"
                     "      var owner = incremental.new(std, opts, jsig_refused(), 100)\n"
                     "      for loaded in cases {")
    reference = edit(reference,
                     "        let current = analyze_program(loaded, std, opts, jsig_refused())",
                     "        let first = incremental.analyze(owner, loaded)\n"
                     "        let warm = incremental.analyze(first.session, loaded)\n"
                     "        owner = warm.session\n"
                     "        let current = warm.program")
    reference = edit(reference,
                     "    let current = analyze_program(loaded, std, ct_default(), jsig_refused())",
                     "    let owner = incremental.new(std, ct_default(), jsig_refused(), 100)\n"
                     "    let first = incremental.analyze(owner, loaded)\n"
                     "    let current = incremental.analyze(first.session, loaded).program")
    engine = "selfhost/src/driver/incremental.dawn"
    checker = "selfhost/src/check/checker.dawn"
    originals = {path: (ROOT / path).read_text() for path in (engine, checker)}
    # The engine mutants are the module-memo group of mutate.py, where the
    # preflight proves their anchors before any build; their order there is
    # the shard assignment below.
    group = owned(runpy.run_path(str(HERE / "mutate.py"))["MUTATIONS"], "module-memo")
    variants = [(name, edits[0][0], edits) for name, edits in group.items()]
    # Every anchor is applied in every shard, before anything is built. The edits
    # are string replacements and cost nothing, so a shard that builds four
    # mutants still refuses a subject whose anchor has drifted under it, which is
    # the failure this family exists to catch and the one a partial run would
    # otherwise hide until some other shard happened to run.
    mutants = [(name, path, apply(originals[path], edits, path)) for name, path, edits in variants]
    names = [name for name, _, _ in mutants]
    if len(set(names)) != len(names):
        raise RuntimeError('Duplicate engine mutant identity')
    if args.check_shards:
        partitions = [names[index::args.shards] for index in range(args.shards)]
        if any(not partition for partition in partitions):
            parser.error('every shard must contain engine mutants')
        covered = [name for partition in partitions for name in partition]
        if len(covered) != len(names) or set(covered) != set(names):
            raise RuntimeError('Shard coverage is incomplete or duplicated')
        print(f'OK: {len(names)} unique mutants; disjoint shard sizes ' +
              ', '.join(str(len(partition)) for partition in partitions))
        return
    selected = [mutant for index, mutant in enumerate(mutants) if index % args.shards == args.shard]
    if not selected:
        parser.error('the selected shard has no engine mutants')
    # The positive subject runs in shard 0 only, and that is a measurement
    # rather than a preference. The subjects cost the same as each other
    # (24.3 to 24.4s each of shard 0's 122.52s, measured locally at loadavg
    # 3.5 to 4.9 on 2026-09-13, and 67s each under a loaded sweep), so on a
    # runner a subject is prefix's observed 497s over thirteen, about 38s.
    # Rerunning the positive in each shard would take the other two shards
    # from 153s to 191s, and the only two jobs with room for a shard at all
    # sit at 758s and 736s: 949s and 927s, both past the 920s of the longest
    # job in that run and one of them within a second of the 950s pole.
    #
    # What a positive-less shard still has: its own acceptance predicate is
    # self-tested above (a named assertion is accepted, a linkage error and a
    # foreign owner are not), every subject in it must still build or the
    # shard raises, and a mutant that dies any way other than the two named
    # assertions is refused by the `oracle execution failed` branch below
    # rather than counted, so a broken oracle has to be broken into reporting
    # one specific assertion to be invisible. What it does not have is the one
    # thing only an unmutated subject can show, that those assertions are not
    # stuck on FAIL. That is a property of the tree and not of the shard: it is
    # established once per run by shard 0, over the same commit, and a run
    # whose oracle is broken goes red there.
    #
    # 2026-10-19: gates.yml runs six shards, not three (25 mutants at about
    # 56s each on a runner, see the note above incremental-memo-1). The
    # argument is the same with six: shard 0 is two subjects longer than
    # the others, and repeating the positive in each would add five.
    subjects = ([("positive", engine, originals[engine])] if args.shard == 0 else []) + selected
    ref_loop = (HERE / "reference-loop.dawn.txt").read_text()
    with tempfile.TemporaryDirectory(prefix="dawn-module-memo-reference-") as temp:
        base = Path(temp)
        classes = base / "classes"
        classes.mkdir()
        subprocess.run(["javac", "--release", "21", "-d", str(classes),
                        str(HERE / "SemanticSnapshot.java")], check=True)
        oracle = base / "snapshot.jar"
        subprocess.run(["jar", "cf", str(oracle), "-C", str(classes), "."], check=True)

        def init_slot(slot_root):
            fixture = install_probe(slot_root, {"reference": reference})
            driver = slot_root / "selfhost/src/driver/analyze.dawn"
            driver.write_text(driver.read_text() + "\n" + ref_loop)
            return slot_root, fixture

        # Run the single-JVM semantic build+snapshot legs first across the full
        # worker pool, then reuse the initialized slot trees for the multi-JVM
        # `dawn test module_memo.dawn` legs under the bounded heavy-job cap
        # (2 on 4-vCPU runners) with C2 enabled so 4-vCPU runners never crowd
        # 8 concurrent JVMs into the 300s per-leg timeout.
        subject_items = [(idx, name, path, source) for idx, (name, path, source) in enumerate(subjects)]

        def run_semantic(ctx, item):
            slot_root, fixture = ctx
            idx, _name, path, source = item
            leg_started = time.monotonic()
            jar_path = slot_root / "subject.jar"
            try:
                (slot_root / path).write_text(source)
                status, output = run("build", fixture, "-o", jar_path)
                if status:
                    return idx, "build_failed", status, output, time.monotonic() - leg_started
                result = subprocess.run(
                    [java_bin(), "-XX:-UsePerfData", "-XX:TieredStopAtLevel=1",
                     "-Xss64m", "-Xmx2g", "-XX:+UseSerialGC",
                     "-cp", str(oracle) + os.pathsep + str(jar_path),
                     "contract.SemanticSnapshot"],
                    cwd=ROOT, text=True,
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
                return idx, "ok", result.returncode, result.stdout, time.monotonic() - leg_started
            finally:
                (slot_root / path).write_text(originals[path])
                if jar_path.exists():
                    jar_path.unlink()

        def run_counts(slot_root, item):
            idx, _name, path, source = item
            leg_started = time.monotonic()
            try:
                (slot_root / path).write_text(source)
                counts = slot_root / "selfhost/src/contract/module_memo.dawn"
                status, output = run("test", counts, tiered_c1=False)
                return idx, "ok", status, output, time.monotonic() - leg_started
            finally:
                (slot_root / path).write_text(originals[path])

        by_idx = {}
        for idx, phase, rc, out, dt in run_in_slots(base, subject_items, run_semantic, slot_init=init_slot):
            by_idx.setdefault(idx, {})["semantic"] = (phase, rc, out, dt)

        for idx, (name, _path, _source) in enumerate(subjects):
            sem_phase, _sem_rc, sem_out, _sem_dt = by_idx[idx]["semantic"]
            if sem_phase == "build_failed":
                raise RuntimeError(f"{name} did not compile\n{sem_out}")

        count_jobs = detect_heavy_jobs(len(subject_items))
        for idx, phase, rc, out, dt in run_in_slots(base, subject_items, run_counts, jobs=count_jobs):
            by_idx.setdefault(idx, {})["counts"] = (phase, rc, out, dt)

        for idx, (name, _path, _source) in enumerate(subjects):
            sem_phase, sem_rc, sem_out, sem_dt = by_idx[idx]["semantic"]
            _cnt_phase, cnt_rc, cnt_out, cnt_dt = by_idx[idx]["counts"]
            if sem_phase == "build_failed":
                raise RuntimeError(f"{name} did not compile\n{sem_out}")
            semantic_failure = sem_rc and re.search(
                r"^FAIL\s+reference :: " + re.escape(OWNER), sem_out, re.M)
            if sem_rc and not semantic_failure:
                raise RuntimeError(f"{name} oracle execution failed\n{sem_out}")
            count_failure = cnt_rc and owning_assertion(cnt_out)
            if name == "positive":
                if sem_rc or cnt_rc:
                    raise RuntimeError(f"positive failed\n{sem_out}\n{cnt_out}")
            elif not semantic_failure and not count_failure:
                raise RuntimeError(f"{name} missed both owning assertions\n{sem_out}\n{cnt_out}")
            print(f"OK: module memo {name} {sem_dt + cnt_dt:.1f}s", flush=True)
    if args.shards == 1:
        print(f"OK: full-product warm/cold reference and {len(variants)} compiling cache mutants")
        return
    print(f"OK: module memo {len(selected)} of {len(variants)} compiling cache mutants, "
          f"shard {args.shard}/{args.shards}, "
          f"{'with' if args.shard == 0 else 'without'} the warm/cold reference, "
          f"{time.monotonic() - started:.2f}s")


if __name__ == "__main__":
    main()
