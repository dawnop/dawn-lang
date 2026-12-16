#!/usr/bin/env python3
"""Turn the analysed measurements into scripts/flash-config/gemm-measurements.json.

Why this file exists: the measured table must be derived from report.py's verdicts and the
archived check receipts by code, not typed by hand, so that a number in the table can be traced
to a line of raw data. It only reads files; it never touches a card. The Dawn plan tables are
still edited by hand (that is the one place a human decision is wanted), and flash-config's
check.py then holds the edited tables to this evidence.

  evidence.py --prereg-commit <sha> --archive-sha256 <hex> --out gemm-measurements.json \
      --card sm_90=<adopt.json>,<check.json>,<select.json> ... --n4 <n4.json>

The IR digest of each cell is taken from the manifest the Dawn recorder prints for the plan
tables as they are now, so run this after the tables were edited.
"""
import argparse
import hashlib
import json
import math
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "scripts/flash-config"))
sys.path.insert(0, str(HERE))
import check as flash_check  # noqa: E402
import plan as plan_mod  # noqa: E402

S4 = (4097, 4095)


def parse_cand(cand):
    shape, rest = cand.split("o")
    tm, tn, tk = (int(x) for x in shape.split("x"))
    occ, cga = rest.split("c")
    return dict(tm=tm, tn=tn, tk=tk, occupancy=int(occ) or None, cga=int(cga) or None)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--prereg-commit", required=True)
    ap.add_argument("--archive-sha256", required=True)
    ap.add_argument("--archive-name", required=True)
    ap.add_argument("--card", action="append", required=True)
    ap.add_argument("--n4", required=True)
    ap.add_argument("--cublas", required=True, help="a time-confirm.json holding the comparator flags")
    ap.add_argument("--manifest", help="config manifest text; default: run the Dawn recorder")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    records = (flash_check.parse_manifest(Path(args.manifest).read_text()) if args.manifest
               else flash_check.manifest(flash_check.KERNELS.read_text()))
    ir = {r["key"]: hashlib.sha256(r["ir"].encode()).hexdigest() for r in records if r["key"][0] == "gemm"}
    flags = json.loads(Path(args.cublas).read_text())["cublas_flags"]
    cells = []
    for spec in args.card:
        arch, files = spec.split("=", 1)
        adopt_p, check_p, select_p = files.split(",")
        adopt = json.loads(Path(adopt_p).read_text())["dtypes"]
        check = json.loads(Path(check_p).read_text())["fingerprints"]
        select = json.loads(Path(select_p).read_text())["dtypes"]
        for dtype in ("bf16", "f16", "f32"):
            v, sel = adopt[dtype], select[dtype]
            base = plan_mod.BASELINE.get((arch, dtype), plan_mod.GENERIC)
            baseline = dict(tm=base[0], tn=base[1], tk=base[2], occupancy=base[3], cga=base[4])
            adopted = bool(v["adopt"])
            chosen = v["winner"] if adopted else v["baseline"]
            plan = parse_cand(chosen)
            incomplete = any("incomplete" in w or "only" in w for w in v["why"]) and any(
                "only" in w for w in v["why"])
            decision = "adopted" if adopted else ("no_decision" if incomplete else "kept")
            fp = check[f"{dtype}:{chosen}"]
            sass = fp["sass"] or {}
            mma = sass.get("hmma", 0) + sass.get("hgmma", 0) + sass.get("utc_mma", 0)
            if dtype == "f32":
                fingerprint = dict(tf32_mma=False if mma == 0 else True,
                                   f32_inputs_widened=False if mma == 0 and sass.get("ffma", 0) > 0 else True,
                                   ffma=sass.get("ffma"), tool=sass.get("tool"))
            else:
                fingerprint = dict(tensor_core_mma=mma > 0, hmma=sass.get("hmma"), hgmma=sass.get("hgmma"),
                                   utc_mma=sass.get("utc_mma"), tma=sass.get("tma"), tool=sass.get("tool"))
            a3 = list((v.get("a3_upper") or {}).values())
            credited = v.get("credited") or {}
            confirm = dict(rounds=v.get("rounds", 0), process="fresh", geomean_speedup=v.get("a1_geomean"),
                           ci95_lower=v.get("a2_lower"), worst_cell_slowdown_ci95_upper=max(a3) if a3 else None,
                           gain_over_3_mad=bool(credited) and all(abs(x) > 0 for x in credited.values()),
                           why=v["why"], challenger=v["winner"])
            row = next((r for r in sel["ranking"] if r["cand"] == chosen), None)
            cells.append(dict(
                arch=arch, dtype=dtype, decision=decision, plan=plan, baseline=baseline,
                ir_sha256=ir[("gemm", arch, dtype)] if ("gemm", arch, dtype) in ir else None,
                cubin_sha256=fp["cubin_sha256"],
                grid_s4=[-(-S4[0] // plan["tm"]), -(-S4[1] // plan["tn"])],
                fingerprint=fingerprint,
                resources=dict(local_size_bytes=fp["local"], regs=fp["regs"], shared_bytes=fp["shared"],
                               max_threads=fp["max_threads"], occupancy=fp["occupancy"]),
                selection=dict(winner=sel["winner"], runner_up=sel["runner_up"],
                               chosen_worst_slowdown=row["worst"] if row else None,
                               chosen_geomean_slowdown=row["geomean"] if row else None),
                confirm=confirm))
    n4 = json.loads(Path(args.n4).read_text())
    out = dict(
        schema=2, phase="measured", tileiras="13.5.37", prereg_commit=args.prereg_commit,
        note="N2 plan evidence measured on three cards; every cell is adopted, kept or no_decision.",
        archive=dict(name=args.archive_name, sha256=args.archive_sha256),
        cublas=dict(allow_tf32=flags["allow_tf32"],
                    allow_bf16_reduced_precision_reduction=flags["allow_bf16_reduced_precision_reduction"],
                    allow_fp16_reduced_precision_reduction=flags["allow_fp16_reduced_precision_reduction"],
                    fp32_emulation="off" if flags["fp32_emulation"] in ("0", None) else flags["fp32_emulation"]),
        cells=sorted(cells, key=lambda c: (c["arch"], c["dtype"])),
        n4=dict(verdict=n4["verdict"], criteria=n4["criteria"]))
    Path(args.out).write_text(json.dumps(out, indent=1) + "\n")
    print(f"wrote {args.out}: " + ", ".join(f"{c['arch']}/{c['dtype']}={c['decision']}" for c in out["cells"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
