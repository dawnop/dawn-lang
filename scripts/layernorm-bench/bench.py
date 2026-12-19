#!/usr/bin/env python3
"""Cold-L2 effective HBM bandwidth and latency benchmark for GPU P0 N10.

Measures LayerNorm (layernorm_record) and Fused Residual+LayerNorm
(residual_layernorm_record) after an explicit 2x L2 cache flush, comparing
against PyTorch torch.nn.functional.layer_norm (pure) and eager
F.layer_norm(x + residual, ...) (fused) on identical BF16 inputs.

Reports per configuration:
  - Register count and LOCAL_SIZE_BYTES (enforcing zero spills)
  - Max absolute error vs independent FP64 reference
  - Median cold-L2 latency (us) over alternating paired rounds
  - Effective HBM bandwidth (GB/s) from theoretical minimum traffic
    B_eff = rows * dim * (sizeof(D) * (2 if fused else 1) + sizeof(O))
            + dim * 4 * (2 if has_beta else 1)
  - Speedup vs PyTorch (pt_us / dawn_us)

This harness lives outside TILE_PATHS (scripts/tile-gpu-diff/inputs.py) and is
run manually on target GPUs so timing edits never invalidate device ledgers.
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


def build_recorder(work_dir, dawn_bin, dawnc_bin, cc_bin, std_dir):
    proj = work_dir / "rec_proj"
    (proj / "src").mkdir(parents=True, exist_ok=True)
    shutil.copy(ROOT / "scripts/tile-golden/families/layernorm/kernels.dawn", proj / "src/main.dawn")
    (proj / "dawn.toml").write_text(
        'schema = 1\n'
        'name = "ln_rec"\n\n'
        '[deps]\n'
        f'tileir = "{ROOT / "packages/tileir"}"\n'
        f'tileref = "{ROOT / "packages/tileref"}"\n'
    )
    if dawnc_bin:
        c_out = work_dir / "ln_rec.c"
        bin_out = work_dir / "ln_rec"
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


def record_and_assemble(rec_cmd, tileiras, arch, out_dir, cid, kind, rows, dim, in_dt, out_dt):
    out_dir.mkdir(parents=True, exist_ok=True)
    cmd = rec_cmd + [
        "--layernorm-bench-record", arch, str(out_dir), cid, kind,
        str(rows), str(dim), in_dt, out_dt,
    ]
    subprocess.run(cmd, capture_output=True, text=True, check=True)
    tbc = out_dir / f"{cid}.tilebc"
    cb = out_dir / f"{cid}.cubin"
    subprocess.run(
        [str(tileiras), "--gpu-name", arch, "-O3", "-o", str(cb), str(tbc)],
        check=True, capture_output=True, text=True,
    )
    return cb.read_bytes()


def parse_args():
    ap = argparse.ArgumentParser(description="Cold-L2 LayerNorm and Fused Residual+LayerNorm benchmark")
    ap.add_argument("--rows", type=int, default=4096)
    ap.add_argument("--dims", default="768,1024,3072,4096,5120,8192,12288",
                    help="Comma-separated hidden dimensions")
    ap.add_argument("--modes", default="ln:bf16:bf16,ln:bf16:f32,res:bf16:bf16,res:bf16:f32",
                    help="Comma-separated kind:in_dt:out_dt entries")
    ap.add_argument("--eps", type=float, default=1e-5)
    ap.add_argument("--rounds", type=int, default=15)
    ap.add_argument("--warmup", type=int, default=3)
    ap.add_argument("--dawn-bin", default=str(ROOT / "bin/dawn"))
    ap.add_argument("--dawnc", default=os.environ.get("DAWNC_BIN", ""))
    ap.add_argument("--std-dir", default=str(ROOT / "std"))
    ap.add_argument("--cc", default=os.environ.get("CC", "clang-18"))
    ap.add_argument("--tileiras", default=os.environ.get("TILEIRAS", "tileiras"))
    ap.add_argument("--out", default="")
    return ap.parse_args()


def torch_dtype(torch, name):
    return dict(bf16=torch.bfloat16, f16=torch.float16, f32=torch.float32)[name]


def dtype_bytes(name):
    return dict(bf16=2, f16=2, f32=4)[name]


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

    dims = [int(d) for d in args.dims.split(",") if d.strip()]
    modes = [tuple(m.strip().split(":")) for m in args.modes.split(",") if m.strip()]
    rows = args.rows
    eps = float(args.eps)

    def flush_l2():
        flush_buf.zero_()

    def timed_ms(fn):
        flush_l2()
        ev0 = torch.cuda.Event(enable_timing=True)
        ev1 = torch.cuda.Event(enable_timing=True)
        ev0.record()
        fn()
        ev1.record()
        torch.cuda.synchronize()
        return ev0.elapsed_time(ev1)

    results = []
    with tempfile.TemporaryDirectory(prefix="ln-bench-") as td:
        work = Path(td)
        rec_cmd = build_recorder(work, args.dawn_bin, args.dawnc, args.cc, args.std_dir)
        stream = torch.cuda.current_stream().cuda_stream

        print(f"GPU: {props.name} ({arch}), L2={l2_bytes / (1024 * 1024):.1f} MiB, "
              f"flush={flush_bytes / (1024 * 1024):.1f} MiB, rows={rows}, rounds={args.rounds}")
        header = (
            f"{'mode':>15s} {'dim':>6s} {'regs':>4s} {'spill':>5s} "
            f"{'max_err':>9s} {'dawn_us':>9s} {'dawn_GBs':>9s} "
            f"{'pt_us':>9s} {'pt_GBs':>9s} {'vs_pt':>7s}"
        )
        print(header)
        print("-" * len(header))

        for kind, in_dt, out_dt in modes:
            fused = kind == "res"
            has_beta = kind != "nobias"
            for dim in dims:
                cid = f"lnb_{kind}_{in_dt}_{out_dt}_d{dim}"
                cubin = record_and_assemble(
                    rec_cmd, args.tileiras, arch, work / "cubins", cid, kind, rows, dim, in_dt, out_dt
                )
                mod = drv.load(cubin)
                fn = drv.function(mod, cid)
                regs = drv.attr(fn, "regs")
                local_bytes = drv.attr(fn, "local")
                if local_bytes != 0:
                    drv.unload(mod)
                    raise RuntimeError(f"{cid}: LOCAL_SIZE_BYTES={local_bytes} != 0")

                gen = torch.Generator(device="cuda").manual_seed(20261218 + dim)
                x = torch.randn((rows, dim), generator=gen, dtype=torch_dtype(torch, in_dt), device="cuda")
                res = torch.randn((rows, dim), generator=gen, dtype=torch_dtype(torch, in_dt), device="cuda") if fused else None
                gamma = (1.0 + 0.25 * torch.randn((dim,), generator=gen, dtype=torch.float32, device="cuda"))
                beta = (0.125 * torch.randn((dim,), generator=gen, dtype=torch.float32, device="cuda")) if has_beta else None
                out = torch.empty((rows, dim), dtype=torch_dtype(torch, out_dt), device="cuda")

                pt_gamma = gamma.to(torch_dtype(torch, in_dt)) if (in_dt == out_dt and in_dt != "f32") else gamma
                pt_beta = (beta.to(torch_dtype(torch, in_dt)) if (in_dt == out_dt and in_dt != "f32") else beta) if has_beta else None

                eps_c = ctypes.c_float(eps)
                if kind == "nobias":
                    arg_objs = [
                        ctypes.c_uint64(x.data_ptr()),
                        ctypes.c_uint64(gamma.data_ptr()),
                        eps_c,
                        ctypes.c_uint64(out.data_ptr()),
                    ]
                elif fused:
                    arg_objs = [
                        ctypes.c_uint64(x.data_ptr()),
                        ctypes.c_uint64(res.data_ptr()),
                        ctypes.c_uint64(gamma.data_ptr()),
                        ctypes.c_uint64(beta.data_ptr()),
                        eps_c,
                        ctypes.c_uint64(out.data_ptr()),
                    ]
                else:
                    arg_objs = [
                        ctypes.c_uint64(x.data_ptr()),
                        ctypes.c_uint64(gamma.data_ptr()),
                        ctypes.c_uint64(beta.data_ptr()),
                        eps_c,
                        ctypes.c_uint64(out.data_ptr()),
                    ]

                def run_dawn():
                    drv.launch(fn, (rows, 1, 1), stream, arg_objs)

                def run_pt():
                    if fused:
                        if out_dt == "f32":
                            h = x.float() + res.float()
                            return F.layer_norm(h, (dim,), gamma, beta, eps)
                        h = x + res
                        return F.layer_norm(h, (dim,), pt_gamma, pt_beta, eps)
                    if out_dt == "f32" and in_dt != "f32":
                        return F.layer_norm(x.float(), (dim,), gamma, beta, eps)
                    return F.layer_norm(x, (dim,), pt_gamma, pt_beta, eps)

                # Independent FP64 accuracy check
                run_dawn()
                torch.cuda.synchronize()
                h64 = (x.double() + res.double()) if fused else x.double()
                mean64 = h64.mean(dim=-1, keepdim=True)
                var64 = ((h64 - mean64) ** 2).mean(dim=-1, keepdim=True)
                ref64 = ((h64 - mean64) / torch.sqrt(var64 + eps)) * gamma.double()
                if has_beta:
                    ref64 = ref64 + beta.double()
                ref_q = ref64.to(torch_dtype(torch, out_dt)).double()
                max_abs_err = float((out.double() - ref_q).abs().max().item())

                for _ in range(args.warmup):
                    run_dawn()
                    run_pt()
                torch.cuda.synchronize()

                dawn_ms = []
                pt_ms = []
                for r in range(args.rounds):
                    if r % 2 == 0:
                        dawn_ms.append(timed_ms(run_dawn))
                        pt_ms.append(timed_ms(run_pt))
                    else:
                        pt_ms.append(timed_ms(run_pt))
                        dawn_ms.append(timed_ms(run_dawn))

                drv.unload(mod)

                d_us = statistics.median(dawn_ms) * 1000.0
                p_us = statistics.median(pt_ms) * 1000.0
                b_eff = (
                    rows * dim * (dtype_bytes(in_dt) * (2 if fused else 1) + dtype_bytes(out_dt))
                    + dim * 4 * (2 if has_beta else 1)
                )
                d_gbs = b_eff / (d_us * 1e3)
                p_gbs = b_eff / (p_us * 1e3)
                speedup = p_us / d_us

                mode_s = f"{kind}:{in_dt}->{out_dt}"
                print(
                    f"{mode_s:>15s} {dim:6d} {regs:4d} {local_bytes:5d} "
                    f"{max_abs_err:9.6f} {d_us:9.2f} {d_gbs:9.1f} "
                    f"{p_us:9.2f} {p_gbs:9.1f} {speedup:6.2f}x"
                )
                results.append(dict(
                    gpu=props.name,
                    arch=arch,
                    kind=kind,
                    in_dt=in_dt,
                    out_dt=out_dt,
                    rows=rows,
                    dim=dim,
                    regs=regs,
                    local_bytes=local_bytes,
                    max_abs_err=round(max_abs_err, 7),
                    dawn_us=round(d_us, 3),
                    dawn_gb_s=round(d_gbs, 2),
                    pt_us=round(p_us, 3),
                    pt_gb_s=round(p_gbs, 2),
                    vs_pytorch=round(speedup, 3),
                ))

    if args.out:
        payload = dict(
            gpu=props.name,
            arch=arch,
            l2_bytes=l2_bytes,
            flush_bytes=flush_bytes,
            rows=rows,
            eps=eps,
            rounds=args.rounds,
            results=results,
        )
        out_path = Path(args.out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(payload, indent=2) + "\n")
        print(f"wrote {out_path}")


if __name__ == "__main__":
    main()
