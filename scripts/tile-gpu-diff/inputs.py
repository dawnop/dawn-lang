#!/usr/bin/env python3
"""Two-layer content-addressed digests for GPU layer-2 ledgers.

Layer 1 (`shared_base_hash(rev, toolchain_name)`): hashes shared Tile IR
backend/runtime inputs, shared harness scripts, global manifest rules, and
the target machine's toolchain file (plus shared wheel pins from
`toolchain.txt`), isolating per-machine driver upgrades from other cards.

Layer 2 (`family_hash(rev, family_id)`): hashes a single operator family's
manifest entry, owned files, golden `.tilebc` payloads, family directories,
and declared read-only cross-family dependencies.

Top-level Merkle root (`digest(rev)`): hashes `shared_base_hash(rev,
"toolchain.txt")` together with every sorted `family_hash(rev, k)` into a
12-hex digest, preserving the contract consumed by `scripts/tile-prep/`.

Run with `--audit-coverage` to prove every tracked file under
`scripts/tile-golden/` and `scripts/tile-gpu-diff/` has a unique owner,
`--check-ledgers` to verify per-family ledger files under
`scripts/tile-gpu-diff/ledgers/<gpu>/`, `--changed` to list stale families,
or `--selftest` to execute all nine fail-closed negative controls.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
MANIFEST_REL = "scripts/tile-gpu-diff/families.json"
TILE_PATHS = [
    "packages/tileir",
    "packages/tileref",
    "std/bytes.dawn",
    "std/gpu.dawn",
    "std/narrow.dawn",
    "scripts/tile-golden",
    "scripts/tile-gpu-diff",
]
LEGACY_LEDGER = re.compile(r"^scripts/tile-gpu-diff/ledger(-[^/]*)?\.txt$")
FAMILY_LEDGER_PREFIX = "scripts/tile-gpu-diff/ledgers/"
DOC = re.compile(r"\.md$")
BEGIN = "=== DAWN_RT_GPU_BEGIN ==="
END = "=== DAWN_RT_GPU_END ==="
GPU_NAME_RE = re.compile(r"^sm_(\d+)$")
BLOCKED_RE = re.compile(r"^blocked:[A-Za-z_.0-9]+@[a-z]+$")
SKIPPED_FLOOR_RE = re.compile(r"^skipped:arch_floor@(sm_\d+)$")
BASE_DIGEST_RE = re.compile(r"\bbase=([0-9a-f]{12})\b")
FAMILY_DIGEST_RE = re.compile(r"\bfamily=([0-9a-f]{12})\b")


def _git(repo: pathlib.Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
    )


def _git_out(repo: pathlib.Path, *args: str) -> str:
    res = _git(repo, *args)
    if res.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed: {res.stderr.strip()}")
    return res.stdout


def _git_show(repo: pathlib.Path, rev: str, rel: str) -> str:
    return _git_out(repo, "show", f"{rev}:{rel}")


def _ls_tree(repo: pathlib.Path, rev: str, paths: list[str]) -> dict[str, tuple[str, str]]:
    if not paths:
        return {}
    out = _git_out(repo, "ls-tree", "-r", "-z", rev, "--", *paths)
    entries: dict[str, tuple[str, str]] = {}
    for rec in out.split("\0"):
        if not rec:
            continue
        meta, path = rec.split("\t", 1)
        mode, _kind, oid = meta.split()
        entries[path] = (mode, oid)
    return entries


def arch_level(gpu_name: str) -> int:
    m = GPU_NAME_RE.match(gpu_name)
    if not m:
        raise ValueError(f"invalid gpu-name: {gpu_name!r}")
    return int(m.group(1))


def load_manifest(rev: str = "HEAD", repo: pathlib.Path = ROOT) -> dict:
    raw = _git_show(repo, rev, MANIFEST_REL)
    data = json.loads(raw)
    if data.get("schema") != 1:
        raise RuntimeError(f"{MANIFEST_REL}: unsupported schema {data.get('schema')!r}")
    return data


def list_families(rev: str = "HEAD", repo: pathlib.Path = ROOT) -> list[str]:
    return list(load_manifest(rev, repo=repo)["families"].keys())


def parse_toolchain(text: str) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        parts = s.split(None, 1)
        if len(parts) == 2 and parts[0] != "wheel":
            values[parts[0]] = parts[1].strip()
    return values


def _wheel_lines(text: str) -> list[str]:
    return sorted(
        ln.strip()
        for ln in text.splitlines()
        if ln.strip().startswith("wheel ")
    )


def _gpu_rt_slice(rev: str, repo: pathlib.Path) -> str:
    rt = _git_show(repo, rev, "runtime/c/dawn_rt.c")
    if BEGIN not in rt or END not in rt:
        raise RuntimeError(
            f"runtime/c/dawn_rt.c at {rev} is missing {BEGIN} or {END}"
        )
    return rt[rt.index(BEGIN):rt.index(END)]


def _canonical_json(obj: object) -> bytes:
    return json.dumps(obj, sort_keys=True, separators=(",", ":")).encode("utf-8")


def _update_tree(h: "hashlib._Hash", entries: dict[str, tuple[str, str]], paths: list[str]) -> None:
    for path in sorted(paths):
        if path not in entries:
            raise RuntimeError(f"missing git tree entry: {path}")
        mode, oid = entries[path]
        h.update(f"{mode} {oid}\t{path}\n".encode("utf-8"))


def shared_base_hash(
    rev: str = "HEAD",
    toolchain: str = "toolchain.txt",
    repo: pathlib.Path = ROOT,
) -> str:
    manifest = load_manifest(rev, repo=repo)
    toolchains = manifest["toolchains"]
    if toolchain not in toolchains:
        raise RuntimeError(
            f"unknown toolchain {toolchain!r}; expected one of {sorted(toolchains)}"
        )
    h = hashlib.sha256()
    global_slice = {
        "schema": manifest["schema"],
        "shared_base_repo": manifest["shared_base_repo"],
        "shared_base_tile": manifest["shared_base_tile"],
        "toolchains": toolchains,
        "non_device": manifest["non_device"],
    }
    h.update(b"manifest-global\0" + _canonical_json(global_slice) + b"\0")

    repo_entries = _ls_tree(repo, rev, manifest["shared_base_repo"])
    repo_paths = [p for p in repo_entries if not DOC.search(p)]
    h.update(b"shared-base-repo\0")
    _update_tree(h, repo_entries, repo_paths)

    tile_paths = list(manifest["shared_base_tile"])
    tile_entries = _ls_tree(repo, rev, tile_paths)
    h.update(b"shared-base-tile\0")
    _update_tree(h, tile_entries, tile_paths)

    tc_rel = f"scripts/tile-golden/{toolchain}"
    tc_text = _git_show(repo, rev, tc_rel)
    h.update(f"toolchain:{toolchain}\0".encode("utf-8"))
    h.update(tc_text.encode("utf-8") + b"\0")

    default_tc_text = tc_text if toolchain == "toolchain.txt" else _git_show(
        repo, rev, "scripts/tile-golden/toolchain.txt"
    )
    h.update(b"shared-wheels\0")
    for w in _wheel_lines(default_tc_text):
        h.update(w.encode("utf-8") + b"\n")

    h.update(b"\0runtime/c/dawn_rt.c\0")
    h.update(_gpu_rt_slice(rev, repo).encode("utf-8"))
    return h.hexdigest()[:12]


DEFAULT_KERNEL_SOURCE = "scripts/tile-golden/kernels.dawn"


def family_kernel_source(manifest: dict, family_id: str) -> str:
    families = manifest["families"]
    if family_id not in families:
        raise RuntimeError(f"unknown family {family_id!r}")
    return families[family_id].get("kernel_source", DEFAULT_KERNEL_SOURCE)


def kernel_source_for_stem(manifest: dict, stem: str) -> str:
    for fam, entry in manifest["families"].items():
        if stem in entry.get("tilebc_stems", []):
            return family_kernel_source(manifest, fam)
    return DEFAULT_KERNEL_SOURCE


def _family_file_paths(
    manifest: dict,
    family_id: str,
    all_tile_entries: dict[str, tuple[str, str]],
) -> tuple[list[str], list[str]]:
    families = manifest["families"]
    if family_id not in families:
        raise RuntimeError(f"unknown family {family_id!r}")
    entry = families[family_id]
    owned: set[str] = set(entry.get("owns", []))
    ksrc = entry.get("kernel_source", DEFAULT_KERNEL_SOURCE)
    if ksrc != DEFAULT_KERNEL_SOURCE:
        owned.add(ksrc)
    for stem in entry.get("tilebc_stems", []):
        owned.add(f"scripts/tile-golden/{stem}.tilebc")
    for prefix in entry.get("dir_prefixes", []):
        if not prefix.endswith("/"):
            raise RuntimeError(f"family {family_id}: dir_prefix {prefix!r} must end with '/'")
        for path in all_tile_entries:
            if path.startswith(prefix) and not DOC.search(path) and not path.endswith(".mlir"):
                owned.add(path)
    extra: set[str] = set(entry.get("extra_inputs", []))
    return sorted(owned), sorted(extra)


def family_hash(
    rev: str = "HEAD",
    family_id: str = "",
    repo: pathlib.Path = ROOT,
) -> str:
    manifest = load_manifest(rev, repo=repo)
    if family_id not in manifest["families"]:
        raise RuntimeError(f"unknown family {family_id!r}")
    entry = manifest["families"][family_id]
    tile_entries = _ls_tree(repo, rev, ["scripts/tile-golden", "scripts/tile-gpu-diff"])
    owned, extra = _family_file_paths(manifest, family_id, tile_entries)
    h = hashlib.sha256()
    h.update(f"family:{family_id}\0".encode("utf-8"))
    h.update(_canonical_json(entry) + b"\0")
    h.update(b"owned\0")
    _update_tree(h, tile_entries, owned)
    if extra:
        h.update(b"extra\0")
        _update_tree(h, tile_entries, extra)
    return h.hexdigest()[:12]


def digest(rev: str = "HEAD", repo: pathlib.Path = ROOT) -> str:
    manifest = load_manifest(rev, repo=repo)
    base = shared_base_hash(rev, "toolchain.txt", repo=repo)
    parts = [base]
    for fam in sorted(manifest["families"].keys()):
        parts.append(f"{fam}:{family_hash(rev, fam, repo=repo)}")
    return hashlib.sha256("\n".join(parts).encode("utf-8")).hexdigest()[:12]


def audit_coverage(rev: str = "HEAD", repo: pathlib.Path = ROOT) -> list[str]:
    problems: list[str] = []
    manifest = load_manifest(rev, repo=repo)
    tile_entries = _ls_tree(repo, rev, ["scripts/tile-golden", "scripts/tile-gpu-diff"])
    tracked = set(tile_entries.keys())

    owners: dict[str, list[str]] = {}

    def claim(path: str, owner: str) -> None:
        owners.setdefault(path, []).append(owner)

    claim(MANIFEST_REL, "manifest")
    for p in manifest["shared_base_tile"]:
        if p not in tracked:
            problems.append(f"shared_base_tile missing from git tree: {p}")
        claim(p, "shared_base")

    for tc_name in manifest["toolchains"]:
        p = f"scripts/tile-golden/{tc_name}"
        if p not in tracked:
            problems.append(f"toolchain file missing from git tree: {p}")
        claim(p, f"toolchain:{tc_name}")

    for p in manifest["non_device"]:
        if p not in tracked:
            problems.append(f"non_device file missing from git tree: {p}")
        claim(p, "non_device")

    registered_stems: set[str] = set()
    dir_prefixes: list[tuple[str, str]] = []
    for fam, entry in manifest["families"].items():
        floor = entry.get("arch_floor", "sm_86")
        try:
            arch_level(floor)
        except ValueError as err:
            problems.append(f"family {fam}: {err}")
        for p in entry.get("owns", []):
            if p not in tracked:
                problems.append(f"family {fam}: owned file missing from git tree: {p}")
            claim(p, f"family:{fam}")
        ksrc = entry.get("kernel_source", DEFAULT_KERNEL_SOURCE)
        if ksrc != DEFAULT_KERNEL_SOURCE:
            if ksrc not in tracked:
                problems.append(f"family {fam}: kernel_source missing from git tree: {ksrc}")
            if ksrc in manifest["shared_base_tile"]:
                problems.append(f"family {fam}: kernel_source {ksrc} must not be in shared_base_tile")
            in_owns = ksrc in entry.get("owns", [])
            in_dirs = any(ksrc.startswith(pref) for pref in entry.get("dir_prefixes", []) if pref.endswith("/"))
            if not in_owns and not in_dirs:
                claim(ksrc, f"family:{fam}")
        for stem in entry.get("tilebc_stems", []):
            tb = f"scripts/tile-golden/{stem}.tilebc"
            if tb not in tracked:
                problems.append(f"family {fam}: tilebc missing from git tree: {tb}")
            claim(tb, f"family:{fam}")
            registered_stems.add(stem)
        for prefix in entry.get("dir_prefixes", []):
            if not prefix.endswith("/"):
                problems.append(f"family {fam}: dir_prefix {prefix!r} must end with '/'")
            else:
                dir_prefixes.append((fam, prefix))
        for p in entry.get("extra_inputs", []):
            if p not in tracked:
                problems.append(f"family {fam}: extra_input missing from git tree: {p}")

    for path in sorted(tracked):
        if LEGACY_LEDGER.match(path) or path.startswith(FAMILY_LEDGER_PREFIX) or DOC.search(path):
            continue
        if path.startswith("scripts/tile-golden/") and path.endswith(".mlir"):
            rest = path.removeprefix("scripts/tile-golden/")
            if "/" not in rest and rest.removesuffix(".mlir") in registered_stems:
                claim(path, "non_device:mlir")
                continue
        matched_dirs = [fam for fam, pref in dir_prefixes if path.startswith(pref)]
        if matched_dirs:
            for fam in matched_dirs:
                if path.endswith(".mlir"):
                    claim(path, f"non_device:dir_mlir:{fam}")
                else:
                    claim(path, f"family:{fam}")

    for path, who in sorted(owners.items()):
        if len(who) > 1:
            problems.append(f"duplicate ownership for {path}: {', '.join(who)}")

    for path in sorted(tracked):
        if LEGACY_LEDGER.match(path) or path.startswith(FAMILY_LEDGER_PREFIX) or DOC.search(path):
            continue
        if path not in owners:
            problems.append(f"unregistered orphan file: {path}")

    return problems


def check_single_family_ledger(
    family_id: str,
    toolchain: str,
    rev: str = "HEAD",
    repo: pathlib.Path = ROOT,
    manifest: dict | None = None,
    base_digest: str | None = None,
    fam_digest: str | None = None,
    tc_values: dict[str, str] | None = None,
) -> tuple[list[str], str | None]:
    manifest = manifest if manifest is not None else load_manifest(rev, repo=repo)
    if tc_values is None:
        tc_values = parse_toolchain(_git_show(repo, rev, f"scripts/tile-golden/{toolchain}"))
    gpu_name = tc_values.get("gpu-name", "").strip()
    want_driver = tc_values.get("driver", "").strip()
    want_tileiras = tc_values.get("tileiras", "").strip()
    declared_floor = manifest["families"][family_id].get("arch_floor", "sm_86")
    base_digest = base_digest or shared_base_hash(rev, toolchain, repo=repo)
    fam_digest = fam_digest or family_hash(rev, family_id, repo=repo)

    rel = f"{FAMILY_LEDGER_PREFIX}{gpu_name}/{family_id}.txt"
    path = repo / rel
    if not path.is_file():
        return [f"{rel}: missing ledger file for family {family_id} on {gpu_name}"], None

    lines = [
        ln
        for ln in path.read_text(encoding="utf-8").splitlines()
        if ln.strip() and not ln.lstrip().startswith("#")
    ]
    if not lines:
        return [f"{rel}: ledger has no entry lines"], None

    raw_line = lines[-1]
    head_part, sep, note = raw_line.partition("#")
    fields = head_part.split()
    if len(fields) != 6:
        return [f"{rel}: last line has {len(fields)} fields, expected 6: {raw_line!r}"], None
    commit, date_s, driver, tileiras, gpu, verdict = fields
    problems: list[str] = []

    if not re.fullmatch(r"[0-9a-f]{7,40}", commit):
        problems.append(f"{rel}: invalid commit id {commit!r}")
    try:
        when = datetime.date.fromisoformat(date_s)
        if when > datetime.datetime.now(datetime.timezone.utc).date() + datetime.timedelta(days=1):
            problems.append(f"{rel}: date {date_s} is in the future")
    except ValueError:
        problems.append(f"{rel}: invalid date {date_s!r}")

    if driver != want_driver:
        problems.append(
            f"{rel}: recorded driver {driver!r} != {toolchain} driver {want_driver!r}"
        )
    if tileiras != want_tileiras:
        problems.append(
            f"{rel}: recorded tileiras {tileiras!r} != {toolchain} tileiras {want_tileiras!r}"
        )
    if gpu != gpu_name:
        problems.append(
            f"{rel}: recorded gpu-name {gpu!r} != {toolchain} gpu-name {gpu_name!r}"
        )

    if verdict == "pass":
        pass
    elif BLOCKED_RE.match(verdict):
        pass
    elif SKIPPED_FLOOR_RE.match(verdict):
        claimed_floor = SKIPPED_FLOOR_RE.match(verdict).group(1)
        if claimed_floor != declared_floor:
            problems.append(
                f"{rel}: skipped arch_floor {claimed_floor} does not match declared "
                f"arch_floor {declared_floor} for {family_id}"
            )
        elif arch_level(gpu_name) >= arch_level(declared_floor):
            problems.append(
                f"{rel}: undeclared skip {verdict!r} on {gpu_name} (arch_floor is "
                f"{declared_floor}; family must run on {gpu_name})"
            )
    else:
        problems.append(
            f"{rel}: invalid verdict {verdict!r} (expected pass, blocked:<kind>@<stage>, "
            f"or legal skipped:arch_floor@<floor>)"
        )

    m_base = BASE_DIGEST_RE.search(note) if sep else None
    m_fam = FAMILY_DIGEST_RE.search(note) if sep else None
    if not m_base:
        problems.append(f"{rel}: missing base=<12hex> digest in note")
    elif m_base.group(1) != base_digest:
        problems.append(
            f"{rel}: base={m_base.group(1)} != HEAD shared_base_hash {base_digest}"
        )
    if not m_fam:
        problems.append(f"{rel}: missing family=<12hex> digest in note")
    elif m_fam.group(1) != fam_digest:
        problems.append(
            f"{rel}: family={m_fam.group(1)} != HEAD family_hash({family_id}) {fam_digest}"
        )

    if problems:
        return problems, None
    return [], (
        f"PASS  ledger[{gpu_name}/{family_id}]: base={base_digest} family={fam_digest} "
        f"({commit}, {date_s}, driver {driver}, tileiras {tileiras}, {verdict})"
    )


def check_ledgers(
    rev: str = "HEAD",
    toolchains: list[str] | None = None,
    repo: pathlib.Path = ROOT,
) -> tuple[list[str], list[str]]:
    problems = audit_coverage(rev, repo=repo)
    passes: list[str] = []
    manifest = load_manifest(rev, repo=repo)
    tcs = toolchains if toolchains is not None else ["toolchain.txt"]
    for tc in tcs:
        tc_values = parse_toolchain(_git_show(repo, rev, f"scripts/tile-golden/{tc}"))
        base_digest = shared_base_hash(rev, tc, repo=repo)
        for fam in manifest["families"]:
            fam_digest = family_hash(rev, fam, repo=repo)
            fam_problems, msg = check_single_family_ledger(
                fam,
                tc,
                rev=rev,
                repo=repo,
                manifest=manifest,
                base_digest=base_digest,
                fam_digest=fam_digest,
                tc_values=tc_values,
            )
            problems.extend(fam_problems)
            if msg:
                passes.append(msg)
    return problems, passes


def changed_families(
    rev: str = "HEAD",
    toolchain: str = "toolchain.txt",
    repo: pathlib.Path = ROOT,
) -> list[str]:
    manifest = load_manifest(rev, repo=repo)
    tc_values = parse_toolchain(_git_show(repo, rev, f"scripts/tile-golden/{toolchain}"))
    base_digest = shared_base_hash(rev, toolchain, repo=repo)
    stale: list[str] = []
    for fam in manifest["families"]:
        fam_digest = family_hash(rev, fam, repo=repo)
        problems, _ = check_single_family_ledger(
            fam,
            toolchain,
            rev=rev,
            repo=repo,
            manifest=manifest,
            base_digest=base_digest,
            fam_digest=fam_digest,
            tc_values=tc_values,
        )
        if problems:
            stale.append(fam)
    return stale


def dirty_paths_for(
    family_id: str,
    toolchain: str = "toolchain.txt",
    repo: pathlib.Path = ROOT,
) -> list[str]:
    manifest = load_manifest("HEAD", repo=repo)
    tile_entries = _ls_tree(repo, "HEAD", ["scripts/tile-golden", "scripts/tile-gpu-diff"])
    owned, extra = _family_file_paths(manifest, family_id, tile_entries)
    watch = set(manifest["shared_base_repo"])
    watch.update(manifest["shared_base_tile"])
    watch.add(MANIFEST_REL)
    watch.add("runtime/c/dawn_rt.c")
    watch.add(f"scripts/tile-golden/{toolchain}")
    watch.add("scripts/tile-golden/toolchain.txt")
    watch.update(owned)
    watch.update(extra)
    prefixes = list(manifest["families"][family_id].get("dir_prefixes", []))
    watch.update(prefixes)
    status = _git_out(repo, "status", "--porcelain", "--", *sorted(watch))
    dirty: list[str] = []
    for ln in status.splitlines():
        if not ln.strip():
            continue
        p = ln[3:].split(" -> ")[-1].strip()
        if LEGACY_LEDGER.match(p) or p.startswith(FAMILY_LEDGER_PREFIX) or DOC.search(p):
            continue
        dirty.append(ln)
    return dirty


def _init_fixture_repo(tmp: pathlib.Path) -> pathlib.Path:
    repo = tmp / "repo"
    repo.mkdir()
    _git_out(repo, "init", "-q")
    _git_out(repo, "config", "user.name", "test")
    _git_out(repo, "config", "user.email", "test@example.com")

    def write(rel: str, text: str) -> None:
        p = repo / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")

    write("packages/tileir/src/ir.dawn", "pub fn ir() -> Int = 1\n")
    write("packages/tileref/src/ref.dawn", "pub fn ref_fn() -> Int = 1\n")
    write("std/bytes.dawn", "pub fn b() -> Int = 1\n")
    write("std/gpu.dawn", "pub fn g() -> Int = 1\n")
    write("std/narrow.dawn", "pub fn n() -> Int = 1\n")
    write(
        "runtime/c/dawn_rt.c",
        f"// head\n{BEGIN}\nint gpu_rt(void) {{ return 0; }}\n{END}\n// tail\n",
    )
    write("scripts/tile-golden/kernels.dawn", "// kernels\n")
    write("scripts/tile-golden/install-tileiras.sh", "#!/bin/sh\n")
    write("scripts/tile-golden/mutate.py", "MUTATIONS = {}\n")
    write("scripts/tile-golden/scaled-combinations.py", "# scaled\n")
    write("scripts/tile-golden/run.sh", "#!/bin/sh\n")
    write("scripts/tile-golden/vadd.tilebc", "bc-vadd")
    write("scripts/tile-golden/vadd.mlir", "mlir-vadd")
    write("scripts/tile-golden/alpha.tilebc", "bc-alpha")
    write("scripts/tile-golden/alpha.mlir", "mlir-alpha")
    write("scripts/tile-golden/beta.tilebc", "bc-beta")
    write("scripts/tile-golden/beta.mlir", "mlir-beta")
    write(
        "scripts/tile-golden/toolchain.txt",
        "bytecode 13.4\ntileiras 13.5.37\ngpu-name sm_86\n"
        "wheel nvidia-cuda-tileiras==13.5.37 sha256=aaa\ndriver 617.42\n",
    )
    write(
        "scripts/tile-golden/toolchain-sm90.txt",
        "bytecode 13.4\ntileiras 13.5.37\ngpu-name sm_90\ndriver 580.95.05\n",
    )
    write(
        "scripts/tile-golden/toolchain-sm100.txt",
        "bytecode 13.4\ntileiras 13.5.37\ngpu-name sm_100\ndriver 580.159.04\n",
    )
    write("scripts/tile-gpu-diff/inputs.py", "# inputs\n")
    write("scripts/tile-gpu-diff/run.sh", "#!/bin/sh\n")
    write("scripts/tile-gpu-diff/fold_verdict.sh", "#!/bin/sh\n")
    write("scripts/tile-gpu-diff/mutate.py", "# mutate\n")
    write("scripts/tile-gpu-diff/rounding.dawn", "// rounding\n")
    write("scripts/tile-gpu-diff/rounding_cases.py", "# rounding\n")
    write("scripts/tile-gpu-diff/vadd_diff.dawn", "// vadd\n")
    write("scripts/tile-gpu-diff/alpha_diff.dawn", "// alpha\n")
    write("scripts/tile-gpu-diff/beta_diff.dawn", "// beta\n")

    manifest = {
        "schema": 1,
        "shared_base_repo": [
            "packages/tileir",
            "packages/tileref",
            "std/bytes.dawn",
            "std/gpu.dawn",
            "std/narrow.dawn",
        ],
        "shared_base_tile": [
            "scripts/tile-golden/install-tileiras.sh",
            "scripts/tile-golden/kernels.dawn",
            "scripts/tile-golden/mutate.py",
            "scripts/tile-golden/scaled-combinations.py",
            "scripts/tile-gpu-diff/fold_verdict.sh",
            "scripts/tile-gpu-diff/inputs.py",
            "scripts/tile-gpu-diff/mutate.py",
            "scripts/tile-gpu-diff/rounding.dawn",
            "scripts/tile-gpu-diff/rounding_cases.py",
            "scripts/tile-gpu-diff/run.sh",
        ],
        "toolchains": {
            "toolchain.txt": "sm_86",
            "toolchain-sm90.txt": "sm_90",
            "toolchain-sm100.txt": "sm_100",
        },
        "non_device": ["scripts/tile-golden/run.sh"],
        "families": {
            "core": {
                "arch_floor": "sm_86",
                "owns": ["scripts/tile-gpu-diff/vadd_diff.dawn"],
                "tilebc_stems": ["vadd"],
                "dir_prefixes": [],
                "extra_inputs": [],
            },
            "alpha": {
                "arch_floor": "sm_86",
                "owns": ["scripts/tile-gpu-diff/alpha_diff.dawn"],
                "tilebc_stems": ["alpha"],
                "dir_prefixes": [],
                "extra_inputs": [],
            },
            "beta": {
                "arch_floor": "sm_90",
                "owns": ["scripts/tile-gpu-diff/beta_diff.dawn"],
                "tilebc_stems": ["beta"],
                "dir_prefixes": [],
                "extra_inputs": [],
            },
        },
    }
    write(MANIFEST_REL, json.dumps(manifest, indent=2) + "\n")
    _git_out(repo, "add", ".")
    _git_out(repo, "commit", "-q", "-m", "base")
    return repo


def _write_clean_ledgers(repo: pathlib.Path) -> None:
    commit = _git_out(repo, "rev-parse", "--short=12", "HEAD").strip()
    today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
    cards = [
        ("toolchain.txt", "sm_86", "617.42"),
        ("toolchain-sm90.txt", "sm_90", "580.95.05"),
        ("toolchain-sm100.txt", "sm_100", "580.159.04"),
    ]
    manifest = load_manifest("HEAD", repo=repo)
    for tc, gpu, drv in cards:
        base_d = shared_base_hash("HEAD", tc, repo=repo)
        for fam, entry in manifest["families"].items():
            fam_d = family_hash("HEAD", fam, repo=repo)
            floor = entry["arch_floor"]
            verdict = f"skipped:arch_floor@{floor}" if arch_level(gpu) < arch_level(floor) else "pass"
            p = repo / FAMILY_LEDGER_PREFIX / gpu / f"{fam}.txt"
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(
                f"# ledger {gpu}/{fam}\n"
                f"{commit} {today} {drv} 13.5.37 {gpu} {verdict} # base={base_d} family={fam_d} ok\n",
                encoding="utf-8",
            )


def selftest() -> None:
    """Run all eight fail-closed negative controls in an isolated git repo."""
    with tempfile.TemporaryDirectory(prefix="tile-inputs-selftest-") as td:
        tmp = pathlib.Path(td)
        repo = _init_fixture_repo(tmp)
        _write_clean_ledgers(repo)

        # Baseline control must pass cleanly across all three cards.
        probs, passes = check_ledgers(
            "HEAD", ["toolchain.txt", "toolchain-sm90.txt", "toolchain-sm100.txt"], repo=repo
        )
        assert not probs, f"baseline control failed: {probs}"
        assert len(passes) == 9, f"expected 9 clean ledger passes, got {len(passes)}"
        base_86_0 = shared_base_hash("HEAD", "toolchain.txt", repo=repo)
        base_90_0 = shared_base_hash("HEAD", "toolchain-sm90.txt", repo=repo)
        base_100_0 = shared_base_hash("HEAD", "toolchain-sm100.txt", repo=repo)
        fam_core_0 = family_hash("HEAD", "core", repo=repo)
        fam_alpha_0 = family_hash("HEAD", "alpha", repo=repo)
        fam_beta_0 = family_hash("HEAD", "beta", repo=repo)
        root_0 = digest("HEAD", repo=repo)
        assert len(root_0) == 12
        print("PASS  control: clean baseline (9/9 family ledgers across 3 cards, 0 orphans)")

        def commit_all(msg: str) -> None:
            _git_out(repo, "add", "-A")
            _git_out(repo, "commit", "-q", "-m", msg)

        def reset_base(rev: str) -> None:
            _git_out(repo, "reset", "--hard", "-q", rev)
            _git_out(repo, "clean", "-fdq")
            _write_clean_ledgers(repo)

        base_rev = _git_out(repo, "rev-parse", "HEAD").strip()

        # 1. Tamper shared_base -> all families invalidate.
        (repo / "std/gpu.dawn").write_text("pub fn g() -> Int = 2\n", encoding="utf-8")
        commit_all("tamper base")
        assert shared_base_hash("HEAD", "toolchain.txt", repo=repo) != base_86_0
        assert digest("HEAD", repo=repo) != root_0
        stale = changed_families("HEAD", "toolchain.txt", repo=repo)
        assert stale == ["core", "alpha", "beta"], f"expected all families stale, got {stale}"
        print("PASS  selftest-1: shared_base tamper invalidates all families")
        reset_base(base_rev)

        # 2. Tamper single family -> only that family invalidates.
        (repo / "scripts/tile-gpu-diff/alpha_diff.dawn").write_text("// alpha v2\n", encoding="utf-8")
        commit_all("tamper alpha")
        assert shared_base_hash("HEAD", "toolchain.txt", repo=repo) == base_86_0
        assert family_hash("HEAD", "core", repo=repo) == fam_core_0
        assert family_hash("HEAD", "alpha", repo=repo) != fam_alpha_0
        assert family_hash("HEAD", "beta", repo=repo) == fam_beta_0
        stale = changed_families("HEAD", "toolchain.txt", repo=repo)
        assert stale == ["alpha"], f"expected only ['alpha'] stale, got {stale}"
        print("PASS  selftest-2: single-family tamper invalidates only that family")
        reset_base(base_rev)

        # 3. Change B200 driver -> sm_86 and sm_90 unaffected; only sm_100 changes.
        tc100 = repo / "scripts/tile-golden/toolchain-sm100.txt"
        tc100.write_text(tc100.read_text(encoding="utf-8").replace("580.159.04", "590.01.02"), encoding="utf-8")
        commit_all("bump sm100 driver")
        assert shared_base_hash("HEAD", "toolchain.txt", repo=repo) == base_86_0
        assert shared_base_hash("HEAD", "toolchain-sm90.txt", repo=repo) == base_90_0
        assert shared_base_hash("HEAD", "toolchain-sm100.txt", repo=repo) != base_100_0
        assert changed_families("HEAD", "toolchain.txt", repo=repo) == []
        assert changed_families("HEAD", "toolchain-sm90.txt", repo=repo) == []
        assert changed_families("HEAD", "toolchain-sm100.txt", repo=repo) == ["core", "alpha", "beta"]
        print("PASS  selftest-3: sm_100 driver change isolates sm_86 and sm_90")
        reset_base(base_rev)

        # 4. Unregistered orphan file -> --audit-coverage fails closed.
        (repo / "scripts/tile-golden/orphan_kernel.tilebc").write_text("orphan", encoding="utf-8")
        commit_all("add orphan")
        probs = audit_coverage("HEAD", repo=repo)
        assert any("unregistered orphan file: scripts/tile-golden/orphan_kernel.tilebc" in p for p in probs), probs
        print("PASS  selftest-4: unregistered orphan file fails coverage audit")
        reset_base(base_rev)

        # 5. Duplicate family registration -> --audit-coverage fails closed.
        m = load_manifest("HEAD", repo=repo)
        m["families"]["beta"]["owns"].append("scripts/tile-gpu-diff/alpha_diff.dawn")
        (repo / MANIFEST_REL).write_text(json.dumps(m, indent=2) + "\n", encoding="utf-8")
        commit_all("duplicate ownership")
        probs = audit_coverage("HEAD", repo=repo)
        assert any("duplicate ownership" in p and "alpha_diff.dawn" in p for p in probs), probs
        print("PASS  selftest-5: duplicate family registration fails coverage audit")
        reset_base(base_rev)

        # 6. Deleted family ledger line/file -> ledger check fails closed.
        alpha_ledger = repo / FAMILY_LEDGER_PREFIX / "sm_86/alpha.txt"
        alpha_ledger.write_text("# cleared\n", encoding="utf-8")
        probs, _ = check_ledgers("HEAD", ["toolchain.txt"], repo=repo)
        assert any("alpha.txt: ledger has no entry lines" in p for p in probs), probs
        alpha_ledger.unlink()
        probs, _ = check_ledgers("HEAD", ["toolchain.txt"], repo=repo)
        assert any("alpha.txt: missing ledger file" in p for p in probs), probs
        print("PASS  selftest-6: deleted family ledger line/file fails ledger check")
        reset_base(base_rev)

        # 7. Tampered verdict -> ledger check fails closed.
        alpha_ledger = repo / FAMILY_LEDGER_PREFIX / "sm_86/alpha.txt"
        txt = alpha_ledger.read_text(encoding="utf-8")
        alpha_ledger.write_text(txt.replace(" sm_86 pass ", " sm_86 fail "), encoding="utf-8")
        probs, _ = check_ledgers("HEAD", ["toolchain.txt"], repo=repo)
        assert any("invalid verdict 'fail'" in p for p in probs), probs
        print("PASS  selftest-7: tampered verdict fails ledger check")
        reset_base(base_rev)

        # 8. Undeclared lower-arch skip -> ledger check fails closed.
        alpha_ledger = repo / FAMILY_LEDGER_PREFIX / "sm_86/alpha.txt"
        txt = alpha_ledger.read_text(encoding="utf-8")
        alpha_ledger.write_text(
            txt.replace(" sm_86 pass ", " sm_86 skipped:arch_floor@sm_90 "),
            encoding="utf-8",
        )
        probs, _ = check_ledgers("HEAD", ["toolchain.txt"], repo=repo)
        assert any("does not match declared arch_floor" in p for p in probs), probs
        # Also reject skipped:arch_floor@sm_90 on sm_90 itself (where beta MUST run).
        beta_90 = repo / FAMILY_LEDGER_PREFIX / "sm_90/beta.txt"
        txt90 = beta_90.read_text(encoding="utf-8")
        beta_90.write_text(
            txt90.replace(" sm_90 pass ", " sm_90 skipped:arch_floor@sm_90 "),
            encoding="utf-8",
        )
        probs, _ = check_ledgers("HEAD", ["toolchain-sm90.txt"], repo=repo)
        assert any("undeclared skip" in p for p in probs), probs
        print("PASS  selftest-8: undeclared lower-arch skip fails ledger check")
        reset_base(base_rev)

        # 9. L0-b: add a new standalone family with its own families/<k>/kernels.dawn
        #    -> shared_base_hash and existing family hashes stay byte-identical,
        #    coverage has 0 orphans / 0 duplicates, and --changed returns only ["gamma"].
        gamma_ksrc = "scripts/tile-golden/families/gamma/kernels.dawn"
        (repo / gamma_ksrc).parent.mkdir(parents=True, exist_ok=True)
        (repo / gamma_ksrc).write_text("// standalone gamma kernels\n", encoding="utf-8")
        (repo / "scripts/tile-golden/gamma.tilebc").write_text("bc-gamma", encoding="utf-8")
        (repo / "scripts/tile-golden/gamma.mlir").write_text("mlir-gamma", encoding="utf-8")
        (repo / "scripts/tile-gpu-diff/families").mkdir(parents=True, exist_ok=True)
        (repo / "scripts/tile-gpu-diff/families/gamma.sh").write_text("# gamma\n", encoding="utf-8")
        (repo / "scripts/tile-gpu-diff/gamma_diff.dawn").write_text("// gamma diff\n", encoding="utf-8")
        m = load_manifest("HEAD", repo=repo)
        m["families"]["gamma"] = {
            "arch_floor": "sm_86",
            "kernel_source": gamma_ksrc,
            "owns": [
                "scripts/tile-gpu-diff/families/gamma.sh",
                "scripts/tile-gpu-diff/gamma_diff.dawn",
            ],
            "tilebc_stems": ["gamma"],
            "dir_prefixes": [],
            "extra_inputs": [],
        }
        (repo / MANIFEST_REL).write_text(json.dumps(m, indent=2) + "\n", encoding="utf-8")
        commit_all("add standalone gamma family with own kernel_source")
        assert shared_base_hash("HEAD", "toolchain.txt", repo=repo) == base_86_0
        assert shared_base_hash("HEAD", "toolchain-sm90.txt", repo=repo) == base_90_0
        assert shared_base_hash("HEAD", "toolchain-sm100.txt", repo=repo) == base_100_0
        assert family_hash("HEAD", "core", repo=repo) == fam_core_0
        assert family_hash("HEAD", "alpha", repo=repo) == fam_alpha_0
        assert family_hash("HEAD", "beta", repo=repo) == fam_beta_0
        assert family_kernel_source(load_manifest("HEAD", repo=repo), "gamma") == gamma_ksrc
        assert kernel_source_for_stem(load_manifest("HEAD", repo=repo), "gamma") == gamma_ksrc
        assert kernel_source_for_stem(load_manifest("HEAD", repo=repo), "alpha") == DEFAULT_KERNEL_SOURCE
        probs = audit_coverage("HEAD", repo=repo)
        assert not probs, f"selftest-9 coverage failed: {probs}"
        stale = changed_families("HEAD", "toolchain.txt", repo=repo)
        assert stale == ["gamma"], f"expected only ['gamma'] stale, got {stale}"
        # Editing gamma's own kernels.dawn invalidates only gamma, never shared_base or alpha.
        _write_clean_ledgers(repo)
        assert changed_families("HEAD", "toolchain.txt", repo=repo) == []
        fam_gamma_0 = family_hash("HEAD", "gamma", repo=repo)
        (repo / gamma_ksrc).write_text("// standalone gamma kernels v2\n", encoding="utf-8")
        commit_all("edit gamma standalone kernels.dawn")
        assert shared_base_hash("HEAD", "toolchain.txt", repo=repo) == base_86_0
        assert family_hash("HEAD", "alpha", repo=repo) == fam_alpha_0
        assert family_hash("HEAD", "gamma", repo=repo) != fam_gamma_0
        stale2 = changed_families("HEAD", "toolchain.txt", repo=repo)
        assert stale2 == ["gamma"], f"expected only ['gamma'] stale after edit, got {stale2}"
        print("PASS  selftest-9: standalone families/<k>/kernels.dawn isolates shared_base and existing families")

    print("OK: inputs.py --selftest passed (9/9 fail-closed controls)")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Two-layer GPU ledger input digests and audits.")
    parser.add_argument("rev", nargs="?", default="HEAD")
    parser.add_argument("--toolchain", default="toolchain.txt")
    parser.add_argument("--shared-base", action="store_true")
    parser.add_argument("--family", default="")
    parser.add_argument("--list-families", action="store_true")
    parser.add_argument("--arch-floor", default="")
    parser.add_argument("--kernel-source", default="")
    parser.add_argument("--kernel-source-for-stem", default="")
    parser.add_argument("--audit-coverage", action="store_true")
    parser.add_argument("--check-ledgers", action="store_true")
    parser.add_argument("--all-cards", action="store_true")
    parser.add_argument("--changed", action="store_true")
    parser.add_argument("--dirty-for", default="")
    parser.add_argument("--selftest", action="store_true")
    args = parser.parse_args(argv)

    if args.selftest:
        selftest()
        return 0
    if args.list_families:
        for fam in list_families(args.rev):
            print(fam)
        return 0
    if args.arch_floor:
        manifest = load_manifest(args.rev)
        if args.arch_floor not in manifest["families"]:
            raise SystemExit(f"unknown family: {args.arch_floor}")
        print(manifest["families"][args.arch_floor].get("arch_floor", "sm_86"))
        return 0
    if args.kernel_source:
        manifest = load_manifest(args.rev)
        print(family_kernel_source(manifest, args.kernel_source))
        return 0
    if args.kernel_source_for_stem:
        manifest = load_manifest(args.rev)
        print(kernel_source_for_stem(manifest, args.kernel_source_for_stem))
        return 0
    if args.dirty_for:
        dirty = dirty_paths_for(args.dirty_for, toolchain=args.toolchain)
        for ln in dirty:
            print(ln)
        return 0
    if args.audit_coverage:
        probs = audit_coverage(args.rev)
        if probs:
            for p in probs:
                print("FAIL: " + p, file=sys.stderr)
            return 1
        print(f"PASS  coverage: all tracked tile files uniquely classified ({len(list_families(args.rev))} families)")
        return 0
    if args.check_ledgers:
        manifest = load_manifest(args.rev)
        tcs = list(manifest["toolchains"].keys()) if args.all_cards else [args.toolchain]
        probs, passes = check_ledgers(args.rev, toolchains=tcs)
        for line in passes:
            print(line)
        if probs:
            for p in probs:
                print("FAIL: " + p, file=sys.stderr)
            return 1
        return 0
    if args.changed:
        for fam in changed_families(args.rev, toolchain=args.toolchain):
            print(fam)
        return 0
    if args.shared_base:
        print(shared_base_hash(args.rev, toolchain=args.toolchain))
        return 0
    if args.family:
        print(family_hash(args.rev, family_id=args.family))
        return 0
    print(digest(args.rev))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
