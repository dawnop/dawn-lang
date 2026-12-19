#!/usr/bin/env python3
"""Cold-L2 effective HBM bandwidth and latency benchmark for GPU P0 N11.

Measures two-stage PagedAttention Split-KV GQA Decode
(paged_split_kv_part_record + reused N8 split_kv_combine_record) after an
explicit 2x L2 cache flush, comparing directly against:
  1. Dawn N8 contiguous Split-KV GQA Decode (quantifying paged block-table
     indirection overhead on identical shapes)
  2. PyTorch F.scaled_dot_product_attention(..., enable_gqa=True) on contiguous
     KV buffers (upper-bound dense reference)

Supports uniform long-context single/batched decode (Llama-3-8B, Llama-3-70B,
Qwen-2.5-7B), shuffled physical page tables, 50% prefix page sharing, and
variable-length mixed batches (e.g. B=16 with seq_lens in [128, 8192]).

Reports effective HBM bandwidth from theoretical minimum traffic only:
  bytes_min = elem_bytes(in_dt) * sum_b (H_q * D + 2 * H_kv * seq_lens[b] * D)
              + elem_bytes(out_dt) * B * H_q * D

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


def record_paged(rec_cmd, tileiras, arch, out_dir, cid, batch, hq, hkv, num_pages, max_blocks, page_size, d, splits):
    out_dir.mkdir(parents=True, exist_ok=True)
    cmd = rec_cmd + [
        "--paged-attn-bench-record", arch, str(out_dir), cid,
        str(batch), str(hq), str(hkv), str(num_pages), str(max_blocks),
        str(page_size), str(d), str(splits), "bf16", "bf16",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, check=True)
    bm = 16
    for line in res.stdout.splitlines():
        if line.startswith(f"pair {cid} "):
            parts = line.split()
            bm = int(parts[12])
    p_cb = assemble(tileiras, arch, out_dir / f"{cid}_part.tilebc", out_dir / f"{cid}_part.cubin")
    c_cb = assemble(tileiras, arch, out_dir / f"{cid}_combine.tilebc", out_dir / f"{cid}_combine.cubin")
    return p_cb, c_cb, bm


def record_n8(rec_cmd, tileiras, arch, out_dir, cid, batch, hq, hkv, cap_kv, d, splits):
    out_dir.mkdir(parents=True, exist_ok=True)
    cmd = rec_cmd + [
        "--split-kv-bench-record", arch, str(out_dir), cid,
        str(batch), str(hq), str(hkv), str(cap_kv), str(d), str(splits), "bf16", "bf16",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, check=True)
    bm = 16
    for line in res.stdout.splitlines():
        if line.startswith(f"pair {cid} "):
            parts = line.split()
            bm = int(parts[10])
    p_cb = assemble(tileiras, arch, out_dir / f"{cid}_part.tilebc", out_dir / f"{cid}_part.cubin")
    c_cb = assemble(tileiras, arch, out_dir / f"{cid}_combine.tilebc", out_dir / f"{cid}_combine.cubin")
    return p_cb, c_cb, bm


def default_cases():
    return [
        # Uniform single/batched Llama-3-8B, Llama-3-70B, Qwen-2.5-7B
        dict(label="llama3_8b_b1_kv8k_p16", batch=1, hq=32, hkv=8, d=128, page_size=16, splits=16, seq_lens=[8192], prefix_share=0.0),
        dict(label="llama3_8b_b1_kv32k_p16", batch=1, hq=32, hkv=8, d=128, page_size=16, splits=16, seq_lens=[32768], prefix_share=0.0),
        dict(label="llama3_8b_b1_kv32k_p32", batch=1, hq=32, hkv=8, d=128, page_size=32, splits=16, seq_lens=[32768], prefix_share=0.0),
        dict(label="llama3_8b_b1_kv32k_p64", batch=1, hq=32, hkv=8, d=128, page_size=64, splits=16, seq_lens=[32768], prefix_share=0.0),
        dict(label="llama3_8b_b8_kv8k_p16", batch=8, hq=32, hkv=8, d=128, page_size=16, splits=4, seq_lens=[8192] * 8, prefix_share=0.5),
        dict(label="llama3_8b_b8_kv8k_p32", batch=8, hq=32, hkv=8, d=128, page_size=32, splits=4, seq_lens=[8192] * 8, prefix_share=0.5),
        dict(label="llama3_8b_b32_kv2k_p16", batch=32, hq=32, hkv=8, d=128, page_size=16, splits=2, seq_lens=[2048] * 32, prefix_share=0.5),
        dict(label="llama3_70b_b1_kv32k_p16", batch=1, hq=64, hkv=8, d=128, page_size=16, splits=16, seq_lens=[32768], prefix_share=0.0),
        dict(label="llama3_70b_b1_kv32k_p64", batch=1, hq=64, hkv=8, d=128, page_size=64, splits=16, seq_lens=[32768], prefix_share=0.0),
        dict(label="qwen25_7b_b1_kv32k_p32", batch=1, hq=28, hkv=4, d=128, page_size=32, splits=32, seq_lens=[32768], prefix_share=0.0),
        # Variable-length mixed batch (B=16, seq_lens spread across [128, 8192])
        dict(
            label="llama3_8b_b16_varlen_p16",
            batch=16, hq=32, hkv=8, d=128, page_size=16, splits=4,
            seq_lens=[128, 257, 512, 769, 1024, 1537, 2048, 2561, 3072, 3585, 4096, 4609, 5120, 6144, 7169, 8192],
            prefix_share=0.0,
        ),
        dict(
            label="llama3_8b_b16_varlen_p32",
            batch=16, hq=32, hkv=8, d=128, page_size=32, splits=4,
            seq_lens=[128, 257, 512, 769, 1024, 1537, 2048, 2561, 3072, 3585, 4096, 4609, 5120, 6144, 7169, 8192],
            prefix_share=0.0,
        ),
    ]


def parse_args():
    ap = argparse.ArgumentParser(description="Cold-L2 PagedAttention Split-KV GQA Decode benchmark")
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
    with tempfile.TemporaryDirectory(prefix="pa-bench-") as td:
        work = Path(td)
        rec_cmd = build_recorder(
            work, args.dawn_bin, args.dawnc, args.cc, args.std_dir,
            "scripts/tile-golden/families/paged_attn/kernels.dawn", "pa_rec",
        )
        base_rec_cmd = build_recorder(
            work, args.dawn_bin, args.dawnc, args.cc, args.std_dir,
            "scripts/tile-golden/kernels.dawn", "n8_rec",
        )
        stream = torch.cuda.current_stream().cuda_stream

        print(f"GPU: {props.name} ({arch}), L2={l2_bytes / (1024 * 1024):.1f} MiB, "
              f"flush={flush_bytes / (1024 * 1024):.1f} MiB, rounds={args.rounds}")
        header = (
            f"{'case':>26s} {'regs':>4s} {'spill':>5s} {'max_err':>8s} "
            f"{'n11_us':>8s} {'n11_GBs':>8s} {'n8_us':>8s} {'vs_n8':>7s} "
            f"{'pt_us':>8s} {'vs_pt':>7s}"
        )
        print(header)
        print("-" * len(header))

        for ci, cfg in enumerate(default_cases()):
            batch = cfg["batch"]
            hq = cfg["hq"]
            hkv = cfg["hkv"]
            g = hq // hkv
            d = cfg["d"]
            page_size = cfg["page_size"]
            splits = cfg["splits"]
            seq_lens = cfg["seq_lens"]
            max_kv = max(seq_lens)
            max_blocks = (max_kv + page_size - 1) // page_size
            uniform = len(set(seq_lens)) == 1
            share_blocks = int(min(seq_lens) // page_size * cfg["prefix_share"]) if batch > 1 and cfg["prefix_share"] > 0 else 0

            # Allocate physical page table (shuffled + optional prefix sharing)
            total_unique = share_blocks + sum(((lv + page_size - 1) // page_size) - share_blocks for lv in seq_lens)
            num_pages = max(total_unique + 2, max_blocks)
            perm = torch.randperm(num_pages, generator=torch.Generator().manual_seed(20261218 + ci)).tolist()
            shared_ids = perm[:share_blocks]
            cursor = share_blocks
            bt_rows = []
            for lv in seq_lens:
                used = (lv + page_size - 1) // page_size
                row = list(shared_ids)
                for _ in range(used - share_blocks):
                    row.append(perm[cursor])
                    cursor += 1
                while len(row) < max_blocks:
                    row.append(perm[-1])
                bt_rows.append(row)

            cid = f"pab_{ci}"
            p_cb, c_cb, bm = record_paged(
                rec_cmd, args.tileiras, arch, work / "cubins", cid,
                batch, hq, hkv, num_pages, max_blocks, page_size, d, splits,
            )
            mod_p = drv.load(p_cb)
            mod_c = drv.load(c_cb)
            fn_p = drv.function(mod_p, f"{cid}_part")
            fn_c = drv.function(mod_c, f"{cid}_combine")
            regs = drv.attr(fn_p, "regs")
            local_p = drv.attr(fn_p, "local")
            local_c = drv.attr(fn_c, "local")
            if local_c != 0:
                raise RuntimeError(f"{cid}: unexpected combine spill local_c={local_c}")
            if page_size >= 32 and local_p != 0:
                raise RuntimeError(f"{cid}: unexpected spill for page_size={page_size}: local_p={local_p}")

            gen = torch.Generator(device="cuda").manual_seed(1218 + ci)
            q = (torch.randn((batch, hq, 1, d), generator=gen, dtype=torch.bfloat16, device="cuda") * 0.5).contiguous()
            kv_pool = (torch.randn((2, num_pages, hkv, page_size, d), generator=gen, dtype=torch.bfloat16, device="cuda") * 0.5).contiguous()
            bt = torch.tensor(bt_rows, dtype=torch.int32, device="cuda").contiguous()
            sl = torch.tensor(seq_lens, dtype=torch.int32, device="cuda").contiguous()
            o_part = torch.empty((batch * hkv * splits, g, d), dtype=torch.float32, device="cuda")
            lse_part = torch.empty((batch * hkv * splits, g, 1), dtype=torch.float32, device="cuda")
            out_n11 = torch.empty((batch * hkv, g, d), dtype=torch.bfloat16, device="cuda")

            gx = (g + bm - 1) // bm
            bhkv = batch * hkv
            bhkv_s = bhkv * splits
            args_p = [
                ctypes.c_uint64(q.data_ptr()),
                ctypes.c_uint64(kv_pool.data_ptr()),
                ctypes.c_uint64(bt.data_ptr()),
                ctypes.c_uint64(sl.data_ptr()),
                ctypes.c_uint64(o_part.data_ptr()),
                ctypes.c_uint64(lse_part.data_ptr()),
            ]
            args_c = [
                ctypes.c_uint64(o_part.data_ptr()),
                ctypes.c_uint64(lse_part.data_ptr()),
                ctypes.c_uint64(out_n11.data_ptr()),
            ]

            def run_n11():
                drv.launch(fn_p, (gx, 1, bhkv_s), stream, args_p)
                drv.launch(fn_c, (gx, 1, bhkv), stream, args_c)

            # Materialize contiguous K/V for exact accuracy verification, PyTorch SDPA, and N8 comparison
            k_cont = torch.zeros((batch, hkv, max_kv, d), dtype=torch.bfloat16, device="cuda")
            v_cont = torch.zeros((batch, hkv, max_kv, d), dtype=torch.bfloat16, device="cuda")
            for b in range(batch):
                used = (seq_lens[b] + page_size - 1) // page_size
                pages_t = bt[b, :used].long()
                kb = kv_pool[0, pages_t].permute(1, 0, 2, 3).reshape(hkv, used * page_size, d)[:, :seq_lens[b], :]
                vb = kv_pool[1, pages_t].permute(1, 0, 2, 3).reshape(hkv, used * page_size, d)[:, :seq_lens[b], :]
                k_cont[b, :, :seq_lens[b], :] = kb
                v_cont[b, :, :seq_lens[b], :] = vb

            # Independent FP32 accuracy check on paged vs materialized contiguous
            run_n11()
            torch.cuda.synchronize()
            q_ref = q.reshape(batch, hkv, g, d).float()
            out_ref = torch.empty_like(q_ref)
            scale = 1.0 / math.sqrt(d)
            for b in range(batch):
                lv = seq_lens[b]
                kb = k_cont[b, :, :lv, :].float()
                vb = v_cont[b, :, :lv, :].float()
                s = torch.matmul(q_ref[b], kb.transpose(-1, -2)) * scale
                w = torch.softmax(s, dim=-1)
                out_ref[b] = torch.matmul(w, vb)
            max_abs_err = float((out_n11.reshape(batch, hkv, g, d).float() - out_ref).abs().max().item())

            # Optional N8 contiguous baseline (uniform shapes or padded cap_kv for varlen)
            n8_id = f"n8b_{ci}"
            n8_p_cb, n8_c_cb, n8_bm = record_n8(
                base_rec_cmd, args.tileiras, arch, work / "cubins", n8_id,
                batch, hq, hkv, max_kv, d, splits,
            )
            mod_n8p = drv.load(n8_p_cb)
            mod_n8c = drv.load(n8_c_cb)
            fn_n8p = drv.function(mod_n8p, f"{n8_id}_part")
            fn_n8c = drv.function(mod_n8c, f"{n8_id}_combine")
            out_n8 = torch.empty_like(out_n11)
            n8_gx = (g + n8_bm - 1) // n8_bm
            n8_kv_c = ctypes.c_int32(max_kv)
            args_n8p = [
                ctypes.c_uint64(q.data_ptr()),
                ctypes.c_uint64(k_cont.data_ptr()),
                ctypes.c_uint64(v_cont.data_ptr()),
                ctypes.c_uint64(o_part.data_ptr()),
                ctypes.c_uint64(lse_part.data_ptr()),
                n8_kv_c,
            ]
            args_n8c = [
                ctypes.c_uint64(o_part.data_ptr()),
                ctypes.c_uint64(lse_part.data_ptr()),
                ctypes.c_uint64(out_n8.data_ptr()),
            ]

            def run_n8():
                drv.launch(fn_n8p, (n8_gx, 1, bhkv_s), stream, args_n8p)
                drv.launch(fn_n8c, (n8_gx, 1, bhkv), stream, args_n8c)

            if uniform:
                def run_pt():
                    return F.scaled_dot_product_attention(q, k_cont, v_cont, enable_gqa=True)
            else:
                attn_mask = torch.zeros((batch, 1, 1, max_kv), dtype=torch.bool, device="cuda")
                for b, lv in enumerate(seq_lens):
                    attn_mask[b, :, :, :lv] = True
                def run_pt():
                    return F.scaled_dot_product_attention(q, k_cont, v_cont, attn_mask=attn_mask, enable_gqa=True)

            for _ in range(args.warmup):
                run_n11()
                run_n8()
                run_pt()
            torch.cuda.synchronize()

            n11_ms, n8_ms, pt_ms = [], [], []
            for r in range(args.rounds):
                order = (r % 3)
                fns = [(n11_ms, run_n11), (n8_ms, run_n8), (pt_ms, run_pt)]
                for k_i in range(3):
                    bucket, fn = fns[(order + k_i) % 3]
                    bucket.append(timed_ms(fn))

            drv.unload(mod_p)
            drv.unload(mod_c)
            drv.unload(mod_n8p)
            drv.unload(mod_n8c)

            d_us = statistics.median(n11_ms) * 1000.0
            n8_us = statistics.median(n8_ms) * 1000.0
            p_us = statistics.median(pt_ms) * 1000.0
            bytes_min = 2 * sum(hq * d + 2 * hkv * lv * d for lv in seq_lens) + 2 * batch * hq * d
            d_gbs = bytes_min / (d_us * 1e3)
            vs_n8 = n8_us / d_us
            vs_pt = p_us / d_us

            print(
                f"{cfg['label']:>26s} {regs:4d} {local_p:5d} {max_abs_err:8.5f} "
                f"{d_us:8.2f} {d_gbs:8.1f} {n8_us:8.2f} {vs_n8:6.2f}x "
                f"{p_us:8.2f} {vs_pt:6.2f}x"
            )
            results.append(dict(
                label=cfg["label"],
                gpu=props.name,
                arch=arch,
                batch=batch,
                hq=hq,
                hkv=hkv,
                d=d,
                page_size=page_size,
                splits=splits,
                uniform=uniform,
                prefix_share=cfg["prefix_share"],
                total_kv_tokens=sum(seq_lens),
                regs=regs,
                local_bytes=local_p,
                max_abs_err=round(max_abs_err, 6),
                n11_us=round(d_us, 3),
                n11_gb_s=round(d_gbs, 2),
                n8_us=round(n8_us, 3),
                vs_n8=round(vs_n8, 3),
                pt_us=round(p_us, 3),
                vs_pytorch=round(vs_pt, 3),
            ))

    if args.out:
        payload = dict(
            gpu=props.name,
            arch=arch,
            l2_bytes=l2_bytes,
            flush_bytes=flush_bytes,
            rounds=args.rounds,
            results=results,
        )
        out_path = Path(args.out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(payload, indent=2) + "\n")
        print(f"wrote {out_path}")


if __name__ == "__main__":
    main()
