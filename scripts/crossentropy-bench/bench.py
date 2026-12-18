#!/usr/bin/env python3
"""Cold-L2 effective HBM bandwidth, latency, and peak-memory benchmark for GPU P0 N9.

Measures Fused Online Cross-Entropy Loss (cross_entropy_record and
smooth_cross_entropy_record, plus optional Stage 2 cross_entropy_reduce_record)
after an explicit 2x L2 cache flush, comparing against PyTorch
torch.nn.functional.cross_entropy on identical BF16 logits and I32 targets.

Reports:
  - Median cold-L2 latency (us) over alternating rounds
  - Effective HBM bandwidth (GB/s) from theoretical minimum traffic
    2 * N * V + 4 * N + 8 * N bytes (zero [N, V] intermediate allocation)
  - Speedup vs PyTorch F.cross_entropy
  - Peak extra workspace VRAM via torch.cuda.max_memory_allocated()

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
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FUNC_ATTR = dict(max_threads=0, shared=1, const=2, local=3, regs=4)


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


def build_recorder(work_dir, dawn_bin, dawnc_bin, cc_bin, std_dir):
    proj = work_dir / "rec_proj"
    (proj / "src").mkdir(parents=True, exist_ok=True)
    shutil.copy(ROOT / "scripts/tile-golden/kernels.dawn", proj / "src/main.dawn")
    (proj / "dawn.toml").write_text(
        'schema = 1\n'
        'name = "ce_rec"\n\n'
        '[deps]\n'
        f'tileir = "{ROOT / "packages/tileir"}"\n'
        f'tileref = "{ROOT / "packages/tileref"}"\n'
    )
    if dawnc_bin:
        c_out = work_dir / "ce_rec.c"
        bin_out = work_dir / "ce_rec"
        subprocess.run(
            [str(dawnc_bin), "emitc", "--std", str(std_dir), str(proj), "-o", str(c_out)],
            check=True, capture_output=True, text=True,
        )
        subprocess.run(
            [
                cc_bin, "-std=c11", "-O0", "-w", "-fwrapv", "-fno-strict-aliasing",
                "-ffp-contract=off", "-pthread",
                "-I", str(ROOT / "runtime/c"),
                "-o", str(bin_out), str(c_out), str(ROOT / "runtime/c/dawn_rt.c"),
                "-lm", "-ldl",
            ],
            check=True, capture_output=True, text=True,
        )
        return [str(bin_out)]
    return [str(dawn_bin), "run", str(proj), "--"]


def record_and_assemble(rec_cmd, tileiras, arch, out_dir, cid, kind, rows, vocab):
    out_dir.mkdir(parents=True, exist_ok=True)
    cmd = rec_cmd + [
        "--cross-entropy-bench-record", arch, str(out_dir), cid, kind,
        str(rows), str(vocab), "bf16",
    ]
    subprocess.run(cmd, capture_output=True, text=True, check=True)
    tbc = out_dir / f"{cid}.tilebc"
    cb = out_dir / f"{cid}.cubin"
    subprocess.run(
        [str(tileiras), "--gpu-name", arch, "-o", str(cb), str(tbc)],
        check=True, capture_output=True, text=True,
    )
    return cb.read_bytes()


def parse_args():
    ap = argparse.ArgumentParser(description="Cold-L2 Fused Online Cross-Entropy benchmark")
    ap.add_argument("--vocabs", default="32000,50257,128256,152064",
                    help="Comma-separated vocabulary sizes")
    ap.add_argument("--rows", default="1024,4096,8192",
                    help="Comma-separated token row counts")
    ap.add_argument("--ignore-rates", default="0.0,0.25",
                    help="Comma-separated ignore_index fractions")
    ap.add_argument("--smooth", default="0.0,0.1",
                    help="Comma-separated label_smoothing values")
    ap.add_argument("--check-i64-nv", action="store_true",
                    help="Also verify 64-bit PartitionView on N=16384, V=152064 (N*V > INT32_MAX)")
    ap.add_argument("--rounds", type=int, default=15)
    ap.add_argument("--warmup", type=int, default=3)
    ap.add_argument("--dawn-bin", default=str(ROOT / "bin/dawn"))
    ap.add_argument("--dawnc", default=os.environ.get("DAWNC_BIN", ""))
    ap.add_argument("--std-dir", default=str(ROOT / "std"))
    ap.add_argument("--cc", default=os.environ.get("CC", "clang-18"))
    ap.add_argument("--tileiras", default=os.environ.get("TILEIRAS", "tileiras"))
    ap.add_argument("--out", default="")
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

    vocabs = [int(x) for x in args.vocabs.split(",") if x.strip()]
    row_list = [int(x) for x in args.rows.split(",") if x.strip()]
    ign_rates = [float(x) for x in args.ignore_rates.split(",") if x.strip()]
    smooths = [float(x) for x in args.smooth.split(",") if x.strip()]

    results = []
    with tempfile.TemporaryDirectory(prefix="dawn-ce-bench-") as td:
        work = Path(td)
        rec_cmd = build_recorder(work, args.dawn_bin, args.dawnc, args.cc, args.std_dir)

        for vocab in vocabs:
            for rows in row_list:
                torch.manual_seed(20261218)
                logits = (torch.rand((rows, vocab), device="cuda", dtype=torch.bfloat16) * 6.0 - 3.0).contiguous()
                for ign_rate in ign_rates:
                    targets_i64 = torch.randint(0, vocab, (rows,), device="cuda", dtype=torch.int64)
                    if ign_rate > 0.0:
                        step = max(1, int(round(1.0 / ign_rate)))
                        targets_i64[::step] = -100
                    targets_i32 = targets_i64.to(torch.int32).contiguous()

                    for eps in smooths:
                        # Skip redundant (ign_rate > 0 and eps > 0) combinations except on V=128256/152064
                        if ign_rate > 0.0 and eps > 0.0 and vocab < 128256:
                            continue
                        kind = "smooth" if eps > 0.0 else "ce"
                        cid = f"{kind}_r{rows}_v{vocab}"
                        cubin = record_and_assemble(rec_cmd, args.tileiras, arch, work / cid, cid, kind, rows, vocab)
                        mod = drv.load(cubin)
                        fn = drv.function(mod, cid)
                        local_b = drv.attr(fn, "local")
                        regs = drv.attr(fn, "regs")
                        if local_b != 0:
                            raise RuntimeError(f"Non-zero spill on {cid}: local={local_b}")

                        loss_out = torch.empty((rows,), device="cuda", dtype=torch.float32)
                        lse_out = torch.empty((rows,), device="cuda", dtype=torch.float32)
                        arg_objs = [
                            ctypes.c_uint64(logits.data_ptr()),
                            ctypes.c_uint64(targets_i32.data_ptr()),
                            ctypes.c_uint64(loss_out.data_ptr()),
                            ctypes.c_uint64(lse_out.data_ptr()),
                            ctypes.c_int32(-100),
                        ]
                        if kind == "smooth":
                            arg_objs.append(ctypes.c_float(eps))

                        # Correctness check against PyTorch FP32 reference
                        drv.launch(fn, (rows, 1, 1), stream_ptr, arg_objs)
                        torch.cuda.synchronize()
                        pt_ref = F.cross_entropy(
                            logits.float(), targets_i64, ignore_index=-100,
                            reduction="none", label_smoothing=eps,
                        )
                        max_err = (loss_out - pt_ref).abs().max().item()
                        del pt_ref
                        if not math.isfinite(max_err) or max_err > 5e-3:
                            raise RuntimeError(f"Parity failed on {cid} ign={ign_rate} eps={eps}: max_err={max_err}")

                        # Measure PyTorch extra peak memory (BF16 direct F.cross_entropy)
                        torch.cuda.synchronize()
                        torch.cuda.reset_peak_memory_stats()
                        base_mem = torch.cuda.memory_allocated()
                        _pt_tmp = F.cross_entropy(
                            logits, targets_i64, ignore_index=-100,
                            reduction="none", label_smoothing=eps,
                        )
                        torch.cuda.synchronize()
                        pt_extra_bytes = max(0, torch.cuda.max_memory_allocated() - base_mem)
                        del _pt_tmp

                        # Measure Dawn N9 extra workspace memory (loss + lse = 8 * N bytes)
                        dawn_extra_bytes = loss_out.numel() * 4 + lse_out.numel() * 4

                        # Warmup both
                        for _ in range(args.warmup):
                            drv.launch(fn, (rows, 1, 1), stream_ptr, arg_objs)
                            _ = F.cross_entropy(logits, targets_i64, ignore_index=-100, reduction="none", label_smoothing=eps)
                        torch.cuda.synchronize()

                        # Alternating cold-L2 timing rounds
                        dawn_us, pt_us = [], []
                        for _ in range(args.rounds):
                            flush_buf.zero_()
                            e0 = torch.cuda.Event(enable_timing=True)
                            e1 = torch.cuda.Event(enable_timing=True)
                            e0.record()
                            drv.launch(fn, (rows, 1, 1), stream_ptr, arg_objs)
                            e1.record()
                            torch.cuda.synchronize()
                            dawn_us.append(e0.elapsed_time(e1) * 1000.0)

                            flush_buf.zero_()
                            p0 = torch.cuda.Event(enable_timing=True)
                            p1 = torch.cuda.Event(enable_timing=True)
                            p0.record()
                            _ = F.cross_entropy(logits, targets_i64, ignore_index=-100, reduction="none", label_smoothing=eps)
                            p1.record()
                            torch.cuda.synchronize()
                            pt_us.append(p0.elapsed_time(p1) * 1000.0)

                        drv.unload(mod)

                        d_med = statistics.median(dawn_us)
                        p_med = statistics.median(pt_us)
                        # Theoretical minimum bytes (ignoring early-exit savings so speedup shows directly)
                        min_bytes = 2 * rows * vocab + 4 * rows + 8 * rows
                        d_bw = (min_bytes / (d_med * 1e-6)) / 1e9
                        p_bw = (min_bytes / (p_med * 1e-6)) / 1e9
                        speedup = p_med / d_med
                        row = {
                            "gpu": props.name,
                            "arch": arch,
                            "rows": rows,
                            "vocab": vocab,
                            "ignore_rate": ign_rate,
                            "label_smoothing": eps,
                            "regs": regs,
                            "local_bytes": local_b,
                            "max_abs_err": round(max_err, 6),
                            "dawn_us": round(d_med, 2),
                            "dawn_gb_s": round(d_bw, 2),
                            "pt_us": round(p_med, 2),
                            "pt_gb_s": round(p_bw, 2),
                            "vs_pytorch": round(speedup, 3),
                            "dawn_extra_mib": round(dawn_extra_bytes / (1024.0 * 1024.0), 4),
                            "pt_extra_mib": round(pt_extra_bytes / (1024.0 * 1024.0), 2),
                        }
                        results.append(row)
                        print(
                            f"N={rows:5d} V={vocab:6d} ign={ign_rate:4.2f} eps={eps:3.1f} | "
                            f"dawn={d_med:7.1f} us ({d_bw:7.1f} GB/s) | "
                            f"pt={p_med:7.1f} us ({p_bw:7.1f} GB/s) | "
                            f"vs_pt={speedup:5.2f}x | "
                            f"mem_extra: dawn={row['dawn_extra_mib']:.3f} MiB vs pt={row['pt_extra_mib']:.1f} MiB | "
                            f"err={max_err:.5f} regs={regs} spill=0",
                            flush=True,
                        )
                del logits
                torch.cuda.empty_cache()

        i64_probe = None
        if args.check_i64_nv:
            # Verify N=16384, V=152064 (N*V = 2,491,416,576 > INT32_MAX) runs cleanly without I32 wraparound
            big_n, big_v = 16384, 152064
            cid = "ce_i64_16k_152k"
            cubin = record_and_assemble(rec_cmd, args.tileiras, arch, work / cid, cid, "ce", big_n, big_v)
            mod = drv.load(cubin)
            fn = drv.function(mod, cid)
            assert drv.attr(fn, "local") == 0
            z_big = torch.full((big_n, big_v), -10.0, device="cuda", dtype=torch.bfloat16)
            # Mark row 16383 (beyond INT32_MAX element offset!) with a unique +10.0 spike at col 152063
            z_big[big_n - 1, big_v - 1] = 10.0
            t_big = torch.zeros((big_n,), device="cuda", dtype=torch.int32)
            t_big[big_n - 1] = big_v - 1
            l_big = torch.empty((big_n,), device="cuda", dtype=torch.float32)
            e_big = torch.empty((big_n,), device="cuda", dtype=torch.float32)
            drv.launch(fn, (big_n, 1, 1), stream_ptr, [
                ctypes.c_uint64(z_big.data_ptr()),
                ctypes.c_uint64(t_big.data_ptr()),
                ctypes.c_uint64(l_big.data_ptr()),
                ctypes.c_uint64(e_big.data_ptr()),
                ctypes.c_int32(-100),
            ])
            torch.cuda.synchronize()
            last_loss = l_big[big_n - 1].item()
            last_lse = e_big[big_n - 1].item()
            row0_loss = l_big[0].item()
            drv.unload(mod)
            del z_big, t_big, l_big, e_big
            torch.cuda.empty_cache()
            # Row 16383 has z[tgt]=+10, others=-10 -> loss ~= log(1 + 152063*exp(-20)) ~= 0.000313, lse ~= 10.000313
            # Row 0 has all -10 -> loss == log(152064) ~= 11.932057
            want_last = math.log1p((big_v - 1) * math.exp(-20.0))
            want_row0 = math.log(big_v)
            assert abs(last_loss - want_last) < 1e-3 and abs(last_lse - (10.0 + want_last)) < 1e-3
            assert abs(row0_loss - want_row0) < 1e-3
            i64_probe = {
                "rows": big_n,
                "vocab": big_v,
                "nv_elements": big_n * big_v,
                "row0_loss": round(row0_loss, 6),
                "last_row_loss": round(last_loss, 6),
                "last_row_lse": round(last_lse, 6),
                "ok": True,
            }
            print(f"PASS 64-bit PartitionView N*V={big_n*big_v} (> INT32_MAX): row0={row0_loss:.6f} last_row_loss={last_loss:.6f} last_row_lse={last_lse:.6f}", flush=True)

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
            "i64_nv_probe": i64_probe,
        }, indent=2) + "\n")


if __name__ == "__main__":
    main()
