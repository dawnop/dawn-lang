#!/usr/bin/env python3
"""Compile and link split native compiler units for mutant contract harnesses.

Why this script exists separately from `scripts/cc-units.sh`:
`scripts/cc-units.sh` is part of the frozen `BUILDER_FILES` closure in
`scripts/native_seed/inputs.py`, so changing it alters the native seed
compilation identity and forces full bootstrap re-qualification. Mutant
contract harnesses (`export-surface`, `pipe-contract`, `adt-reuse`, `rc-view`)
build dozens of throwaway single-file compiler variants during testing, never
seed or release artifacts. Keeping their fast C compilation path in this
standalone helper preserves `BUILDER_FILES` untouched while giving every
mutant harness:

  - selectable optimization level (`--opt O0|O1|O2`) matching probe density,
  - precompiled `dawn_rt.o` reuse (`--compile-rt-obj` / `--rt-obj`),
  - a content-addressed `.o` cache (`--cache-dir`) keyed by compiler version
    fingerprint, optimization level, sorted semantic flags, all headers in
    `UNITS_DIR` (`dawn_prog.h`), `dawn_rt.h`, and the translation unit bytes,
  - atomic cache writes (`tmp` + `os.replace`) plus per-key in-flight locks so
    concurrent mutant workers share one cache with zero corruption and zero
    duplicate compilation of unchanged translation units, and
  - deterministic link order: `tu*.c` sorted by ASCII filename (or `main.c`),
    then `dawn_rt.o`, then any `EXTRA.c` arguments in order, never completion
    order.

Usage:
  scripts/cc-mutant-units.py --self-test
  scripts/cc-mutant-units.py [--opt O0|O1|O2] [--runtime DIR] --compile-rt-obj OUT.o
  scripts/cc-mutant-units.py [--opt O0|O1|O2] [--cache-dir DIR] [--rt-obj PATH]
                             [--jobs N] [--runtime DIR] -o OUT UNITS_DIR [EXTRA.c ...]
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import errno
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


VALID_OPTS = ("O0", "O1", "O2")
LOCK_POLL_SECONDS = 0.02
LOCK_STALE_SECONDS = 600.0


def fail(message: str, code: int = 1) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(code)


def default_runtime_dir() -> Path:
    return Path(__file__).resolve().parents[1] / "runtime" / "c"


def resolve_cc() -> str:
    cc = os.environ.get("CC") or "cc"
    resolved = shutil.which(cc)
    if resolved:
        return resolved
    p = Path(cc)
    if p.is_file() and os.access(p, os.X_OK):
        return str(p.resolve())
    fail(f"C compiler not found or not executable: {cc}", code=2)
    raise AssertionError("unreachable")


def cc_fingerprint(cc_path: str) -> str:
    proc = subprocess.run(
        [cc_path, "--version"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )
    if proc.returncode != 0:
        fail(f"failed to query C compiler version ({cc_path}): {proc.stdout.strip()}", code=2)
    h = hashlib.sha256()
    h.update(cc_path.encode("utf-8"))
    h.update(b"\0")
    h.update(proc.stdout.encode("utf-8", errors="replace"))
    return h.hexdigest()


def semantic_flags(opt: str) -> list[str]:
    return [
        "-std=c11",
        "-Wno-parentheses-equality",
        f"-{opt}",
        "-fwrapv",
        "-fexceptions",
        "-fno-strict-aliasing",
        "-ffp-contract=off",
        "-pthread",
    ]


def validate_runtime(rt_dir: Path) -> None:
    if not rt_dir.is_dir() or not (rt_dir / "dawn_rt.c").is_file() or not (rt_dir / "dawn_rt.h").is_file():
        fail(f"runtime-input: --runtime must contain dawn_rt.c and dawn_rt.h: {rt_dir}", code=2)


def collect_unit_sources(units_dir: Path) -> list[Path]:
    if not units_dir.is_dir():
        fail(f"units directory does not exist: {units_dir}", code=2)
    tus = sorted(
        (p for p in units_dir.iterdir() if p.is_file() and p.name.startswith("tu") and p.name.endswith(".c")),
        key=lambda p: p.name.encode("utf-8"),
    )
    if tus:
        return tus
    main_c = units_dir / "main.c"
    if main_c.is_file():
        return [main_c]
    fail(f"{units_dir} holds no translation unit (tu*.c or main.c)", code=1)
    raise AssertionError("unreachable")


def header_bundle_digest(units_dir: Path, rt_dir: Path) -> str:
    h = hashlib.sha256()
    unit_headers = sorted(
        (p for p in units_dir.iterdir() if p.is_file() and p.name.endswith(".h")),
        key=lambda p: p.name.encode("utf-8"),
    )
    for hdr in unit_headers:
        h.update(b"U:")
        h.update(hdr.name.encode("utf-8"))
        h.update(b"\0")
        h.update(hdr.read_bytes())
        h.update(b"\0")
    rt_h = rt_dir / "dawn_rt.h"
    h.update(b"R:dawn_rt.h\0")
    h.update(rt_h.read_bytes())
    return h.hexdigest()


def unit_cache_key(
    cc_fp: str,
    opt: str,
    sorted_flags: list[str],
    hdr_digest: str,
    src: Path,
) -> str:
    h = hashlib.sha256()
    h.update(cc_fp.encode("utf-8"))
    h.update(b"\0")
    h.update(opt.encode("utf-8"))
    h.update(b"\0")
    h.update("\0".join(sorted_flags).encode("utf-8"))
    h.update(b"\0")
    h.update(hdr_digest.encode("utf-8"))
    h.update(b"\0")
    h.update(src.read_bytes())
    return h.hexdigest()


def pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def lock_is_stale(lock_path: Path) -> bool:
    try:
        st = lock_path.stat()
    except FileNotFoundError:
        return False
    age = time.time() - st.st_mtime
    if age > LOCK_STALE_SECONDS:
        return True
    try:
        raw = lock_path.read_text(encoding="utf-8").strip()
        pid = int(raw.split()[0]) if raw else 0
    except (OSError, ValueError):
        return age > 5.0
    if pid > 0 and not pid_alive(pid):
        return True
    return False


def acquire_key_lock(cache_dir: Path, key: str) -> tuple[bool, Path]:
    """Try to acquire per-key lock or wait for an in-flight peer to finish.

    Returns (owned_lock, lock_path). If owned_lock is False, the cached object
    already exists on disk and the caller should copy it directly.
    """
    cached = cache_dir / f"{key}.o"
    lock_path = cache_dir / f"{key}.lock"
    while True:
        if cached.is_file():
            return False, lock_path
        try:
            fd = os.open(str(lock_path), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
        except OSError as exc:
            if exc.errno != errno.EEXIST:
                raise
            if lock_is_stale(lock_path):
                try:
                    lock_path.unlink()
                except FileNotFoundError:
                    pass
                continue
            time.sleep(LOCK_POLL_SECONDS)
            continue
        try:
            os.write(fd, f"{os.getpid()}\n".encode("ascii"))
        finally:
            os.close(fd)
        if cached.is_file():
            try:
                lock_path.unlink()
            except FileNotFoundError:
                pass
            return False, lock_path
        return True, lock_path


def compile_one(
    cc_path: str,
    compile_flags: list[str],
    src: Path,
    obj_dst: Path,
    cache_dir: Path | None,
    key: str | None,
) -> tuple[str, int, str]:
    if cache_dir is not None and key is not None:
        cached = cache_dir / f"{key}.o"
        if cached.is_file():
            shutil.copy2(cached, obj_dst)
            return ("hit", 0, "")
        owned, lock_path = acquire_key_lock(cache_dir, key)
        if not owned:
            shutil.copy2(cached, obj_dst)
            return ("hit", 0, "")
        try:
            proc = subprocess.run(
                [cc_path, *compile_flags, "-c", str(src), "-o", str(obj_dst)],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                errors="replace",
            )
            if proc.returncode != 0:
                return ("miss", proc.returncode, proc.stdout)
            tmp_cache = cache_dir / f"{key}.{os.getpid()}.{time.time_ns()}.tmp"
            try:
                shutil.copy2(obj_dst, tmp_cache)
                os.replace(tmp_cache, cached)
            finally:
                if tmp_cache.exists():
                    try:
                        tmp_cache.unlink()
                    except OSError:
                        pass
            return ("miss", 0, "")
        finally:
            try:
                lock_path.unlink()
            except FileNotFoundError:
                pass

    proc = subprocess.run(
        [cc_path, *compile_flags, "-c", str(src), "-o", str(obj_dst)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )
    return ("nocache", proc.returncode, proc.stdout if proc.returncode != 0 else "")


def compile_rt_obj(cc_path: str, opt: str, rt_dir: Path, out_obj: Path) -> None:
    validate_runtime(rt_dir)
    out_obj.parent.mkdir(parents=True, exist_ok=True)
    flags = semantic_flags(opt) + ["-I", str(rt_dir)]
    tmp_obj = out_obj.parent / f".{out_obj.name}.{os.getpid()}.tmp"
    try:
        proc = subprocess.run(
            [cc_path, *flags, "-c", str(rt_dir / "dawn_rt.c"), "-o", str(tmp_obj)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if proc.returncode != 0:
            sys.stderr.write(proc.stdout)
            fail(f"failed to compile dawn_rt.c into {out_obj}", code=1)
        os.replace(tmp_obj, out_obj)
    finally:
        if tmp_obj.exists():
            try:
                tmp_obj.unlink()
            except OSError:
                pass


def build_units(
    *,
    cc_path: str,
    opt: str,
    runtime_dir: Path,
    units_dir: Path,
    extra_srcs: list[Path],
    out_bin: Path,
    jobs: int,
    cache_dir: Path | None,
    rt_obj: Path | None,
) -> tuple[int, int]:
    validate_runtime(runtime_dir)
    unit_srcs = collect_unit_sources(units_dir)
    for extra in extra_srcs:
        if not extra.is_file():
            fail(f"extra C source does not exist: {extra}", code=2)
    if rt_obj is not None and not rt_obj.is_file():
        fail(f"--rt-obj does not exist: {rt_obj}", code=2)

    sem_flags = semantic_flags(opt)
    sorted_sem = sorted(sem_flags)
    compile_flags = [*sem_flags, "-I", str(units_dir), "-I", str(runtime_dir)]
    link_flags = [*sem_flags, "-I", str(runtime_dir)]

    cc_fp: str | None = None
    hdr_digest: str | None = None
    if cache_dir is not None:
        cache_dir.mkdir(parents=True, exist_ok=True)
        cc_fp = cc_fingerprint(cc_path)
        hdr_digest = header_bundle_digest(units_dir, runtime_dir)

    with tempfile.TemporaryDirectory(prefix="cc-mutant-units-") as td:
        objdir = Path(td)
        # Build fixed link order: tu*.c (ASCII sorted), then dawn_rt.o, then extra C files.
        compile_tasks: list[tuple[int, int, Path, Path, str | None]] = []
        ordered_objs: list[Path] = []

        for idx, src in enumerate(unit_srcs):
            obj = objdir / f"u_{idx:04d}.o"
            ordered_objs.append(obj)
            key = (
                unit_cache_key(cc_fp, opt, sorted_sem, hdr_digest, src)
                if (cache_dir is not None and cc_fp is not None and hdr_digest is not None)
                else None
            )
            compile_tasks.append((src.stat().st_size, idx, src, obj, key))

        if rt_obj is not None:
            ordered_objs.append(rt_obj)
        else:
            rt_c = runtime_dir / "dawn_rt.c"
            obj = objdir / "rt.o"
            ordered_objs.append(obj)
            key = (
                unit_cache_key(cc_fp, opt, sorted_sem, hdr_digest, rt_c)
                if (cache_dir is not None and cc_fp is not None and hdr_digest is not None)
                else None
            )
            compile_tasks.append((rt_c.stat().st_size, len(unit_srcs), rt_c, obj, key))

        for e_idx, extra in enumerate(extra_srcs):
            obj = objdir / f"x_{e_idx:04d}.o"
            ordered_objs.append(obj)
            key = (
                unit_cache_key(cc_fp, opt, sorted_sem, hdr_digest, extra)
                if (cache_dir is not None and cc_fp is not None and hdr_digest is not None)
                else None
            )
            compile_tasks.append((extra.stat().st_size, len(unit_srcs) + 1 + e_idx, extra, obj, key))

        # LPT scheduling for compile; link order stays strictly `ordered_objs`.
        compile_tasks.sort(key=lambda item: (-item[0], item[1]))

        def run_item(item: tuple[int, int, Path, Path, str | None]) -> tuple[str, int, str]:
            _, _, src, obj, key = item
            return compile_one(cc_path, compile_flags, src, obj, cache_dir, key)

        if jobs == 1 or len(compile_tasks) <= 1:
            results = [run_item(it) for it in compile_tasks]
        else:
            with ThreadPoolExecutor(max_workers=jobs) as pool:
                results = list(pool.map(run_item, compile_tasks))

        for _, rc, err in results:
            if rc != 0:
                if err:
                    sys.stderr.write(err)
                fail(f"compiling the units in {units_dir}", code=1)

        hits = sum(1 for st, _, _ in results if st == "hit")
        misses = sum(1 for st, _, _ in results if st != "hit")

        out_bin.parent.mkdir(parents=True, exist_ok=True)
        link = subprocess.run(
            [cc_path, *link_flags, "-o", str(out_bin), *(str(o) for o in ordered_objs), "-lm"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        if link.returncode != 0:
            sys.stderr.write(link.stdout)
            fail(f"linking {out_bin}", code=1)

        return hits, misses


def run_self_test() -> int:
    cc_path = resolve_cc()
    script_path = Path(__file__).resolve()

    with tempfile.TemporaryDirectory(prefix="cc-mutant-units-selftest-") as td:
        work = Path(td)
        rt = work / "rt"
        rt.mkdir()
        (rt / "dawn_rt.h").write_text(
            "#ifndef TEST_RT_H\n#define TEST_RT_H\nint rt_base(void);\n#endif\n",
            encoding="utf-8",
        )
        (rt / "dawn_rt.c").write_text(
            '#include "dawn_rt.h"\nint rt_base(void) { return 100; }\n',
            encoding="utf-8",
        )

        def write_units(udir: Path, hdr_val: int, u0_val: int, u1_val: int) -> None:
            udir.mkdir(parents=True, exist_ok=True)
            (udir / "dawn_prog.h").write_text(
                f"#ifndef DAWN_PROG_H\n#define DAWN_PROG_H\n"
                f"#define PROG_BIAS {hdr_val}\n"
                f"int f0(void);\nint f1(void);\n#endif\n",
                encoding="utf-8",
            )
            (udir / "tu00.c").write_text(
                f'#include "dawn_prog.h"\n#include "dawn_rt.h"\n'
                f"int f0(void) {{ return {u0_val} + PROG_BIAS + rt_base(); }}\n",
                encoding="utf-8",
            )
            (udir / "tu01.c").write_text(
                f'#include <stdio.h>\n#include "dawn_prog.h"\n'
                f"int f1(void) {{ return {u1_val}; }}\n"
                f'int main(void) {{ printf("%d\\n", f0() + f1()); return 0; }}\n',
                encoding="utf-8",
            )

        def run_bin(bin_path: Path) -> str:
            p = subprocess.run([str(bin_path)], capture_output=True, text=True, check=True)
            return p.stdout.strip()

        cache = work / "cache"
        rt_o = work / "dawn_rt.o"
        compile_rt_obj(cc_path, "O0", rt, rt_o)
        assert rt_o.is_file(), "precompiled rt_o missing"

        # 1. Cold build: 0 hits, 2 misses.
        u_a = work / "u_a"
        write_units(u_a, hdr_val=1, u0_val=10, u1_val=2)
        b_a = work / "bin_a"
        hits, misses = build_units(
            cc_path=cc_path, opt="O0", runtime_dir=rt, units_dir=u_a,
            extra_srcs=[], out_bin=b_a, jobs=2, cache_dir=cache, rt_obj=rt_o,
        )
        assert (hits, misses) == (0, 2), f"expected cold (0, 2), got {(hits, misses)}"
        assert run_bin(b_a) == "113"

        # 2. Second copy in a DIFFERENT directory: 2/2 cache hits!
        u_b = work / "u_b"
        write_units(u_b, hdr_val=1, u0_val=10, u1_val=2)
        b_b = work / "bin_b"
        hits, misses = build_units(
            cc_path=cc_path, opt="O0", runtime_dir=rt, units_dir=u_b,
            extra_srcs=[], out_bin=b_b, jobs=2, cache_dir=cache, rt_obj=rt_o,
        )
        assert (hits, misses) == (2, 0), f"expected warm (2, 0), got {(hits, misses)}"
        assert run_bin(b_b) == "113"

        # 3. Single TU mutation: 1 hit (tu00.c), 1 miss (tu01.c), updated output.
        u_c = work / "u_c"
        write_units(u_c, hdr_val=1, u0_val=10, u1_val=9)
        b_c = work / "bin_c"
        hits, misses = build_units(
            cc_path=cc_path, opt="O0", runtime_dir=rt, units_dir=u_c,
            extra_srcs=[], out_bin=b_c, jobs=2, cache_dir=cache, rt_obj=rt_o,
        )
        assert (hits, misses) == (1, 1), f"expected partial (1, 1), got {(hits, misses)}"
        assert run_bin(b_c) == "120"

        # 4. Header mutation (`dawn_prog.h`) MUST invalidate all units (0 hits, 2 misses).
        u_d = work / "u_d"
        write_units(u_d, hdr_val=50, u0_val=10, u1_val=2)
        b_d = work / "bin_d"
        hits, misses = build_units(
            cc_path=cc_path, opt="O0", runtime_dir=rt, units_dir=u_d,
            extra_srcs=[], out_bin=b_d, jobs=2, cache_dir=cache, rt_obj=rt_o,
        )
        assert (hits, misses) == (0, 2), f"expected header-invalidated (0, 2), got {(hits, misses)}"
        assert run_bin(b_d) == "162"

        # 5. Runtime header mutation (`dawn_rt.h`) MUST invalidate cache too.
        rt2 = work / "rt2"
        rt2.mkdir()
        (rt2 / "dawn_rt.h").write_text(
            "#ifndef TEST_RT_H\n#define TEST_RT_H\n#define RT_EXTRA 7\nint rt_base(void);\n#endif\n",
            encoding="utf-8",
        )
        (rt2 / "dawn_rt.c").write_text(
            '#include "dawn_rt.h"\nint rt_base(void) { return 100 + RT_EXTRA; }\n',
            encoding="utf-8",
        )
        b_e = work / "bin_e"
        hits, misses = build_units(
            cc_path=cc_path, opt="O0", runtime_dir=rt2, units_dir=u_a,
            extra_srcs=[], out_bin=b_e, jobs=2, cache_dir=cache, rt_obj=None,
        )
        assert (hits, misses) == (0, 3), f"expected rt.h-invalidated (0, 3), got {(hits, misses)}"
        assert run_bin(b_e) == "120"

        # 6. Concurrent multi-process compilation sharing an EMPTY cache (in-flight lock safety).
        conc_cache = work / "conc_cache"
        conc_dirs = []
        for i in range(6):
            ud = work / f"conc_{i}"
            write_units(ud, hdr_val=3, u0_val=20, u1_val=i)
            conc_dirs.append((ud, work / f"conc_bin_{i}", str(100 + 3 + 20 + i)))

        def run_worker(spec: tuple[Path, Path, str]) -> str:
            ud, ob, want = spec
            p = subprocess.run(
                [
                    sys.executable, "-B", str(script_path),
                    "--opt", "O1", "--cache-dir", str(conc_cache),
                    "--runtime", str(rt), "--jobs", "1",
                    "-o", str(ob), str(ud),
                ],
                capture_output=True, text=True,
            )
            assert p.returncode == 0, f"concurrent worker failed: {p.stderr}"
            got = run_bin(ob)
            assert got == want, f"concurrent output mismatch: got {got}, want {want}"
            return got

        with ThreadPoolExecutor(max_workers=6) as pool:
            list(pool.map(run_worker, conc_dirs))
        leftover_locks = list(conc_cache.glob("*.lock")) + list(conc_cache.glob("*.tmp"))
        assert not leftover_locks, f"leftover lock/tmp files: {leftover_locks}"

        # 7. Fail-closed negative controls (bad opt, bad jobs, missing rt, empty units, broken C).
        bad_units = work / "bad_c"
        write_units(bad_units, hdr_val=1, u0_val=1, u1_val=1)
        (bad_units / "tu00.c").write_text("this is not valid C syntax ;;;;\n", encoding="utf-8")
        empty_units = work / "empty_units"
        empty_units.mkdir()
        bad_cases = [
            ["--opt", "O3", "-o", str(work / "x"), str(u_a)],
            ["--jobs", "0", "-o", str(work / "x"), str(u_a)],
            ["--runtime", str(work / "no_rt"), "-o", str(work / "x"), str(u_a)],
            ["--rt-obj", str(work / "no_rt.o"), "--runtime", str(rt), "-o", str(work / "x"), str(u_a)],
            ["--runtime", str(rt), "-o", str(work / "x"), str(empty_units)],
            ["--runtime", str(rt), "--cache-dir", str(cache), "-o", str(work / "x"), str(bad_units)],
        ]
        for argv in bad_cases:
            p = subprocess.run(
                [sys.executable, "-B", str(script_path), *argv],
                capture_output=True, text=True,
            )
            assert p.returncode != 0, f"expected fail-closed non-zero for {argv}"

    print("OK: cc-mutant-units.py self-test passed (cache hits, header invalidation, concurrency, fail-closed)")
    return 0


def parse_args(argv: list[str]) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description="Compile split native mutant units with shared .o caching.")
    ap.add_argument("--self-test", action="store_true", help="Run built-in cache, concurrency, and fail-closed self-test.")
    ap.add_argument("--opt", default="O2", help="Optimization level: O0, O1, or O2 (default: O2).")
    ap.add_argument("--cache-dir", default="", help="Optional shared directory for content-addressed .o caching.")
    ap.add_argument("--rt-obj", default="", help="Optional precompiled dawn_rt.o to link instead of recompiling dawn_rt.c.")
    ap.add_argument("--compile-rt-obj", default="", help="Compile dawn_rt.c into this .o path and exit.")
    ap.add_argument("--jobs", default="1", help="Parallel compile jobs inside this invocation (positive integer, default: 1).")
    ap.add_argument("--runtime", default="", help="Runtime directory holding dawn_rt.c and dawn_rt.h.")
    ap.add_argument("-o", "--output", default="", help="Output native binary path.")
    ap.add_argument("positional", nargs="*", help="UNITS_DIR [EXTRA.c ...]")
    return ap.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    if args.self_test:
        return run_self_test()

    if args.opt not in VALID_OPTS:
        fail(f"invalid --opt '{args.opt}' (must be one of {', '.join(VALID_OPTS)})", code=2)

    if not args.jobs.isdigit() or int(args.jobs) < 1:
        fail(f"invalid --jobs '{args.jobs}' (must be a positive integer)", code=2)
    jobs = int(args.jobs)

    rt_dir = Path(args.runtime) if args.runtime else default_runtime_dir()
    cc_path = resolve_cc()

    if args.compile_rt_obj:
        if args.output or args.positional:
            fail("--compile-rt-obj cannot be combined with -o or UNITS_DIR", code=2)
        compile_rt_obj(cc_path, args.opt, rt_dir, Path(args.compile_rt_obj))
        return 0

    if not args.output or len(args.positional) < 1:
        fail("usage: cc-mutant-units.py [--opt O0|O1|O2] [--cache-dir DIR] [--rt-obj PATH] [--jobs N] [--runtime DIR] -o OUT UNITS_DIR [EXTRA.c ...]", code=2)

    units_dir = Path(args.positional[0])
    extra_srcs = [Path(p) for p in args.positional[1:]]
    cache_dir = Path(args.cache_dir) if args.cache_dir else None
    rt_obj = Path(args.rt_obj) if args.rt_obj else None

    build_units(
        cc_path=cc_path,
        opt=args.opt,
        runtime_dir=rt_dir,
        units_dir=units_dir,
        extra_srcs=extra_srcs,
        out_bin=Path(args.output),
        jobs=jobs,
        cache_dir=cache_dir,
        rt_obj=rt_obj,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
