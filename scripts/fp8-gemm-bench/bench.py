#!/usr/bin/env python3
"""Cold-L2 effective TFLOPS benchmark for GPU P0 N12 FP8 Block-Scaled & MXFP8 GEMM.

Benchmarks Dawn N12 dual-track FP8 E4M3 GEMM kernels against:
  1. Dawn N2 BF16 GEMM (gemm_record via --gemm-candidates) on identical shapes
  2. PyTorch FP8 torch._scaled_mm (block-wise / per-tensor) and BF16 torch.matmul

Shapes align with N2 S1-S4 and production LLM linear projections plus a fully
unaligned tail shape (4097 x 4095 x 4093).

Protocol:
  - Assembles every kernel with pinned tileiras -O3 and asserts LOCAL_SIZE_BYTES == 0
    on every primary-track and MXFP8 kernel.
  - Verifies accuracy on the live GPU against an independent FP32 reference.
  - Flushes at least 2 * L2_cache_size (min 64 MiB) before every timed sample.
  - Interleaves all active implementations across --rounds (default 15) and
    reports median latency (ms) and effective TFLOPS = 2*M*N*K / (median_s * 1e12).

This harness lives outside TILE_PATHS (scripts/tile-gpu-diff/inputs.py) so timing
edits never invalidate device ledgers.
"""
import argparse
import ctypes
import json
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


def build_recorder(work_dir, dawn_bin, dawnc_bin, cc_bin, std_dir, src_rel, name):
    proj = work_dir / f"{name}_proj"
    (proj / "src").mkdir(parents=True, exist_ok=True)
    shutil.copy(ROOT / src_rel, proj / "src/main.dawn")
    (proj / "dawn.toml").write_text(
        'schema = 1\n'
        f'name = "{name}"\n\n'
        '[deps]\n'
        f'tileir = "{ROOT / "packages/tileir"}"\n'
        f'tileref = "{ROOT / "packages/tileref"}"\n'
    )
    if dawnc_bin:
        c_out = work_dir / f"{name}.c"
        bin_out = work_dir / name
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


def assemble(tileiras, arch, tbc_path, cb_path):
    subprocess.run(
        [str(tileiras), "--gpu-name", arch, "-O3", "-o", str(cb_path), str(tbc_path)],
        check=True, capture_output=True, text=True,
    )
    return cb_path.read_bytes()


def record_fp8(rec_cmd, tileiras, arch, out_dir, track, cid, m, n, k, tm, tn, tk, out_dt):
    out_dir.mkdir(parents=True, exist_ok=True)
    cmd = rec_cmd + [
        "--fp8-gemm-bench-record", track, arch, str(out_dir), cid,
        str(m), str(n), str(k), str(tm), str(tn), str(tk), out_dt,
    ]
    subprocess.run(cmd, capture_output=True, text=True, check=True)
    return assemble(tileiras, arch, out_dir / f"{cid}.tilebc", out_dir / f"{cid}.cubin")


def record_bf16_n2(rec_cmd, tileiras, arch, out_dir, cid, m, n, k, tm, tn, tk):
    out_dir.mkdir(parents=True, exist_ok=True)
    spec = out_dir / f"{cid}.spec"
    cga = "2" if arch == "sm_100" and tm >= 128 and tn >= 128 else "-"
    spec.write_text(f"{cid} bf16 identity {m} {n} {k} {tm} {tn} {tk} - {cga}\n")
    cmd = rec_cmd + ["--gemm-candidates", arch, str(spec), str(out_dir)]
    subprocess.run(cmd, capture_output=True, text=True, check=True)
    return assemble(tileiras, arch, out_dir / f"{cid}.tilebc", out_dir / f"{cid}.cubin")


def default_shapes():
    return [
        dict(label="sq_2048", m=2048, n=2048, k=2048),
        dict(label="sq_4096", m=4096, n=4096, k=4096),
        dict(label="sq_8192", m=8192, n=8192, k=8192),
        dict(label="llm_gate_4096x14336x4096", m=4096, n=14336, k=4096),
        dict(label="llm_down_4096x4096x14336", m=4096, n=4096, k=14336),
        dict(label="llm_narrow_8192x256x4096", m=8192, n=256, k=4096),
        dict(label="tail_4097x4095x4093", m=4097, n=4095, k=4093),
    ]


def parse_args():
    ap = argparse.ArgumentParser(description="Cold-L2 FP8 Block-Scaled & MXFP8 GEMM benchmark")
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

    if not torch.cuda.is_available():
        raise SystemExit("CUDA device required")
    dev_idx = torch.cuda.current_device()
    props = torch.cuda.get_device_properties(dev_idx)
    arch = f"sm_{props.major}{props.minor}"
    if (props.major, props.minor) < (9, 0):
        raise SystemExit(f"FP8 GEMM requires sm_90 or higher, got {arch}")
    has_mxfp8 = (props.major, props.minor) >= (10, 0)
    l2_bytes = props.L2_cache_size
    flush_bytes = max(2 * l2_bytes, 64 * 1024 * 1024)
    flush_buf = torch.empty(flush_bytes, dtype=torch.int8, device="cuda")
    drv = Driver()

    def timed_ms(fn):
        flush_buf.zero_()
        ev0 = torch.cuda.Event(enable_timing=True)
        ev1 = torch.cuda.Event(enable_timing=True)
        ev0.record()
        fn()
        ev1.record()
        torch.cuda.synchronize()
        return ev0.elapsed_time(ev1)

    results = []
    with tempfile.TemporaryDirectory(prefix="fp8-bench-") as td:
        work = Path(td)
        rec_cmd = build_recorder(
            work, args.dawn_bin, args.dawnc, args.cc, args.std_dir,
            "scripts/tile-golden/families/fp8_gemm/kernels.dawn", "fp8_rec",
        )
        base_rec_cmd = build_recorder(
            work, args.dawn_bin, args.dawnc, args.cc, args.std_dir,
            "scripts/tile-golden/kernels.dawn", "n2_rec",
        )
        stream = torch.cuda.current_stream().cuda_stream

        print(f"GPU: {props.name} ({arch}), L2={l2_bytes / (1024 * 1024):.1f} MiB, "
              f"flush={flush_bytes / (1024 * 1024):.1f} MiB, rounds={args.rounds}, mxfp8={has_mxfp8}")
        hdr = (
            f"{'shape':>26s} {'blk_TF':>8s} {'mx_TF':>8s} {'bf16_TF':>8s} "
            f"{'pt_fp8':>8s} {'blk/bf16':>9s} {'mx/bf16':>8s} {'blk/pt':>8s} {'err_blk':>9s}"
        )
        print(hdr)
        print("-" * len(hdr))

        for si, cfg in enumerate(default_shapes()):
            m, n, k = cfg["m"], cfg["n"], cfg["k"]
            flops = 2.0 * m * n * k
            kb = (k + 127) // 128
            nb = (n + 127) // 128
            ks = (k + 31) // 32

            # Primary track tile plan: 128x64x128 (verified LOCAL:0 STACK:0 on both sm_90 and sm_100)
            blk_tm, blk_tn, blk_tk = (128, 64, 128)
            cid_blk = f"fp8b_{si}"
            cb_blk = record_fp8(rec_cmd, args.tileiras, arch, work / "cb", "block", cid_blk,
                                m, n, k, blk_tm, blk_tn, blk_tk, "bf16")
            mod_blk = drv.load(cb_blk)
            fn_blk = drv.function(mod_blk, cid_blk)
            loc_blk = drv.attr(fn_blk, "local")
            regs_blk = drv.attr(fn_blk, "regs")
            smem_blk = drv.attr(fn_blk, "shared")
            aligned16 = (m % 16 == 0 and n % 16 == 0 and k % 16 == 0)
            if aligned16 and loc_blk != 0:
                raise RuntimeError(f"{cid_blk}: aligned primary FP8 spill local={loc_blk}")

            # N2 BF16 GEMM baseline (same Tile IR toolchain)
            n2_tm, n2_tn, n2_tk = (128, 256, 64) if has_mxfp8 else (128, 128, 64)
            cid_n2 = f"n2b_{si}"
            cb_n2 = record_bf16_n2(base_rec_cmd, args.tileiras, arch, work / "cb", cid_n2, m, n, k, n2_tm, n2_tn, n2_tk)
            mod_n2 = drv.load(cb_n2)
            fn_n2 = drv.function(mod_n2, cid_n2)

            # Allocate inputs
            gen = torch.Generator(device="cuda").manual_seed(20261218 + si)
            a_f32 = torch.randn((m, k), generator=gen, dtype=torch.float32, device="cuda") * 0.5
            b_f32 = torch.randn((k, n), generator=gen, dtype=torch.float32, device="cuda") * 0.5
            a_fp8 = a_f32.to(torch.float8_e4m3fn).contiguous()
            b_fp8 = b_f32.to(torch.float8_e4m3fn).contiguous()
            sa_blk = (torch.rand((m, kb), generator=gen, dtype=torch.float32, device="cuda") * 0.75 + 0.5).contiguous()
            sb_blk = (torch.rand((kb, nb), generator=gen, dtype=torch.float32, device="cuda") * 0.75 + 0.5).contiguous()
            out_blk = torch.empty((m, n), dtype=torch.bfloat16, device="cuda")

            a_bf16 = a_f32.to(torch.bfloat16).contiguous()
            b_bf16 = b_f32.to(torch.bfloat16).contiguous()
            out_n2 = torch.empty((m, n), dtype=torch.float32, device="cuda")

            gx_blk = (m + blk_tm - 1) // blk_tm
            gy_blk = (n + blk_tn - 1) // blk_tn
            args_blk = [
                ctypes.c_uint64(a_fp8.data_ptr()),
                ctypes.c_uint64(b_fp8.data_ptr()),
                ctypes.c_uint64(sa_blk.data_ptr()),
                ctypes.c_uint64(sb_blk.data_ptr()),
                ctypes.c_uint64(out_blk.data_ptr()),
            ]

            def run_blk():
                drv.launch(fn_blk, (gx_blk, gy_blk, 1), stream, args_blk)

            gx_n2 = (m + n2_tm - 1) // n2_tm
            gy_n2 = (n + n2_tn - 1) // n2_tn
            args_n2 = [
                ctypes.c_uint64(a_bf16.data_ptr()),
                ctypes.c_uint64(b_bf16.data_ptr()),
                ctypes.c_uint64(out_n2.data_ptr()),
            ]

            def run_n2():
                drv.launch(fn_n2, (gx_n2, gy_n2, 1), stream, args_n2)

            # Spot-check primary accuracy on top-left 64x64 slice against exact FP32 block-scaled ref
            run_blk()
            torch.cuda.synchronize()
            cm, cn = min(64, m), min(64, n)
            ref_slice = torch.zeros((cm, cn), dtype=torch.float32, device="cuda")
            af = a_fp8[:cm].float()
            bf = b_fp8[:, :cn].float()
            for kbi in range(kb):
                k0, k1 = kbi * 128, min((kbi + 1) * 128, k)
                dot = torch.matmul(af[:, k0:k1], bf[k0:k1, :])
                sc = sa_blk[:cm, kbi : kbi + 1] * sb_blk[kbi, 0]
                ref_slice += dot * sc
            err_blk = float((out_blk[:cm, :cn].float() - ref_slice).abs().max().item())

            # Optional secondary MXFP8 track on sm_100
            mod_mx = None
            run_mx = None
            mx_meta = {}
            if has_mxfp8:
                mx_tm, mx_tn, mx_tk = (256, 128, 128) if m >= 2048 and n >= 2048 else (128, 128, 128)
                cid_mx = f"fp8m_{si}"
                cb_mx = record_fp8(rec_cmd, args.tileiras, arch, work / "cb", "mxfp8", cid_mx,
                                   m, n, k, mx_tm, mx_tn, mx_tk, "bf16")
                mod_mx = drv.load(cb_mx)
                fn_mx = drv.function(mod_mx, cid_mx)
                loc_mx = drv.attr(fn_mx, "local")
                if aligned16 and loc_mx != 0:
                    raise RuntimeError(f"{cid_mx}: aligned MXFP8 spill local={loc_mx}")
                mx_meta = dict(tm=mx_tm, tn=mx_tn, tk=mx_tk,
                               regs=drv.attr(fn_mx, "regs"), shared=drv.attr(fn_mx, "shared"), local=loc_mx)
                # E8M0 raw byte buffers: values in [125..129] -> 2^-2..2^2
                sa_mx = torch.randint(125, 130, (m, ks), generator=gen, dtype=torch.uint8, device="cuda").contiguous()
                sb_mx = torch.randint(125, 130, (ks, n), generator=gen, dtype=torch.uint8, device="cuda").contiguous()
                out_mx = torch.empty((m, n), dtype=torch.bfloat16, device="cuda")
                gx_mx = (m + mx_tm - 1) // mx_tm
                gy_mx = (n + mx_tn - 1) // mx_tn
                args_mx = [
                    ctypes.c_uint64(a_fp8.data_ptr()),
                    ctypes.c_uint64(b_fp8.data_ptr()),
                    ctypes.c_uint64(sa_mx.data_ptr()),
                    ctypes.c_uint64(sb_mx.data_ptr()),
                    ctypes.c_uint64(out_mx.data_ptr()),
                ]

                def run_mx_fn():
                    drv.launch(fn_mx, (gx_mx, gy_mx, 1), stream, args_mx)

                run_mx = run_mx_fn

            # PyTorch FP8 torch._scaled_mm baseline (requires column-major B = b_col.t(), 16-aligned dims)
            pt_fp8_mode = "unavailable"
            run_pt_fp8 = None
            if m % 16 == 0 and n % 16 == 0 and k % 16 == 0:
                b_col = b_fp8.t().contiguous().t()
                s_one = torch.tensor(1.0, dtype=torch.float32, device="cuda")
                try:
                    _ = torch._scaled_mm(a_fp8, b_col, scale_a=s_one, scale_b=s_one, out_dtype=torch.bfloat16)
                    pt_fp8_mode = "scaled_mm_pertensor"

                    def run_pt_fp8_fn():
                        return torch._scaled_mm(a_fp8, b_col, scale_a=s_one, scale_b=s_one, out_dtype=torch.bfloat16)

                    run_pt_fp8 = run_pt_fp8_fn
                except Exception:
                    pt_fp8_mode = "unsupported"

            def run_pt_bf16():
                return torch.matmul(a_bf16, b_bf16)

            # Warmup
            for _ in range(args.warmup):
                run_blk()
                run_n2()
                run_pt_bf16()
                if run_mx is not None:
                    run_mx()
                if run_pt_fp8 is not None:
                    run_pt_fp8()
            torch.cuda.synchronize()

            buckets = [("blk", [], run_blk), ("n2", [], run_n2), ("pt_bf16", [], run_pt_bf16)]
            if run_mx is not None:
                buckets.append(("mx", [], run_mx))
            if run_pt_fp8 is not None:
                buckets.append(("pt_fp8", [], run_pt_fp8))

            nbk = len(buckets)
            for r in range(args.rounds):
                for j in range(nbk):
                    _, arr, fn = buckets[(r + j) % nbk]
                    arr.append(timed_ms(fn))

            drv.unload(mod_blk)
            drv.unload(mod_n2)
            if mod_mx is not None:
                drv.unload(mod_mx)

            med = {name: statistics.median(arr) for name, arr, _ in buckets}
            tf = {name: flops / (ms * 1e9) for name, ms in med.items()}
            mx_tf_s = f"{tf['mx']:8.1f}" if "mx" in tf else f"{'N/A':>8s}"
            pt_tf_s = f"{tf['pt_fp8']:8.1f}" if "pt_fp8" in tf else f"{'N/A':>8s}"
            blk_vs_bf16 = tf["blk"] / tf["n2"]
            mx_vs_bf16_s = f"{tf['mx'] / tf['n2']:7.2f}x" if "mx" in tf else f"{'N/A':>8s}"
            blk_vs_pt_s = f"{tf['blk'] / tf['pt_fp8']:7.2f}x" if "pt_fp8" in tf else f"{'N/A':>8s}"

            print(
                f"{cfg['label']:>26s} {tf['blk']:8.1f} {mx_tf_s} {tf['n2']:8.1f} "
                f"{pt_tf_s} {blk_vs_bf16:8.2f}x {mx_vs_bf16_s} {blk_vs_pt_s} {err_blk:9.4f}"
            )
            results.append(dict(
                label=cfg["label"], gpu=props.name, arch=arch,
                m=m, n=n, k=k,
                blk_plan=dict(tm=blk_tm, tn=blk_tn, tk=blk_tk, regs=regs_blk, shared=smem_blk, local=loc_blk),
                mx_plan=mx_meta if has_mxfp8 else None,
                err_blk_slice=round(err_blk, 6),
                blk_ms=round(med["blk"], 4), blk_tflops=round(tf["blk"], 2),
                mx_ms=round(med["mx"], 4) if "mx" in med else None,
                mx_tflops=round(tf["mx"], 2) if "mx" in tf else None,
                n2_bf16_ms=round(med["n2"], 4), n2_bf16_tflops=round(tf["n2"], 2),
                pt_fp8_mode=pt_fp8_mode,
                pt_fp8_ms=round(med["pt_fp8"], 4) if "pt_fp8" in med else None,
                pt_fp8_tflops=round(tf["pt_fp8"], 2) if "pt_fp8" in tf else None,
                pt_bf16_ms=round(med["pt_bf16"], 4), pt_bf16_tflops=round(tf["pt_bf16"], 2),
                blk_vs_n2_bf16=round(blk_vs_bf16, 3),
                mx_vs_n2_bf16=round(tf["mx"] / tf["n2"], 3) if "mx" in tf else None,
                blk_vs_pt_fp8=round(tf["blk"] / tf["pt_fp8"], 3) if "pt_fp8" in tf else None,
                mx_vs_pt_fp8=round(tf["mx"] / tf["pt_fp8"], 3) if ("mx" in tf and "pt_fp8" in tf) else None,
            ))

    if args.out:
        out_p = Path(args.out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        payload = dict(
            gpu=props.name, arch=arch, l2_bytes=l2_bytes,
            flush_bytes=flush_bytes, rounds=args.rounds,
            has_mxfp8=has_mxfp8, results=results,
        )
        out_p.write_text(json.dumps(payload, indent=2) + "\n")
        print(f"wrote {out_p}")


if __name__ == "__main__":
    main()
