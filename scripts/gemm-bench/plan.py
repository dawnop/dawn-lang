#!/usr/bin/env python3
"""Expand the preregistered grids into the exact list of programs to record.

Nothing here touches a device. For one architecture it reads
prereg-n2.json and writes, under --out:

  spec.txt   one line per program, in the format `kernels.dawn
             --gemm-candidates` reads
  plan.json  the same programs with the group each belongs to, so the timing
             harness knows what to time and what to check

Groups: S (selection cells), H (validation), D (split-K diagnosis), T (the
K-slab proxy programs of the split-K criterion, bf16 only) and C (the
correctness corpus every candidate must pass before it is timed).
"""
import argparse
import json
import math
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PREREG = Path(__file__).with_name("prereg-n2.json")
KERNELS = ROOT / "scripts/tile-golden/kernels.dawn"
# The six shapes of the N1 device corpus (kernels.dawn f16gemm_shapes).
CORPUS = [(256, 256, 256), (301, 256, 256), (256, 203, 256), (256, 256, 299), (301, 203, 299), (64, 64, 17)]
# The plans before N2: the table the baseline is.
BASELINE = {
    ("sm_90", "bf16"): (128, 128, 64, None, None), ("sm_90", "f16"): (128, 128, 64, None, None),
    ("sm_90", "f32"): (128, 128, 32, None, None),
    ("sm_100", "bf16"): (256, 128, 128, None, 2), ("sm_100", "f16"): (256, 128, 128, None, 2),
    ("sm_100", "f32"): (256, 128, 64, None, 2),
}
GENERIC = (64, 64, 32, None, None)


def candidates(prereg, arch, dtype):
    c = prereg["candidates"]
    if dtype == "f32":
        spec = c["f32_all"]
        groups = [(spec["tiles"], spec["occupancy"], spec["cga"])]
        if arch == "sm_100":
            groups += [(g["tiles"], g["occupancy"], [g["cga"]]) for g in spec["sm100_extra"]]
    elif arch == "sm_86":
        spec = c["bf16_f16_sm86"]
        groups = [(spec["tiles"], spec["occupancy"], spec["cga"])]
    else:
        spec = c["bf16_f16_sm90_sm100"]
        groups = [(spec["tiles"], spec["occupancy"], spec["cga"])]
        groups += [(g["tiles"], g["occupancy"], [g["cga"]]) for g in spec["extra"]]
    out = []
    for tiles, occs, cgas in groups:
        for tm, tn, tk in tiles:
            for occ in occs:
                for cga in cgas:
                    out.append((tm, tn, tk, occ, cga))
    seen, unique = set(), []
    for item in out:
        if item not in seen:
            seen.add(item)
            unique.append(item)
    return unique


def cand_id(c):
    tm, tn, tk, occ, cga = c
    return f"{tm}x{tn}x{tk}o{occ or 0}c{cga or 0}"


def build(arch, prereg):
    programs, n = [], 0

    def add(dtype, cand, group, label, shape, epi):
        nonlocal n
        programs.append(dict(name=f"k{n}", dtype=dtype, cand=cand_id(cand), group=group, label=label,
                             shape=list(shape), epi=epi, plan=list(cand)))
        n += 1

    for dtype in prereg["dtypes"]:
        base = BASELINE.get((arch, dtype), GENERIC)
        cands = candidates(prereg, arch, dtype)
        assert base in cands, f"baseline {base} is not in the {arch} {dtype} grid"
        for cand in cands:
            for label, shape in prereg["shapes"]["select"].items():
                for epi in ("identity", "bias"):
                    add(dtype, cand, "S", label, shape, epi)
            for label, shape in prereg["shapes"]["validate"].items():
                for epi in ("identity", "bias"):
                    add(dtype, cand, "H", label, shape, epi)
            for label, shape in prereg["shapes"]["diagnose"].items():
                add(dtype, cand, "D", label, shape, "identity")
                if dtype == "bf16":
                    m, n_, k = shape
                    for s in prereg["n4"]["split_values"]:
                        add(dtype, cand, "T", f"{label}.s{s}", (s * m, n_, -(-k // s)), "identity")
            tm, tn, tk = cand[:3]
            shapes = list(dict.fromkeys(CORPUS + [(tm - 1, tn - 1, tk - 1), (tm + 1, tn + 1, tk + 1)]))
            for i, shape in enumerate(shapes):
                for epi in ("identity", "bias"):
                    add(dtype, cand, "C", f"C{i}", shape, epi)
    return programs


def spec_lines(programs):
    for p in programs:
        tm, tn, tk, occ, cga = p["plan"]
        yield (f"{p['name']} {p['dtype']} {p['epi']} {p['shape'][0]} {p['shape'][1]} {p['shape'][2]} "
               f"{tm} {tn} {tk} {occ or '-'} {cga or '-'}")


def record(arch, spec, out):
    """Run the real recorder (the JVM toolchain) over the spec."""
    with tempfile.TemporaryDirectory(prefix="gemm-plan-") as work:
        project = Path(work)
        (project / "src").mkdir()
        (project / "src/main.dawn").write_text(KERNELS.read_text())
        (project / "dawn.toml").write_text(
            'schema = 1\nname = "gemm_cand"\n[deps]\n'
            f'tileir = "{ROOT / "packages/tileir"}"\ntileref = "{ROOT / "packages/tileref"}"\n')
        env = dict(os.environ, DAWN_SEED_CHAIN="jar")
        run = subprocess.run([str(ROOT / "bin/dawn"), "run", str(project), "--", "--gemm-candidates", arch, str(spec), str(out)],
                             capture_output=True, text=True, env=env)
    if run.returncode != 0:
        sys.exit(run.stderr[-4000:])
    return run.stdout


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--arch", required=True, choices=["sm_86", "sm_90", "sm_100"])
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--no-record", action="store_true", help="write spec.txt and plan.json only")
    args = ap.parse_args()
    prereg = json.loads(PREREG.read_text())
    programs = build(args.arch, prereg)
    args.out.mkdir(parents=True, exist_ok=True)
    spec = args.out / "spec.txt"
    spec.write_text("\n".join(spec_lines(programs)) + "\n")
    (args.out / "plan.json").write_text(json.dumps(dict(arch=args.arch, programs=programs), indent=0) + "\n")
    print(f"{args.arch}: {len(programs)} programs ({', '.join(f'{g}={sum(p['group']==g for p in programs)}' for g in 'SHDTC')})")
    if not args.no_record:
        (args.out / "tilebc").mkdir(exist_ok=True)
        text = record(args.arch, spec, args.out / "tilebc")
        (args.out / "record.out").write_text(text)
        refused = [l for l in text.splitlines() if l.startswith("refused ")]
        print(f"recorded {sum(l.startswith('tiles ') for l in text.splitlines())}, refused {len(refused)}")


if __name__ == "__main__":
    main()
