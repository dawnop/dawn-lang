#!/usr/bin/env python3
"""Offline analysis of the GEMM plan measurements (selection, adoption, split-K criterion).

Why this file exists, and why it is separate from bench.py: the decision rules of the
preregistration (prereg-n2.json) must be applied by code that never touches a card and
that can be re-run on the archived raw data by anyone. bench.py only produces samples;
every verdict in the measurement table is computed here from raw.jsonl, check.json and
aux-*.json. Like the rest of scripts/gemm-bench it lives outside TILE_PATHS and never
runs in CI.

  report.py select --raw raw.jsonl --check check.json --arch sm_90 --out select.json \
                   [--eligible-out eligible.json]
  report.py adopt  --raw confirm.jsonl --select select.json --check check.json --out adopt.json
  report.py n4     --card sm_90=<confirm.jsonl>,<aux.json>,<adopt.json>,<log>  --card sm_100=...
                   --out n4.json

Only rows that were not flagged disturbed are used, and at most the preregistered number
of rounds per block. Cells whose fastest candidate takes less than the short-kernel limit
are reported but never select, adopt or enter the split-K criterion.
"""
import argparse
import json
import math
import random
import statistics
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
PREREG = json.loads((HERE / "prereg-n2.json").read_text())
SHORT_US = PREREG["timing"]["short_kernel_us"]
S_CELLS = [(label, epi) for label in PREREG["shapes"]["select"] for epi in ("identity", "bias")]
H_CELLS = [(label, epi) for label in ("H1", "H3") for epi in ("identity", "bias")]
BOOT = 20000
SEED = 20261216


# ------------------------------------------------------------------- loading
def load(raw_path, rounds):
    """-> {(dtype, group, label, epi): {"shape": ..., "rounds": [row, ...]}} with valid rounds only."""
    blocks = {}
    for line in Path(raw_path).read_text().splitlines():
        if not line.strip():
            continue
        row = json.loads(line)
        if row.get("disturbed"):
            continue
        key = (row["dtype"], row["group"], row["label"], row["epi"])
        entry = blocks.setdefault(key, {"shape": row["shape"], "rounds": []})
        if len(entry["rounds"]) < rounds:
            entry["rounds"].append(row)
    return blocks


def medians(entry, cand):
    """Per-round medians of one candidate in one block, or None if some round lacks it."""
    out = []
    for row in entry["rounds"]:
        series = row["series"].get(cand)
        if series is None:
            return None
        out.append(series["median"])
    return out


def candidates_of(entry):
    names = None
    for row in entry["rounds"]:
        here = set(row["series"])
        names = here if names is None else names & here
    return sorted(names or [])


def recheck_clean(blocks, dtype, cand):
    bad = 0
    for key, entry in blocks.items():
        if key[0] != dtype:
            continue
        for row in entry["rounds"]:
            series = row["series"].get(cand)
            if series is not None:
                bad += series.get("recheck", {}).get("envelope_violations", 0)
    return bad == 0


def geomean(xs):
    return math.exp(sum(math.log(x) for x in xs) / len(xs))


def boot_ci(values, stat=statistics.fmean, lo=0.025, hi=0.975):
    """Round-level percentile bootstrap of `stat` over a short list of per-round values."""
    rng = random.Random(SEED)
    n = len(values)
    est = sorted(stat([values[rng.randrange(n)] for _ in range(n)]) for _ in range(BOOT))
    return est[int(lo * BOOT)], est[min(BOOT - 1, int(hi * BOOT))]


def mad(xs):
    m = statistics.median(xs)
    return statistics.median(abs(x - m) for x in xs)


# ------------------------------------------------------------- shared checks
def candidate_state(check, dtype, cand):
    """Everything that can disqualify a candidate before its time is looked at."""
    reasons = []
    exact = check.get("exact", {}).get(f"{dtype}:{cand}")
    if exact is not None and not exact["ok"]:
        reasons.append("failed the exact corpus")
    fp = check.get("fingerprints", {}).get(f"{dtype}:{cand}")
    if fp is not None:
        if fp.get("local", 0) > 0:
            reasons.append(f"local memory {fp['local']} bytes (register spill)")
        sass = fp.get("sass") or {}
        mma = sass.get("hmma", 0) + sass.get("hgmma", 0) + sass.get("utc_mma", 0)
        if dtype in ("bf16", "f16") and sass and mma == 0:
            reasons.append("T5: no tensor core MMA in a 16-bit candidate")
    return reasons


# -------------------------------------------------------------------- select
def cmd_select(args):
    check = json.loads(Path(args.check).read_text()) if args.check else {}
    blocks = load(args.raw, PREREG["timing"]["select_rounds"])
    result = dict(arch=args.arch, dtypes={})
    eligible = {"S": [], "H": [], "D": [], "T": []}
    for dtype in ("bf16", "f16", "f32"):
        cells = {}
        for label, epi in S_CELLS:
            entry = blocks.get((dtype, "S", label, epi))
            if entry is None or not entry["rounds"]:
                continue
            cells[(label, epi)] = entry
        if not cells:
            continue
        names = None
        for entry in cells.values():
            here = set(candidates_of(entry))
            names = here if names is None else names & here
        table = {}
        short = []
        for cell, entry in cells.items():
            table[cell] = {c: statistics.median(medians(entry, c)) for c in names}
            if min(table[cell].values()) < SHORT_US:
                short.append(list(cell))
        used = [c for c in cells if list(c) not in short]
        rank = []
        for cand in sorted(names):
            slow = [table[c][cand] / min(table[c].values()) for c in used]
            state = candidate_state(check, dtype, cand)
            rank.append(dict(cand=cand, worst=max(slow), geomean=geomean(slow), disqualified=state,
                             recheck_clean=recheck_clean(blocks, dtype, cand)))
        ok = [r for r in rank if not r["disqualified"] and r["recheck_clean"]]
        ok.sort(key=lambda r: (round(r["worst"], 6), r["geomean"]))
        baseline = baseline_of(args.arch, dtype)
        result["dtypes"][dtype] = dict(
            baseline=baseline, winner=ok[0]["cand"] if ok else None,
            runner_up=ok[1]["cand"] if len(ok) > 1 else None,
            used_cells=[list(c) for c in used], short_cells=short,
            ranking=sorted(rank, key=lambda r: (r["worst"], r["geomean"])),
            cells={f"{c[0]}.{c[1]}": table[c] for c in used})
        if ok:
            trio = {baseline, ok[0]["cand"]} | ({ok[1]["cand"]} if len(ok) > 1 else set())
            for g in ("S", "H"):
                eligible[g] += [f"{dtype}:{c}" for c in sorted(trio)]
            for g in ("D", "T"):
                eligible[g] += [f"{dtype}:{r['cand']}" for r in rank]
    Path(args.out).write_text(json.dumps(result, indent=1) + "\n")
    if args.eligible_out:
        Path(args.eligible_out).write_text(json.dumps(eligible, indent=1) + "\n")
    for dtype, d in result["dtypes"].items():
        print(f"{args.arch} {dtype}: baseline {d['baseline']}  winner {d['winner']}  runner-up {d['runner_up']}"
              f"  short cells {d['short_cells']}")
    return 0


def baseline_of(arch, dtype):
    sys.path.insert(0, str(HERE))
    import plan  # the plan tables as they were before N2, kept in plan.py
    return plan.cand_id(plan.BASELINE[(arch, dtype)] if (arch, dtype) in plan.BASELINE else plan.GENERIC)


# --------------------------------------------------------------------- adopt
def paired(entry, base, win):
    b, w = medians(entry, base), medians(entry, win)
    if b is None or w is None:
        return None
    return [x / y for x, y in zip(b, w)]  # > 1: the winner is faster


def cmd_adopt(args):
    select = json.loads(Path(args.select).read_text())
    check = json.loads(Path(args.check).read_text()) if args.check else {}
    blocks = load(args.raw, PREREG["timing"]["confirm_rounds"])
    out = dict(arch=select["arch"], dtypes={})
    thr = PREREG["adoption"]
    for dtype, sel in select["dtypes"].items():
        base, win = sel["baseline"], sel["winner"]
        verdict = dict(baseline=base, winner=win, adopt=False, why=[])
        if win is None or win == base:
            verdict["why"].append("the baseline is already the minimax winner" if win == base else "no eligible candidate")
            out["dtypes"][dtype] = verdict
            continue
        ratios, short = {}, []
        for label, epi in S_CELLS + H_CELLS:
            entry = blocks.get((dtype, "S" if label.startswith("S") else "H", label, epi))
            if entry is None:
                continue
            r = paired(entry, base, win)
            if r is None or len(r) < PREREG["timing"]["confirm_rounds"]:
                verdict["why"].append(f"incomplete rounds in {label}.{epi}")
                continue
            if min(medians(entry, base)) < SHORT_US:
                short.append(f"{label}.{epi}")
                continue
            ratios[(label, epi)] = r
        s_used = [c for c in S_CELLS if c in ratios]
        # A4: a counted gain must exceed 3 x the MAD of its paired log-ratios, otherwise it earns nothing.
        credited = {}
        for c, r in ratios.items():
            logs = [math.log(x) for x in r]
            mean = statistics.fmean(logs)
            if mean > 0 and mean <= thr["A4_gain_over_paired_mad_multiple"] * mad(logs):
                credited[c] = [1.0] * len(r)
            else:
                credited[c] = r
        rounds = len(next(iter(ratios.values()))) if ratios else 0
        per_round = [geomean([credited[c][i] for c in s_used]) for i in range(rounds)] if s_used else []
        a1 = geomean(per_round) if per_round else float("nan")
        lo, hi = boot_ci([math.log(x) for x in per_round]) if per_round else (float("nan"),) * 2
        a2 = math.exp(lo) if per_round else float("nan")
        worst_cell = None
        a3_ok = True
        a3 = {}
        for c in ratios:
            if f"{c[0]}" not in thr["A3_cells"]:
                continue
            slow = [1 / x for x in ratios[c]]
            up = math.exp(boot_ci([math.log(x) for x in slow])[1])
            a3[f"{c[0]}.{c[1]}"] = up
            if up > thr["A3_single_cell_slowdown_ci95_upper_max"]:
                a3_ok = False
                worst_cell = worst_cell or f"{c[0]}.{c[1]}"
        state = candidate_state(check, dtype, win)
        a5 = not state and recheck_clean(blocks, dtype, win) and recheck_clean(blocks, dtype, base)
        a = dict(A1=a1 >= thr["A1_geomean_speedup_min"], A2=a2 > thr["A2_paired_ci95_lower_gt"],
                 A3=a3_ok, A5=a5)
        verdict.update(a1_geomean=a1, a2_lower=a2, a3_upper=a3, criteria=a, short_cells=short,
                       credited={f"{c[0]}.{c[1]}": statistics.fmean(map(math.log, r)) for c, r in credited.items()},
                       disqualified=state, rounds=rounds)
        verdict["adopt"] = all(a.values()) and len(s_used) == 8
        if not verdict["adopt"]:
            for k, v in a.items():
                if not v:
                    verdict["why"].append(f"{k} failed")
            if len(s_used) != 8:
                verdict["why"].append(f"only {len(s_used)} of 8 S cells counted")
        out["dtypes"][dtype] = verdict
    Path(args.out).write_text(json.dumps(out, indent=1) + "\n")
    for dtype, v in out["dtypes"].items():
        print(f"{out['arch']} {dtype}: {'ADOPT ' + v['winner'] if v['adopt'] else 'keep ' + str(v['baseline'])}"
              f"  A1={v.get('a1_geomean', float('nan')):.4f} A2lo={v.get('a2_lower', float('nan')):.4f}  {v['why']}")
    return 0


# ------------------------------------------------------------------------ n4
K_DECOMP_MARKERS = ("splitk", "split_k", "reduce", "gemv", "splitKreduce")


def decomposes(names):
    return any(any(m.lower() in n.lower() for m in K_DECOMP_MARKERS) for n in names)


def clock_report(log_text):
    """SM clock summary line printed by the cluster runner: (avg, lock) or None."""
    import re
    lock = re.search(r"lock clocks at (\d+)MHz", log_text)
    avg = re.search(r"SM avg (\d+)\s+min (\d+)\s+max (\d+)", log_text)
    if not (lock and avg):
        return None
    return dict(lock=int(lock.group(1)), avg=int(avg.group(1)), min=int(avg.group(2)), max=int(avg.group(3)))


def cmd_n4(args):
    n4 = PREREG["n4"]
    cards = {}
    for spec in args.card:
        name, files = spec.split("=", 1)
        raw, aux, adopt, log = files.split(",")
        cards[name] = dict(blocks=load(raw, PREREG["timing"]["confirm_rounds"]), aux=json.loads(Path(aux).read_text()),
                           adopt=json.loads(Path(adopt).read_text()), log=Path(log).read_text() if Path(log).exists() else "")
    report = dict(cards={})
    peak = {c: PREREG["cards"][c]["peak_tc_f32acc_tflops"] * 1e12 for c in cards}
    sm = {c: PREREG["cards"][c]["sm_count"] for c in cards}
    shapes = PREREG["shapes"]["diagnose"]
    for card, data in cards.items():
        blocks, aux = data["blocks"], data["aux"]
        verdict = data["adopt"]["dtypes"].get("bf16", {})
        table_cand = verdict["winner"] if verdict.get("adopt") else verdict.get("baseline")
        bw = aux["copy_gbs"]["median"]
        launch = aux.get("launch", {}).get("delta_us")
        s2 = blocks.get(("bf16", "S", "S2", "identity"))
        e_ref = None
        if s2 and table_cand and medians(s2, table_cand):
            e_ref = 2 * 4096 ** 3 / (statistics.median(medians(s2, table_cand)) * 1e-6) / peak[card]
        cells = {}
        for label, (m, n, k) in shapes.items():
            entry = blocks.get(("bf16", "D", label, "identity"))
            if entry is None or not entry["rounds"] or table_cand is None:
                continue
            names = candidates_of(entry)
            med = {c: statistics.median(medians(entry, c)) for c in names}
            exp_cand = min(med, key=med.get)
            t_def = statistics.median(medians(entry, table_cand)) if medians(entry, table_cand) else None
            t_exp = med[exp_cand]
            blas = [row["cublas"]["median"] for row in entry["rounds"] if "cublas" in row]
            kernels = next((row["cublas_kernels"] for row in entry["rounds"] if "cublas_kernels" in row), [])
            t_blas = statistics.median(blas) if blas else None
            tm, tn, _ = (int(x) for x in table_cand.split("o")[0].split("x"))
            blocks_n = -(-m // tm) * -(-n // tn)
            cell = dict(shape=[m, n, k], table_cand=table_cand, t_def_us=t_def, t_exp_us=t_exp, exp_cand=exp_cand,
                        t_blas_us=t_blas, cublas_kernels=kernels, cublas_k_decomposition=decomposes(kernels),
                        blocks=blocks_n, blocks_over_sm=blocks_n / sm[card],
                        E=(2 * m * n * k / (t_def * 1e-6) / peak[card]) if t_def else None, E_ref=e_ref)
            if label in ("D1", "D2", "D3", "D4", "D5", "D6", "D7", "D8"):
                best, allc = None, []
                for s in n4["split_values"]:
                    slab = blocks.get(("bf16", "T", f"{label}.s{s}", "identity"))
                    red = aux["reduction_us"].get(f"{label}.s{s}")
                    if slab is None or not slab["rounds"] or red is None or launch is None:
                        continue
                    sn = candidates_of(slab)
                    sc = min(sn, key=lambda c: statistics.median(medians(slab, c)))
                    t_slab = statistics.median(medians(slab, sc))
                    bytes_b = (m * k + k * n) * 2 + s * m * n * 4
                    t_red = max(red["median"], (s + 1) * m * n * 4 / (bw * 1e3))
                    t_sk = max(t_slab, bytes_b / (bw * 1e3)) + t_red + launch
                    # paired lower bound, one value per round
                    per = []
                    for i in range(min(len(entry["rounds"]), len(slab["rounds"]))):
                        te = entry["rounds"][i]["series"][exp_cand]["median"]
                        ts = slab["rounds"][i]["series"][sc]["median"]
                        tr = red["per_round"][min(i, len(red["per_round"]) - 1)]
                        tl = aux["launch"]["two_us"][min(i, len(aux["launch"]["two_us"]) - 1)] - aux["launch"]["one_us"][min(i, len(aux["launch"]["one_us"]) - 1)]
                        tsk = max(ts, bytes_b / (bw * 1e3)) + max(tr, (s + 1) * m * n * 4 / (bw * 1e3)) + tl
                        per.append(te / tsk)
                    cand = dict(s=s, t_slab_us=t_slab, slab_cand=sc, t_red_us=t_red, bytes=bytes_b, t_sk_us=t_sk,
                                g=t_exp / t_sk, g_lower=math.exp(boot_ci([math.log(x) for x in per])[0]) if per else None,
                                workspace=s * m * n * 4, ab_bytes=(m * k + k * n) * 2)
                    allc.append(cand)
                    if best is None or cand["t_sk_us"] < best["t_sk_us"]:
                        best = cand
                cell["splits"] = allc
                cell["best_split"] = best
                cell["G_sk"] = best["g"] if best else None
            cells[label] = cell
        report["cards"][card] = dict(table_cand=table_cand, copy_gbs=bw, delta_launch_us=launch, E_ref=e_ref,
                                     clock=clock_report(data["log"]), cells=cells)
    # --- criteria
    core = ["D1", "D2", "D3", "D4", "D5", "D6"]
    both = [c for c in ("sm_90", "sm_100") if c in report["cards"]]
    g1_cells = [x for x in core if all(
        x in report["cards"][c]["cells"] and report["cards"][c]["cells"][x].get("E") is not None
        and report["cards"][c]["E_ref"] is not None
        and report["cards"][c]["cells"][x]["E"] <= n4["G1"]["E_over_Eref_max"] * report["cards"][c]["E_ref"]
        and report["cards"][c]["cells"][x]["blocks_over_sm"] < n4["G1"]["blocks_over_sm_max"] for c in both)]
    g1 = len(g1_cells) >= n4["G1"]["min_cells"] and len(both) == 2
    g2_cells = [x for x in g1_cells if all(
        (report["cards"][c]["cells"][x].get("best_split") or {}).get("g", 0) >= n4["G2"]["G_sk_min"]
        and ((report["cards"][c]["cells"][x]["best_split"].get("g_lower") or 0) >= n4["G2"]["paired_ci95_lower_min"])
        and report["cards"][c]["cells"][x]["best_split"]["s"] <= n4["G2"]["s_max"] for c in both)]
    g2 = len(g2_cells) >= n4["G1"]["min_cells"] and len(both) == 2
    g3 = any(all(report["cards"][c]["cells"][x].get("t_blas_us") and
                 report["cards"][c]["cells"][x]["t_exp_us"] / report["cards"][c]["cells"][x]["t_blas_us"] >= n4["G3"]["min_Texp_over_Tblas"]
                 and report["cards"][c]["cells"][x]["cublas_k_decomposition"] for x in g2_cells) and g2_cells for c in both)
    def clock_ok(c):
        # Per-sample data is not archived by the runner. If even the fastest busy sample is below 95%
        # of the lock, every sample is, and the clause fails for certain; otherwise the average stands in.
        k = report["cards"][c]["clock"]
        return bool(k) and k["max"] >= 0.95 * k["lock"] and k["avg"] >= 0.95 * k["lock"]
    g4_clock = all(clock_ok(c) for c in both)
    g4_launch = bool(g2_cells) and all(
        report["cards"][c]["cells"][x]["t_def_us"] >= n4["G4"]["T_def_min_us"]
        and report["cards"][c]["delta_launch_us"] is not None
        and report["cards"][c]["delta_launch_us"] <= n4["G4"]["launch_fraction_max"] * report["cards"][c]["cells"][x]["t_def_us"]
        for c in both for x in g2_cells)
    g4 = g4_launch and g4_clock
    clock_note = {c: report["cards"][c]["clock"] for c in both}
    # Sensitivity only, never the verdict: the preregistered G2 asks for the minimising s <= s_max.
    # This variant asks for any s <= s_max reaching the thresholds.
    def any_small(c, x):
        return any(sp["g"] >= n4["G2"]["G_sk_min"] and (sp["g_lower"] or 0) >= n4["G2"]["paired_ci95_lower_min"]
                   and sp["s"] <= n4["G2"]["s_max"] for sp in report["cards"][c]["cells"][x].get("splits", []))
    g2_alt_cells = [x for x in g1_cells if all(any_small(c, x) for c in both)]
    v1 = len(both) == 2 and all(
        all((report["cards"][c]["cells"][x].get("G_sk") or 0) < 1.2 for x in ["D1", "D2", "D3", "D4", "D5", "D6", "D7", "D8"] if x in report["cards"][c]["cells"])
        for c in both)
    v2 = len(both) == 2 and all(sum(
        1 for x in core if report["cards"][c]["cells"].get(x, {}).get("t_blas_us")
        and report["cards"][c]["cells"][x]["t_exp_us"] / report["cards"][c]["cells"][x]["t_blas_us"] <= 1.25) >= 5 for c in both)
    gap = [x for x in core if len(both) == 2 and all(
        report["cards"][c]["cells"].get(x, {}).get("t_blas_us")
        and report["cards"][c]["cells"][x]["t_exp_us"] / report["cards"][c]["cells"][x]["t_blas_us"] >= 2 for c in both)]
    v3 = bool(gap) and all(not report["cards"][c]["cells"][x]["cublas_k_decomposition"] for c in both for x in gap)
    v4 = False
    for c in both:
        for x in core:
            b = report["cards"][c]["cells"].get(x, {}).get("best_split")
            if b and b["g"] >= 1.5 and b["s"] == 32 and b["workspace"] > b["ab_bytes"]:
                v4 = True
    report["criteria"] = dict(G1=g1, G1_cells=g1_cells, G2=g2, G2_cells=g2_cells, G2_sensitivity_any_s_cells=g2_alt_cells, G3=g3, G4=g4, G4_launch_and_short_kernel=g4_launch, G4_clock_clause=g4_clock, G4_clock=clock_note,
                              V1=v1, V2=v2, V3=v3, V4=v4)
    vetoed = v1 or v2 or v3 or v4
    go = g1 and g2 and g3 and g4
    report["verdict"] = "VETO" if vetoed else "GO" if go else "KEEP"
    Path(args.out).write_text(json.dumps(report, indent=1) + "\n")
    print(json.dumps(report["criteria"], indent=1), "\nverdict:", report["verdict"])
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("select")
    s.add_argument("--raw", required=True)
    s.add_argument("--check")
    s.add_argument("--arch", required=True)
    s.add_argument("--out", required=True)
    s.add_argument("--eligible-out")
    s.set_defaults(fn=cmd_select)
    a = sub.add_parser("adopt")
    a.add_argument("--raw", required=True)
    a.add_argument("--select", required=True)
    a.add_argument("--check")
    a.add_argument("--out", required=True)
    a.set_defaults(fn=cmd_adopt)
    n = sub.add_parser("n4")
    n.add_argument("--card", action="append", required=True)
    n.add_argument("--out", required=True)
    n.set_defaults(fn=cmd_n4)
    args = ap.parse_args()
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
