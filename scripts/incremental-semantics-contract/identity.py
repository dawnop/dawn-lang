#!/usr/bin/env python3
"""Require declaration identity admission to survive compiling negative controls.

The private subject keeps its parser and declaration index together; only
production identity admission changes, never the owning test assertions.
The mutants are the identity group of mutate.py, where the preflight proves
their anchors before any build; each section below takes the ones that edit
its files, in registry order.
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
    parser.add_argument("--dawnc", default=None,
                        help="native ELF dawnc binary for zero-Java execution")
    args = parser.parse_args()
    dawnc = args.dawnc if args.dawnc is not None else (os.environ.get("DAWNC_BIN", "") or None)
    if dawnc is not None:
        try:
            configure_native_dawnc(dawnc)
        except ValueError as exc:
            print("identity: " + str(exc), file=sys.stderr)
            raise SystemExit(2)
    started = time.monotonic()
    id_path = "selfhost/src/check/identity.dawn"
    lower_path = "selfhost/src/ir/lower.dawn"
    cx_path = "selfhost/src/check/cx.dawn"
    driver_path = "selfhost/src/driver/analyze.dawn"
    std_path = "selfhost/src/driver/stdlib.dawn"
    passes_path = "selfhost/src/check/passes.dawn"

    all_originals = {
        path: (ROOT / path).read_text()
        for path in (id_path, lower_path, cx_path, driver_path, std_path, passes_path)
    }
    group = owned(runpy.run_path(str(HERE / "mutate.py"))["MUTATIONS"], "identity")

    def section(*paths):
        return [(name, edits) for name, edits in group.items() if edits[0][0] in paths]

    variants = section(id_path)
    lower_variants = section(lower_path)
    cx_variants = section(cx_path)

    carry = "module identity carry keeps exporting owners across header reorder"
    effects = "a consumer names a provider's effect without minting the provider's identity"
    spans = "the program a render reads from carries this revision's declaration spans"
    owners = {"drop-identity-carry": carry, "drop-std-identity-carry": carry,
              "drop-std-identity-step": carry, "drop-render-view": spans, "mint-imported-effect": effects}
    carry_variants = [(name, owners[name], edits[0][0], edits)
                      for name, edits in section(driver_path, std_path, passes_path)]
    if [name for name, *_ in carry_variants] != list(owners):
        raise RuntimeError(f"mutate.py's identity carry mutants are not {list(owners)}")

    total = len(variants) + len(lower_variants) + len(cx_variants) + len(carry_variants)
    if total != len(group):
        raise RuntimeError(f"{len(group) - total} of mutate.py's identity mutants edit no file this harness tests")

    tasks = []
    # Section 1: check/identity.dawn
    id_fail_re = r"^FAIL\s+check/identity :: identity [^\n]*\n\s+assertion failed:"
    for name, source in [("positive", all_originals[id_path])] + [
            (n, apply(all_originals[id_path], e, id_path)) for n, e in variants]:
        tasks.append(("declaration identity", name, id_path, id_path, source, id_fail_re,
                      "Positive identity subject failed\n", name + " did not reach its owning assertion\n"))

    # Section 2: ir/lower.dawn (dense numbering)
    lower_fail_re = r"^FAIL\s+ir/lower :: lowering numbers [^\n]*\n\s+assertion failed:"
    for name, source in [("positive", all_originals[lower_path])] + [
            (n, apply(all_originals[lower_path], e, lower_path)) for n, e in lower_variants]:
        tasks.append(("dense numbering", name, lower_path, lower_path, source, lower_fail_re,
                      "Positive densify subject failed\n", name + " did not reach its owning assertion\n"))

    # Section 3: check/cx.dawn (derived identity minting)
    cx_fail_re = (
        r"^FAIL\s+check/cx :: (a minted id|two declarations|identifiers are numbered|the free pool) "
        r"[^\n]*\n\s+assertion failed:"
    )
    for name, source in [("positive", all_originals[cx_path])] + [
            (n, apply(all_originals[cx_path], e, cx_path)) for n, e in cx_variants]:
        tasks.append(("derived identity", name, cx_path, cx_path, source, cx_fail_re,
                      "Positive mint subject failed\n", name + " did not reach its owning assertion\n"))

    # Section 4: identity carry across driver/analyze, driver/stdlib, check/passes
    carry_subjects = [("positive", carry, driver_path, all_originals[driver_path])] + [
        (name, owner, path, apply(all_originals[path], edits, path))
        for name, owner, path, edits in carry_variants]
    for name, owner, path, source in carry_subjects:
        carry_fail_re = r"^FAIL\s+driver/analyze :: " + re.escape(owner) + r"[^\n]*\n\s+assertion failed:"
        tasks.append(("identity carry", name, path, driver_path, source, carry_fail_re,
                      name + " did not satisfy its owning contract\n",
                      name + " did not satisfy its owning contract\n"))

    with tempfile.TemporaryDirectory(prefix="dawn-declaration-identity-") as temp:
        prev_cc_cache = os.environ.get("DAWN_CC_CACHE_DIR")
        set_cc_cache = False
        if dawnc is not None and not prev_cc_cache:
            os.environ["DAWN_CC_CACHE_DIR"] = str(Path(temp) / "cc-cache")
            set_cc_cache = True
        try:
            def run_task(slot_root, item):
                _idx, label, name, edit_path, test_path, source, fail_re, pos_err, mut_err = item
                target = slot_root / edit_path
                try:
                    target.write_text(source)
                    if dawnc is not None:
                        # Light targets (identity/lower/cx) are compile-bound and run
                        # fastest at -O0; driver/analyze runs 547 full-compiler tests
                        # where -O2 execution beats -O0 by >2x while sharing cached .o files.
                        opt = "-O2" if test_path == driver_path else "-O0"
                        status, output = run("test", opt, slot_root / test_path, timeout=600)
                    else:
                        status, output = run("test", slot_root / test_path, timeout=600)
                    if name == "positive":
                        if status:
                            raise RuntimeError(pos_err + output)
                    elif not status or not re.search(fail_re, output, re.M):
                        raise RuntimeError(mut_err + output)
                    return f"OK: {label} {name}"
                finally:
                    target.write_text(all_originals[edit_path])

            indexed = [(idx, *task) for idx, task in enumerate(tasks)]
            if dawnc is not None:
                # LPT + cache-warm schedule: start driver/analyze positive first on
                # slot 0 so its -O2 .o cache populates while the other slots finish
                # the 30 fast -O0 targets (positives before mutants), then all slots
                # run the 5 driver/analyze mutants against the warm -O2 .o cache.
                driver_pos = [it for it in indexed if it[4] == driver_path and it[2] == "positive"]
                driver_mut = [it for it in indexed if it[4] == driver_path and it[2] != "positive"]
                fast_pos = [it for it in indexed if it[4] != driver_path and it[2] == "positive"]
                fast_mut = [it for it in indexed if it[4] != driver_path and it[2] != "positive"]
                scheduled = driver_pos + fast_pos + fast_mut + driver_mut
            else:
                scheduled = indexed
            raw_lines = run_in_slots(Path(temp), scheduled, run_task)
            ordered = [None] * len(tasks)
            for item, line in zip(scheduled, raw_lines):
                ordered[item[0]] = line
            for line in ordered:
                print(line, flush=True)
        finally:
            if set_cc_cache:
                os.environ.pop("DAWN_CC_CACHE_DIR", None)
    print(f"OK: declaration identity and {total} compiling mutants, "
          f"{time.monotonic() - started:.2f}s")


if __name__ == "__main__":
    main()
