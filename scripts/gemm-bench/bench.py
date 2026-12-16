#!/usr/bin/env python3
"""Check and time the recorded GEMM candidates on this card.

This file is the timing harness behind docs/gpu-n2-gemm-plan-design.md. It is
deliberately outside `TILE_PATHS` (scripts/tile-gpu-diff/inputs.py) and never
runs in CI: a change here does not change what a device ran, so it must not
invalidate the three device ledgers, and timing on a shared runner would not
reproduce anyway. CI only holds the committed plan tables and the committed
evidence to one another (scripts/flash-config/check.py), as text.

What it does, in order, for the programs scripts/gemm-bench/plan.py recorded:

  assemble     tilebc -> cubin with the pinned tileiras, in parallel, hashing
               both. Timing never starts before every cubin exists.
  check        the correctness corpus (group C) for every candidate: an exact
               integer lattice, compared bit for bit, with sentinel rows below
               the output to catch a masked store that was not. A candidate
               that fails is never timed.
  time         groups S, H, D and T: cold L2 (a buffer of twice the L2 is
               rewritten before every sample, outside the event interval),
               the same uniform random device buffers for every candidate and
               for the comparator, candidate order reshuffled every round from
               a fixed seed, the baseline plan sampled before and after every
               shape block, and a round whose baseline drifted more than 3%
               marked disturbed and repeated (at most twice). After each
               sample series the output is compared with a float64 reference
               under the same envelope the N1 corpus uses, so a fast wrong
               kernel cannot win.

The comparator is cuBLAS through torch with TF32, reduced precision reduction
and FP32 emulation all switched off and the switches written into the output.
Inputs are uniform in [-1, 1) rounded to the dtype, never zero and never a
lattice, because input values move power and therefore frequency.
"""
import argparse
import ctypes
import hashlib
import json
import math
import os
import random
import re
import statistics
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

os.environ.setdefault("CUBLAS_EMULATE_SINGLE_PRECISION", "0")

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from plan import BASELINE, GENERIC, cand_id  # noqa: E402
PREREG = json.loads((HERE / "prereg-n2.json").read_text())
SEED = PREREG["timing"]["data"]["seed"]
U32 = 2.0 ** -24


def baseline_of(arch, dtype):
    """The plan before N2, by the id plan.py gives every candidate."""
    return cand_id(BASELINE.get((arch, dtype), GENERIC))


FUNC_ATTR = dict(max_threads=0, shared=1, const=2, local=3, regs=4)


# ---------------------------------------------------------------- driver API
class Driver:
    def __init__(self):
        self.lib = ctypes.CDLL("libcuda.so.1")

    def call(self, name, *args):
        status = getattr(self.lib, name)(*args)
        if status != 0:
            raise RuntimeError(f"{name} returned {status}")

    def load(self, cubin):
        module = ctypes.c_void_p()
        self.call("cuModuleLoadData", ctypes.byref(module), ctypes.c_char_p(cubin))
        return module

    def function(self, module, name):
        func = ctypes.c_void_p()
        self.call("cuModuleGetFunction", ctypes.byref(func), module, name.encode())
        return func

    def unload(self, module):
        self.call("cuModuleUnload", module)

    def attr(self, func, key):
        value = ctypes.c_int()
        self.call("cuFuncGetAttribute", ctypes.byref(value), FUNC_ATTR[key], func)
        return value.value

    def occupancy(self, func):
        try:
            blocks = ctypes.c_int()
            self.call("cuOccupancyMaxActiveBlocksPerMultiprocessor", ctypes.byref(blocks), func,
                      ctypes.c_int(max(1, self.attr(func, "max_threads"))), ctypes.c_size_t(0))
            return blocks.value
        except RuntimeError:
            return None

    def launch(self, func, grid, stream, ptrs):
        args = (ctypes.c_uint64 * len(ptrs))(*ptrs)
        params = (ctypes.c_void_p * len(ptrs))(*[ctypes.cast(ctypes.byref(args, 8 * i), ctypes.c_void_p) for i in range(len(ptrs))])
        self.call("cuLaunchKernel", func, ctypes.c_uint(grid[0]), ctypes.c_uint(grid[1]), ctypes.c_uint(1),
                  ctypes.c_uint(1), ctypes.c_uint(1), ctypes.c_uint(1), ctypes.c_uint(0), stream, params, None)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


# ------------------------------------------------------------------ assemble
def assemble(plan_dir, out, arch, tileiras, jobs):
    programs = json.loads((plan_dir / "plan.json").read_text())["programs"]
    recorded = {l.split()[1] for l in (plan_dir / "record.out").read_text().splitlines() if l.startswith("tiles ")}
    (out / "cubin").mkdir(parents=True, exist_ok=True)

    def one(p):
        src, dst = plan_dir / "tilebc" / f"{p['name']}.tilebc", out / "cubin" / f"{p['name']}.cubin"
        if not dst.exists():
            run = subprocess.run([tileiras, "--gpu-name", arch, "-o", str(dst), str(src)], capture_output=True, text=True)
            if run.returncode != 0 or "error:" in run.stdout + run.stderr:
                return p["name"], dict(error=(run.stdout + run.stderr).strip()[-300:])
        data = dst.read_bytes()
        if data[:4] != b"\x7fELF":
            return p["name"], dict(error="no ELF cubin")
        return p["name"], dict(tilebc_sha256=sha256(src.read_bytes()), cubin_sha256=sha256(data))

    todo = [p for p in programs if p["name"] in recorded]
    started = time.monotonic()
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        result = dict(pool.map(one, todo))
    refused = sorted(p["name"] for p in programs if p["name"] not in recorded)
    (out / "assembled.json").write_text(json.dumps(dict(
        arch=arch, programs=result, recording_refused=refused), indent=0) + "\n")
    failed = [n for n, r in result.items() if "error" in r]
    print(f"assembled {len(result) - len(failed)} of {len(todo)} programs in {time.monotonic() - started:.0f}s; "
          f"{len(failed)} refused by tileiras, {len(refused)} refused at recording")


# -------------------------------------------------------------- fingerprints
SASS_LINE = re.compile(r"^\s*/\*[0-9a-f]{4}\*/\s+(?:@!?U?P\w+\s+)?([A-Z][A-Z0-9_]*)")


def sass_fingerprint(cubin_path):
    """Instruction families of a cubin, or None where no disassembler exists."""
    for tool in (os.environ.get("CUOBJDUMP", ""), "cuobjdump", "/usr/local/cuda/bin/cuobjdump"):
        if not tool:
            continue
        try:
            run = subprocess.run([tool, "-sass", str(cubin_path)], capture_output=True, text=True, timeout=120)
        except (FileNotFoundError, subprocess.TimeoutExpired):
            continue
        if run.returncode != 0:
            continue
        ops = {}
        for line in run.stdout.splitlines():
            m = SASS_LINE.match(line)
            if m:
                ops[m.group(1)] = ops.get(m.group(1), 0) + 1
        fam = lambda *names: sum(n for k, n in ops.items() if any(k.startswith(x) for x in names))
        return dict(tool=tool, hmma=fam("HMMA"), hgmma=fam("HGMMA"), utc_mma=fam("UTC"), ffma=fam("FFMA"),
                    tma=fam("UTMALDG", "UBLKCP", "UTMASTG"), ldg=fam("LDG"), lds=fam("LDS"),
                    local_load_store=fam("LDL", "STL"), total=sum(ops.values()))
    return None


# ----------------------------------------------------------------- the harness
class Bench:
    def __init__(self, arch, plan_dir, out):
        import torch
        self.torch = torch
        self.arch, self.plan_dir, self.out = arch, plan_dir, out
        torch.cuda.init()
        torch.zeros(1, device="cuda")
        self.drv = Driver()
        self.stream = torch.cuda.Stream()
        self.l2 = torch.cuda.get_device_properties(0).L2_cache_size
        self.flush = torch.empty(2 * self.l2, dtype=torch.uint8, device="cuda")
        self.programs = {p["name"]: p for p in json.loads((plan_dir / "plan.json").read_text())["programs"]}
        self.assembled = json.loads((out / "assembled.json").read_text())["programs"]
        torch.backends.cuda.matmul.allow_tf32 = False
        torch.backends.cuda.matmul.allow_bf16_reduced_precision_reduction = False
        torch.backends.cuda.matmul.allow_fp16_reduced_precision_reduction = False
        torch.set_float32_matmul_precision("highest")
        self.dtypes = dict(bf16=torch.bfloat16, f16=torch.float16, f32=torch.float32)
        self.modules = {}
        self.log = open(out / "raw.jsonl", "a")

    # -- bookkeeping
    def emit(self, **row):
        self.log.write(json.dumps(row) + "\n")
        self.log.flush()

    def function(self, name):
        if name not in self.modules:
            module = self.drv.load((self.out / "cubin" / f"{name}.cubin").read_bytes())
            self.modules[name] = (module, self.drv.function(module, name))
        return self.modules[name][1]

    def release(self, names):
        for name in names:
            if name in self.modules:
                self.drv.unload(self.modules.pop(name)[0])

    def usable(self, name):
        return name in self.assembled and "error" not in self.assembled[name]

    # -- data
    def random(self, dtype, shape, seed):
        t = self.torch
        g = t.Generator(device="cuda")
        g.manual_seed(seed)
        return (t.rand(shape, generator=g, device="cuda", dtype=t.float32) * 2 - 1).to(self.dtypes[dtype])

    @staticmethod
    def mix(i, k):
        return (i * 31 + k * 17 + (i * k) % 7 * 5) % 96 - 48

    def lattice(self, dtype, m, n, k):
        t = self.torch
        i = t.arange(m, device="cuda", dtype=t.int64)[:, None]
        kk = t.arange(k, device="cuda", dtype=t.int64)[None, :]
        a = self.mix(i, kk).to(t.float32) / 16
        kb = t.arange(k, device="cuda", dtype=t.int64)[:, None]
        j = t.arange(n, device="cuda", dtype=t.int64)[None, :]
        b = self.mix(j + 5, kb * 3 + 1).to(t.float32) / 16
        bias = (((t.arange(n, device="cuda", dtype=t.int64) * 37) % 255 - 127).to(t.float32) / 512)[None, :]
        return a.to(self.dtypes[dtype]).contiguous(), b.to(self.dtypes[dtype]).contiguous(), bias.contiguous()

    # -- one launch
    def buffers(self, p, a, b, bias):
        t = self.torch
        m, n, _ = p["shape"]
        out_dtype = t.bfloat16 if p["epi"] == "bias" else t.float32
        rows = m + 8
        c = t.full((rows, n), 7.0, dtype=out_dtype, device="cuda")
        ptrs = [a.data_ptr(), b.data_ptr()] + ([bias.data_ptr()] if p["epi"] == "bias" else []) + [c.data_ptr()]
        return c, ptrs

    def grid(self, p):
        m, n, _ = p["shape"]
        return (-(-m // p["plan"][0]), -(-n // p["plan"][1]))

    def launch(self, p, ptrs):
        self.drv.launch(self.function(p["name"]), self.grid(p), ctypes.c_void_p(self.stream.cuda_stream), ptrs)

    # -- correctness
    def check_exact(self, p):
        t = self.torch
        m, n, k = p["shape"]
        a, b, bias = self.lattice(p["dtype"], m, n, k)
        c, ptrs = self.buffers(p, a, b, bias)
        with t.cuda.stream(self.stream):
            self.launch(p, ptrs)
        self.stream.synchronize()
        acc = (a.double() @ b.double()).float()
        want = acc if p["epi"] == "identity" else t.relu(acc + bias).to(t.bfloat16)
        body = c[:m]
        different = int((body != want).sum())
        sentinel = int((c[m:] != 7.0).sum())
        return dict(different=different, sentinel=sentinel, nonfinite=int((~t.isfinite(body.float())).sum()))

    def envelope_ok(self, p, c, a, b, bias):
        t = self.torch
        m, n, k = p["shape"]
        ref = a.double() @ b.double()
        scale = a.abs().double() @ b.abs().double()
        gamma = 2 * k * U32 / (1 - 2 * k * U32)
        tol = 4 * gamma * scale
        if p["epi"] == "bias":
            target = t.relu(ref + bias.double())
            tol = tol + target.abs() * 2.0 ** -8
        else:
            target = ref
        err = (c[:m].double() - target).abs()
        bad = int((err > tol + 1e-30).sum())
        return dict(envelope_violations=bad, max_ratio=float((err / (tol + 1e-30)).max()))

    # -- timing
    def sample(self, fn, warm, cap, budget_s):
        t = self.torch
        for _ in range(warm):
            fn()
        self.stream.synchronize()
        e0, e1 = t.cuda.Event(enable_timing=True), t.cuda.Event(enable_timing=True)
        samples = []
        started = time.monotonic()
        for i in range(cap):
            self.flush.fill_(i & 1)
            e0.record(self.stream)
            fn()
            e1.record(self.stream)
            e1.synchronize()
            samples.append(e0.elapsed_time(e1) * 1000.0)
            if len(samples) >= 8 and time.monotonic() - started > budget_s:
                break
        return samples

    def time_program(self, p, a, b, bias, warm, cap, budget_s):
        t = self.torch
        c, ptrs = self.buffers(p, a, b, bias)
        with t.cuda.stream(self.stream):
            samples = self.sample(lambda: self.launch(p, ptrs), warm, cap, budget_s)
            self.stream.synchronize()
        return samples, c

    def time_cublas(self, p, a, b, warm, cap, budget_s):
        t = self.torch
        with t.cuda.stream(self.stream):
            if p["dtype"] == "f32":
                out = t.empty((a.shape[0], b.shape[1]), dtype=t.float32, device="cuda")
                fn = lambda: t.mm(a, b, out=out)
            else:
                fn = lambda: t.mm(a, b, out_dtype=t.float32)
            samples = self.sample(fn, warm, cap, budget_s)
            self.stream.synchronize()
        return samples

    def cublas_kernels(self, p, a, b):
        t = self.torch
        try:
            from torch.profiler import ProfilerActivity, profile
            with t.cuda.stream(self.stream):
                with profile(activities=[ProfilerActivity.CUDA]) as prof:
                    if p["dtype"] == "f32":
                        t.mm(a, b)
                    else:
                        t.mm(a, b, out_dtype=t.float32)
                    self.stream.synchronize()
            return sorted({e.key for e in prof.key_averages() if e.device_type == t.autograd.DeviceType.CUDA})
        except Exception as error:  # the profiler is optional evidence
            return [f"profiler unavailable: {type(error).__name__}"]


def stats(samples):
    s = sorted(samples)
    q = lambda f: s[min(len(s) - 1, int(f * len(s)))]
    mad = statistics.median(abs(x - statistics.median(s)) for x in s)
    return dict(n=len(s), median=statistics.median(s), p90=q(0.9), iqr=q(0.75) - q(0.25), mad=mad, min=s[0], max=s[-1])


# ------------------------------------------------------------------- commands
def cmd_check(bench, args):
    results, fingerprints = {}, {}
    programs = [p for p in bench.programs.values() if p["group"] == "C" and bench.usable(p["name"])]
    by_cand = {}
    for p in programs:
        by_cand.setdefault((p["dtype"], p["cand"]), []).append(p)
    for (dtype, cand), items in by_cand.items():
        ok, detail = True, []
        for p in items:
            r = bench.check_exact(p)
            detail.append(dict(shape=p["shape"], epi=p["epi"], **r))
            ok = ok and r["different"] == 0 and r["sentinel"] == 0 and r["nonfinite"] == 0
        bench.release([p["name"] for p in items])
        results[f"{dtype}:{cand}"] = dict(ok=ok, detail=detail)
    # every candidate is fingerprinted on its S2 identity program, with resources
    for p in bench.programs.values():
        if p["group"] == "S" and p["label"] == "S2" and p["epi"] == "identity" and bench.usable(p["name"]):
            func = bench.function(p["name"])
            fingerprints[f"{p['dtype']}:{p['cand']}"] = dict(
                name=p["name"], cubin_sha256=bench.assembled[p["name"]]["cubin_sha256"],
                regs=bench.drv.attr(func, "regs"), shared=bench.drv.attr(func, "shared"),
                local=bench.drv.attr(func, "local"), max_threads=bench.drv.attr(func, "max_threads"),
                occupancy=bench.drv.occupancy(func),
                sass=sass_fingerprint(bench.out / "cubin" / f"{p['name']}.cubin"))
            bench.release([p["name"]])
    (bench.out / "check.json").write_text(json.dumps(dict(arch=bench.arch, exact=results, fingerprints=fingerprints), indent=1) + "\n")
    failed = [k for k, v in results.items() if not v["ok"]]
    print(f"correctness corpus: {len(results) - len(failed)} of {len(results)} candidates exact; failed: {failed[:8]}")
    return 0 if not failed else 1


def cmd_time(bench, args):
    t = bench.torch
    timing = PREREG["timing"]
    groups = set(args.groups)
    eligible = json.loads(Path(args.eligible).read_text()) if args.eligible else None
    blocks = {}
    for p in bench.programs.values():
        if p["group"] not in groups or not bench.usable(p["name"]):
            continue
        if eligible is not None and f"{p['dtype']}:{p['cand']}" not in eligible.get(p["group"], eligible.get("all", [])):
            continue
        blocks.setdefault((p["dtype"], p["group"], p["label"], p["epi"]), []).append(p)
    done = {key: 0 for key in blocks}
    attempts = {key: 0 for key in blocks}
    max_rounds = args.rounds + timing["max_extra_rounds_on_drift"]
    started = time.monotonic()
    for rnd in range(max_rounds):
        pending = [k for k in blocks if done[k] < args.rounds]
        if not pending:
            break
        for key in pending:
            dtype, group, label, epi = key
            items = blocks[key]
            shape = items[0]["shape"]
            m, n, k = shape
            a = bench.random(dtype, (m, k), SEED)
            b = bench.random(dtype, (k, n), SEED + 1)
            bias = bench.random("f32", (1, n), SEED + 2)
            baseline = next((p for p in items if p["cand"] == baseline_of(bench.arch, dtype)), None)
            order = [p for p in items if p is not baseline]
            random.Random(f"{SEED}:{key}:{rnd}").shuffle(order)
            row = dict(arch=bench.arch, dtype=dtype, group=group, label=label, epi=epi, shape=shape, round=rnd, series={})
            warm, cap = timing["warmup_min"], timing["max_samples_per_cell_round"]
            budget = args.budget_s
            first = None
            if baseline is not None:
                s0, _ = bench.time_program(baseline, a, b, bias, warm, cap, budget)
                first = stats(s0)["median"]
            for p in order:
                s, c = bench.time_program(p, a, b, bias, warm, cap, budget)
                row["series"][p["cand"]] = dict(samples=[round(x, 3) for x in s], **stats(s))
                if args.recheck:
                    row["series"][p["cand"]]["recheck"] = bench.envelope_ok(p, c, a, b, bias)
                bench.release([p["name"]])
            last = None
            if baseline is not None:
                s1, c = bench.time_program(baseline, a, b, bias, warm, cap, budget)
                last = stats(s1)["median"]
                row["series"][baseline["cand"]] = dict(samples=[round(x, 3) for x in s0 + s1], **stats(s0 + s1))
                row["baseline_before"], row["baseline_after"] = first, last
                if args.recheck:
                    row["series"][baseline["cand"]]["recheck"] = bench.envelope_ok(baseline, c, a, b, bias)
                bench.release([baseline["name"]])
            row["drift"] = abs(last / first - 1) if baseline is not None else 0.0
            row["disturbed"] = row["drift"] > timing["drift_limit"]
            if args.cublas and group in ("S", "H", "D") and epi == "identity":
                s = bench.time_cublas(items[0], a, b, warm, cap, budget)
                row["cublas"] = dict(samples=[round(x, 3) for x in s], **stats(s))
                if rnd == 0:
                    row["cublas_kernels"] = bench.cublas_kernels(items[0], a, b)
            if not row["disturbed"]:
                done[key] += 1
            attempts[key] += 1
            bench.emit(**row)
        print(f"round {rnd}: {sum(v >= args.rounds for v in done.values())}/{len(blocks)} blocks complete, "
              f"{time.monotonic() - started:.0f}s", flush=True)
    short = [list(k) for k in blocks if done[k] < args.rounds]
    (bench.out / f"time-{args.tag}.json").write_text(json.dumps(dict(
        arch=bench.arch, groups=sorted(groups), rounds=args.rounds, no_decision_blocks=short,
        torch=t.__version__, cuda=t.version.cuda,
        cublas_flags=dict(allow_tf32=t.backends.cuda.matmul.allow_tf32,
                          allow_bf16_reduced_precision_reduction=t.backends.cuda.matmul.allow_bf16_reduced_precision_reduction,
                          allow_fp16_reduced_precision_reduction=t.backends.cuda.matmul.allow_fp16_reduced_precision_reduction,
                          fp32_emulation=os.environ.get("CUBLAS_EMULATE_SINGLE_PRECISION"),
                          float32_matmul_precision=t.get_float32_matmul_precision()),
        l2_bytes=bench.l2, wall_s=time.monotonic() - started), indent=1) + "\n")
    print(f"timing done in {time.monotonic() - started:.0f}s; no-decision blocks: {len(short)}")
    return 0


def cmd_aux(bench, args):
    """Quantities the split-K criterion needs besides the Dawn timings: copy bandwidth,
    the reduction proxy, and the cost of a second dependent launch."""
    t = bench.torch
    timing = PREREG["timing"]
    warm, cap, budget = timing["warmup_min"], timing["max_samples_per_cell_round"], args.budget_s
    out = dict(arch=bench.arch, rounds=args.rounds)
    size = 1 << 30
    src = t.empty(size, dtype=t.uint8, device="cuda")
    dst = t.empty(size, dtype=t.uint8, device="cuda")
    src.fill_(3)
    bw = []
    for _ in range(args.rounds):
        with t.cuda.stream(bench.stream):
            us = stats(bench.sample(lambda: dst.copy_(src), warm, cap, budget))["median"]
        bw.append(2 * size / (us * 1e-6) / 1e9)
    out["copy_gbs"] = dict(per_round=bw, median=statistics.median(bw))
    del src, dst
    red = {}
    for label, (m, n, _) in PREREG["shapes"]["diagnose"].items():
        for sv in PREREG["n4"]["split_values"]:
            x = (t.rand((sv, m, n), device="cuda", dtype=t.float32) * 2 - 1)
            per = []
            for _ in range(args.rounds):
                with t.cuda.stream(bench.stream):
                    per.append(stats(bench.sample(lambda: x.sum(0), warm, cap, budget))["median"])
            red[f"{label}.s{sv}"] = dict(per_round=per, median=statistics.median(per))
            del x
    out["reduction_us"] = red
    # Second-launch cost: the smallest usable program, launched once and twice back to back.
    cands = [p for p in bench.programs.values() if p["group"] == "C" and p["dtype"] == "bf16"
             and p["epi"] == "identity" and bench.usable(p["name"])]
    if cands:
        p = min(cands, key=lambda q: q["shape"][0] * q["shape"][1] * q["shape"][2])
        m, n, k = p["shape"]
        a, b, bias = bench.random("bf16", (m, k), SEED), bench.random("bf16", (k, n), SEED + 1), None
        c, ptrs = bench.buffers(p, a, b, bias)
        one, two = [], []
        for _ in range(args.rounds):
            with t.cuda.stream(bench.stream):
                one.append(stats(bench.sample(lambda: bench.launch(p, ptrs), warm, cap, budget))["median"])
                two.append(stats(bench.sample(lambda: (bench.launch(p, ptrs), bench.launch(p, ptrs)), warm, cap, budget))["median"])
        out["launch"] = dict(program=p["name"], shape=p["shape"], one_us=one, two_us=two,
                             delta_us=statistics.median(y - x for x, y in zip(one, two)))
        bench.release([p["name"]])
    (bench.out / f"aux-{args.tag}.json").write_text(json.dumps(out, indent=1) + "\n")
    print(f"aux done: copy {out['copy_gbs']['median']:.0f} GB/s")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("command", choices=["assemble", "check", "time", "aux"])
    ap.add_argument("--arch", required=True)
    ap.add_argument("--plan", type=Path, required=True, help="directory written by plan.py")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--tileiras", default=os.environ.get("TILEIRAS", "tileiras"))
    ap.add_argument("--jobs", type=int, default=os.cpu_count())
    ap.add_argument("--groups", nargs="+", default=["S"])
    ap.add_argument("--rounds", type=int, default=5)
    ap.add_argument("--tag", default="select")
    ap.add_argument("--eligible", help="json file: group -> list of `dtype:cand` allowed to be timed")
    ap.add_argument("--budget-s", type=float, default=0.4, help="time budget of one sample series")
    ap.add_argument("--no-recheck", dest="recheck", action="store_false")
    ap.add_argument("--no-cublas", dest="cublas", action="store_false")
    args = ap.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    if args.command == "assemble":
        assemble(args.plan, args.out, args.arch, args.tileiras, args.jobs)
        return 0
    bench = Bench(args.arch, args.plan, args.out)
    return dict(check=cmd_check, time=cmd_time, aux=cmd_aux)[args.command](bench, args)


if __name__ == "__main__":
    sys.exit(main())
