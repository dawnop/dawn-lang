#!/usr/bin/env python3
"""Apply one tile-golden mutant's edit to a copy of the repository tree.

    scripts/tile-golden/mutate.py <mutant> <tree-root>

Each operator family owns its literal anchor table under
`scripts/tile-golden/mutants/<family>.py` so adding or editing one family's
mutants only changes that family's layer-2 digest instead of invalidating
all families. This loader merges every shard at import/run time, fails closed
on duplicate keys across shards, and applies the edits to copies of
`packages/tileir/src/*.dawn` and `scripts/tile-golden/kernels.dawn`.
"""

from pathlib import Path
import sys

MUTANTS_DIR = Path(__file__).resolve().parent / "mutants"


def _load_mutations() -> dict:
    merged: dict = {}
    shards = sorted(MUTANTS_DIR.glob("*.py"))
    if not shards:
        raise RuntimeError(f"no mutant shards found under {MUTANTS_DIR}")
    for shard in shards:
        ns: dict = {}
        exec(compile(shard.read_text(encoding="utf-8"), str(shard), "exec"), ns)
        table = ns.get("MUTATIONS")
        if not isinstance(table, dict):
            raise RuntimeError(f"{shard}: missing literal MUTATIONS dict")
        for key, edits in table.items():
            if key in merged:
                raise RuntimeError(f"duplicate mutation key {key!r} in {shard.name}")
            merged[key] = edits
    return merged


MUTATIONS = _load_mutations()


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: mutate.py <mutant> <tree-root>")
    mutation, root = sys.argv[1], Path(sys.argv[2])
    if mutation not in MUTATIONS:
        raise SystemExit(f"unknown mutation: {mutation}")
    for rel, old, new in MUTATIONS[mutation]:
        path = root / rel
        text = path.read_text()
        count = text.count(old)
        if count != 1:
            raise SystemExit(f"{mutation}: mutation anchor in {rel} is not unique "
                             f"({count} matches)")
        path.write_text(text.replace(old, new))


if __name__ == "__main__":
    main()
