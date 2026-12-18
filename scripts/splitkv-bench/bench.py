#!/usr/bin/env python3
"""Cold-L2 end-to-end latency and HBM bandwidth benchmark for GPU P0 N8.

Measures two-stage Split-KV GQA Decode Attention (split_kv_part +
split_kv_combine) back-to-back inside a single pair of CUDA events after an
explicit 2x L2 cache flush, comparing against PyTorch scaled_dot_product_attention
(enable_gqa=True) and the num_splits=1 single-stage baseline on identical BF16
device buffers.

This harness lives outside TILE_PATHS (scripts/tile-gpu-diff/inputs.py) and is
run manually on target GPUs so timing edits never invalidate device ledgers.
"""
import argparse
import ctypes
import json
import math
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FUNC_ATTR = dict(max_threads=0, shared=1, const=2, local=3, regs=4)

DEFAULT_SHAPES = {
    "llama3_8b": (1, 32, 8, 128),
    "llama3_70b": (1, 64, 8, 128),
    "qwen25_7b": (1, 28, 4, 128),
}


class Driver:
    def __init__(self):
        self.lib = ctypes.CDLL("libcuda.so.1")

    def call(self, name, *args):
        status = getattr(self.lib, name)(*args)
        if status != 0:
            raise RuntimeError(f"{name} returned CUDA error {status}")

    def load(self, cubin_bytes):
        mod = ctypes.c_void_p()
        self.call("cuModuleLoadData", ctypes.byref(mod), ctypes.c_char_p(cubin_bytes))
        return mod

    def function(self, mod, name):
        fn = ctypes.c_void_p()
        self.call("cuModuleGetFunction", ctypes.byref(fn), mod, name.encode())
        return fn

    def unload(self, mod):
        self.call("cuModuleUnload", mod)

    def attr(self, fn, key):
        val = ctypes.c_int()
        self.call("cuFuncGetAttribute", ctypes.byref(val), FUNC_ATTR[key], fn)
        return val.value

    def launch(self, fn, grid, stream, arg_objs):
        params = (ctypes.c_void_p * len(arg_objs))(*(ctypes.addressof(a) for a in arg_objs))
        gx, gy, gz = grid
        self.call(
            "cuLaunchKernel",
            fn,
            ctypes.c_uint(gx), ctypes.c_uint(gy), ctypes.c_uint(gz),
            ctypes.c_uint(1), ctypes.c_uint(1), ctypes.c_uint(1),
            ctypes.c_uint(0),
            ctypes.c_void_p(stream),
            params,
            ctypes.c_void_p(0),
        )


def build_recorder(work_dir, dawn_bin, dawnc_bin, cc_bin):
    proj = work_dir / "rec_proj"
    (proj / "src").mkdir(parents=True, exist_ok=True)
    shutil.copy(ROOT / "scripts/tile-golden/kernels.dawn", proj / "src/main.dawn")
    (proj / "dawn.toml").write_text(
        'schema = 1\n'
        'name = "splitkv_rec"\n\n'
        '[deps]\n'
        f'tileir = "{ROOT / "packages/tileir"}"\n'
        f'tileref = "{ROOT / "packages/tileref"}"\n'
    )
    if dawnc_bin:
        c_out = work_dir / "splitkv_rec.c"
        bin_out = work_dir / "splitkv_rec"
        subprocess.run(
            [str(dawnc_bin), "emitc", "--std", str(ROOT / "std"), str(proj), "-o", str(c_out)],
            check=True, capture_output=True, text=True,
        )
        subprocess.run(
            [
                cc_bin, "-std=c11", "-O2", "-w", "-fwrapv", "-fno-strict-aliasing",
                "-ffp-contract=off", "-pthread",
                "-I", str(ROOT / "runtime/c"),
                "-o", str(bin_out), str(c_out), str(ROOT / "runtime/c/dawn_rt.c"),
                "-lm", "-ldl",
            ],
            check=True, capture_output=True, text=True,
        )
        return [str(bin_out)]
    return [str(dawn_bin), "run", str(proj), "--"]


def record_and_assemble(rec_cmd, tileiras, arch, out_dir, cid,
                        batch, hq, hkv, cap_kv, d, num_splits):
    out_dir.mkdir(parents=True, exist_ok=True)
    cmd = rec_cmd + [
        "--split-kv-bench-record", arch, str(out_dir), cid,
        str(batch), str(hq), str(hkv), str(cap_kv), str(d), str(num_splits),
        "bf16", "bf16",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, check=True)
    pair_line = None
    for line in res.stdout.splitlines():
        if line.startswith("pair "):
            pair_line = line
    if not pair_line:
        raise RuntimeError(f"Recorder produced no pair line:\n{res.stdout}\n{res.stderr}")
    toks = pair_line.split()
    part_name, combine_name = toks[2], toks[3]
    bm = int(toks[10])
    cubins = {}
    for name in (part_name, combine_name):
        tbc = out_dir / f"{name}.tilebc"
        cb = out_dir / f"{name}.cubin"
        subprocess.run(
            [str(tileiras), "--gpu-name", arch, "-o", str(cb), str(tbc)],
            check=True, capture_output=True, text=True,
        )
        cubins[name] = cb.read_bytes()
    return part_name, cubins[part_name], combine_name, cubins[combine_name], bm


def parse_args():
    ap = argparse.ArgumentParser(description="Cold-L2 Split-KV GQA Decode benchmark")
    ap.add_argument("--shapes", default="llama3_8b,llama3_70b,qwen25_7b",
                    help="Comma-separated shape presets")
    ap.add_argument("--kv-lens", default="2048,8192,32768,8197",
                    help="Comma-separated KV sequence lengths")
    ap.add_argument("--splits", default="1,4,8,16,32",
                    help="Comma-separated num_splits values")
    ap.add_argument("--rounds", type=int, default=15,
                    help="Cold-L2 alternating timing rounds")
    ap.add_argument("--warmup", type=int, default=3,
                    help="Warmup iterations before timing")
    ap.add_argument("--dawn-bin", default=str(ROOT / "bin/dawn"))
    ap.add_argument("--dawnc", default=os.environ.get("DAWNC_BIN", ""),
                    help="Optional native dawnc binary to compile the recorder once")
    ap.add_argument("--cc", default=os.environ.get("CC", "clang-18"),
                    help="C compiler used with --dawnc")
    ap.add_argument("--tileiras", default=os.environ.get("TILEIRAS", "tileiras"))
    ap.add_argument("--out", default="", help="Optional JSON output path")
    return ap.parse_args()


def main():
    args = parse_args()
    import torch
    import torch.nn.functional as F

    if not torch.cuda.is_available():
        raise SystemExit("CUDA device required")
    dev_idx = torch.cuda.current_device()
    props = torch.cuda.get_device_properties(dev_idx)
    arch = f"sm_{props.major}{props.minor}"
    l2_bytes = props.L2_cache_size
    flush_bytes = max(2 * l2_bytes, 64 * 1024 * 1024)
    flush_buf = torch.empty(flush_bytes, dtype=torch.int8, device="cuda")
    drv = Driver()
    stream_ptr = torch.cuda.current_stream().cuda_stream

    shapes = [s.strip() for s in args.shapes.split(",") if s.strip()]
    kv_lens = [int(x) for x in args.kv_lens.split(",") if x.strip()]
    splits = [int(x) for x in args.splits.split(",") if x.strip()]

    results = []
    with tempfile.TemporaryDirectory(prefix="dawn-splitkv-bench-") as td:
        work = Path(td)
        rec_cmd = build_recorder(work, args.dawn_bin, args.dawnc, args.cc)
        for sname in shapes:
            batch, hq, hkv, d = DEFAULT_SHAPES[sname]
            g = hq // hkv
            bhkv = batch * hkv
            for kv_len in kv_lens:
                torch.manual_seed(20261218)
                q = (torch.rand((bhkv, g, d), device="cuda", dtype=torch.float32) - 0.5).to(torch.bfloat16).contiguous()
                k = (torch.rand((bhkv, kv_len, d), device="cuda", dtype=torch.float32) - 0.5).to(torch.bfloat16).contiguous()
                v = (torch.rand((bhkv, kv_len, d), device="cuda", dtype=torch.float32) - 0.5).to(torch.bfloat16).contiguous()
                q_pt = q.view(batch, hq, 1, d)
                k_pt = k.view(batch, hkv, kv_len, d)
                v_pt = v.view(batch, hkv, kv_len, d)

                ref = F.scaled_dot_product_attention(
                    q_pt.float(), k_pt.float(), v_pt.float(),
                    is_causal=False, enable_gqa=True,
                ).view(bhkv, g, d)
                min_bytes = 2 * (q.numel() + k.numel() + v.numel() + q.numel())

                # Measure PyTorch SDPA baseline once per (shape, kv_len)
                for _ in range(args.warmup):
                    F.scaled_dot_product_attention(q_pt, k_pt, v_pt, is_causal=False, enable_gqa=True)
                torch.cuda.synchronize()
                sdpa_us = []
                for _ in range(args.rounds):
                    flush_buf.zero_()
                    ev0 = torch.cuda.Event(enable_timing=True)
                    ev1 = torch.cuda.Event(enable_timing=True)
                    ev0.record()
                    _ = F.scaled_dot_product_attention(q_pt, k_pt, v_pt, is_causal=False, enable_gqa=True)
                    ev1.record()
                    torch.cuda.synchronize()
                    sdpa_us.append(ev0.elapsed_time(ev1) * 1000.0)
                sdpa_med = statistics.median(sdpa_us)
                sdpa_bw = (min_bytes / (sdpa_med * 1e-6)) / 1e9

                s1_med = None
                for ns in splits:
                    cid = f"{sname}_kv{kv_len}_s{ns}"
                    pname, pcubin, cname, ccubin, bm = record_and_assemble(
                        rec_cmd, args.tileiras, arch, work / cid,
                        cid, batch, hq, hkv, kv_len, d, ns,
                    )
                    pmod = drv.load(pcubin)
                    cmod = drv.load(ccubin)
                    pfn = drv.function(pmod, pname)
                    cfn = drv.function(cmod, cname)
                    p_local = drv.attr(pfn, "local")
                    c_local = drv.attr(cfn, "local")
                    p_regs = drv.attr(pfn, "regs")
                    c_regs = drv.attr(cfn, "regs")
                    if p_local != 0 or c_local != 0:
                        raise RuntimeError(f"Non-zero spill on {cid}: part={p_local} combine={c_local}")

                    opart = torch.empty((bhkv * ns, g, d), device="cuda", dtype=torch.float32)
                    lpart = torch.empty((bhkv * ns, g), device="cuda", dtype=torch.float32)
                    out = torch.empty((bhkv, g, d), device="cuda", dtype=torch.bfloat16)
                    gx = (g + bm - 1) // bm
                    p_args = [
                        ctypes.c_uint64(q.data_ptr()),
                        ctypes.c_uint64(k.data_ptr()),
                        ctypes.c_uint64(v.data_ptr()),
                        ctypes.c_uint64(opart.data_ptr()),
                        ctypes.c_uint64(lpart.data_ptr()),
                        ctypes.c_int32(kv_len),
                    ]
                    c_args = [
                        ctypes.c_uint64(opart.data_ptr()),
                        ctypes.c_uint64(lpart.data_ptr()),
                        ctypes.c_uint64(out.data_ptr()),
                    ]

                    for _ in range(args.warmup):
                        drv.launch(pfn, (gx, 1, bhkv * ns), stream_ptr, p_args)
                        drv.launch(cfn, (gx, 1, bhkv), stream_ptr, c_args)
                    torch.cuda.synchronize()
                    max_err = (out.float() - ref).abs().max().item()
                    if not math.isfinite(max_err) or max_err > 0.03:
                        raise RuntimeError(f"Parity check failed on {cid}: max_abs_err={max_err}")

                    dawn_us = []
                    for _ in range(args.rounds):
                        flush_buf.zero_()
                        ev0 = torch.cuda.Event(enable_timing=True)
                        ev1 = torch.cuda.Event(enable_timing=True)
                        ev0.record()
                        drv.launch(pfn, (gx, 1, bhkv * ns), stream_ptr, p_args)
                        drv.launch(cfn, (gx, 1, bhkv), stream_ptr, c_args)
                        ev1.record()
                        torch.cuda.synchronize()
                        dawn_us.append(ev0.elapsed_time(ev1) * 1000.0)

                    drv.unload(pmod)
                    drv.unload(cmod)

                    med = statistics.median(dawn_us)
                    if ns == 1:
                        s1_med = med
                    bw = (min_bytes / (med * 1e-6)) / 1e9
                    row = {
                        "gpu": props.name,
                        "arch": arch,
                        "shape": sname,
                        "batch": batch,
                        "hq": hq,
                        "hkv": hkv,
                        "d": d,
                        "kv_len": kv_len,
                        "num_splits": ns,
                        "part_regs": p_regs,
                        "combine_regs": c_regs,
                        "local_bytes": p_local + c_local,
                        "max_abs_err": round(max_err, 6),
                        "dawn_us": round(med, 2),
                        "dawn_gb_s": round(bw, 2),
                        "sdpa_us": round(sdpa_med, 2),
                        "sdpa_gb_s": round(sdpa_bw, 2),
                        "vs_sdpa": round(sdpa_med / med, 3),
                        "vs_s1": round(s1_med / med, 3) if s1_med else None,
                    }
                    results.append(row)
                    print(
                        f"{sname:10s} kv={kv_len:5d} S={ns:2d} | "
                        f"dawn={med:7.1f} us ({bw:7.1f} GB/s) | "
                        f"sdpa={sdpa_med:7.1f} us ({sdpa_bw:7.1f} GB/s) | "
                        f"vs_sdpa={row['vs_sdpa']:5.2f}x vs_s1={str(row['vs_s1']):>5s}x | "
                        f"err={max_err:.5f} regs={p_regs}/{c_regs} spill=0",
                        flush=True,
                    )

    if args.out:
        out_path = Path(args.out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps({
            "gpu": props.name,
            "arch": arch,
            "l2_bytes": l2_bytes,
            "flush_bytes": flush_bytes,
            "rounds": args.rounds,
            "results": results,
        }, indent=2) + "\n")


if __name__ == "__main__":
    main()
