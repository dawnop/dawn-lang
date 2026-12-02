"""Bind the build closure and portable recipe, retaining host snapshots separately.

The builder API owns execution; callers and gates only orchestrate it. Local
project manifests declare materialized source inputs, and BUILDER_FILES names
its executable support. Independent import discovery, actual read controls and
cold descendant traces guard omissions instead of hashing every gate and host.
"""

from contextlib import contextmanager
from contextvars import ContextVar
import importlib.util
import os
from pathlib import Path
import posixpath
import sys
import tomllib

from native_seed import contract as c, import_graph

CONTROL_FILES = {'scripts/native-seed-lock.json', 'scripts/native-seed-revoked.txt',
                 'scripts/native-seed-candidate-v0.104.0.json', 'scripts/seed-release.txt',
                 'scripts/seed-checksums.txt', 'scripts/seed-std-checksums.txt'}
CONTROL_PREFIXES = ('scripts/native-seed-history/',)
# This is the transitive implementation of builder.build, not every CLI or gate
# that imports it. The two generators are executed by verify_generated; the
# lock policy is independent of installer transport; repo.env supplies the origin.
BUILDER_FILES = frozenset({
    'scripts/cc-units.sh', 'scripts/gen-stdsrc.py', 'scripts/gen-rtsrc.py',
    'scripts/repo_env.py', 'scripts/repo.env',
    *('scripts/native_seed/' + name + '.py' for name in (
        'builder', 'contract', 'dependencies', 'environment', 'inputs', 'lockchain',
        'memo', 'probes', 'provenance', 'recipe', 'stat_cache', 'toolchain', 'policy', 'import_graph')),
})
READS = ContextVar('native_builder_reads', default=None)
BOUNDARIES = []
OPEN_SOURCE = ContextVar('native_builder_open_source', default=None)
SYSTEM_OPEN = os.open


def descriptor_open(path, flags, mode=0o777, *, dir_fd=None):
    # Python's open audit event omits dir_fd. Preserve openat semantics while
    # giving the observer its actual path, including shutil's temporary cleanup.
    if not BOUNDARIES or dir_fd is None or os.path.isabs(path):
        return SYSTEM_OPEN(path, flags, mode, dir_fd=dir_fd)
    name = os.fsdecode(path)
    source = os.path.join(os.readlink(f'/proc/self/fd/{dir_fd}'), name)
    token = OPEN_SOURCE.set((name, source))
    try:
        return SYSTEM_OPEN(path, flags, mode, dir_fd=dir_fd)
    finally:
        OPEN_SOURCE.reset(token)


os.open = descriptor_open


def project_roots(files):
    pending, seen = ['selfhost'], set()
    while pending:
        root = pending.pop()
        if root in seen:
            continue
        c.logical(root)
        seen.add(root)
        manifest = root + '/dawn.toml'
        c.require(manifest in files, 'build-closure', 'missing project manifest: ' + manifest)
        value = tomllib.loads(files[manifest][1].decode('utf-8'))
        for dep in value.get('deps', {}).values():
            c.require(type(dep) is str and dep and not dep.startswith('/') and ':' not in dep,
                      'build-closure', 'only materialized local dependencies are allowed')
            pending.append(posixpath.normpath(root + '/' + dep))
    return seen


def compilation_files(files):
    roots = project_roots(files)
    sources = tuple(root + '/src/' for root in sorted(roots))
    manifests = {root + '/' + name for root in roots for name in ('dawn.toml', 'dawn.lock')}
    selected = {p: value for p, value in files.items()
                if p in BUILDER_FILES or p in manifests or
                (p.startswith((*sources, 'std/')) and p.endswith('.dawn')) or
                p in ('std/modules.txt', 'std/VERSION') or
                (p.startswith('runtime/c/') and p.endswith(('.c', '.h', '.cc')))}
    c.require(BUILDER_FILES <= selected.keys(), 'build-closure',
              'missing builder input: ' + ', '.join(sorted(BUILDER_FILES - selected.keys())))
    errors = import_graph.audit(files, BUILDER_FILES)
    c.require(not errors, 'build-closure', '; '.join(errors))
    return selected


def verify_implementation(files):
    root = Path(__file__).resolve().parents[2]
    for name in BUILDER_FILES:
        path = root / name
        mode, data = files[name]
        c.require(c.digest(c.regular_bytes(path)) == c.digest(data) and
                  bool(path.stat().st_mode & 0o111) == (mode == '100755'),
                  'build-closure', 'executed implementation differs from captured input: ' + name)


def _read_event(event, args):
    boundary = READS.get()
    if (event != 'open' or boundary is False or (boundary is None and not BOUNDARIES) or
            not isinstance(args[0], (str, bytes))):
        return
    name, mode, flags = args
    if flags & os.O_WRONLY:
        return
    source = OPEN_SOURCE.get()
    name = os.fsdecode(name)
    path = Path(os.path.abspath(source[1] if source is not None and source[0] == name else name))
    if path.suffix == '.pyc':
        try:
            path = Path(importlib.util.source_from_cache(str(path)))
        except ValueError:
            pass
    # Worker threads do not inherit ContextVars. Process-scoped active roots
    # keep their reads covered too; each capture exception stays thread-local.
    for root, declared, allowed in ((boundary,) if boundary is not None else tuple(BOUNDARIES)):
        if root not in path.parents or any(path == base or base in path.parents for base in allowed):
            continue
        relative = path.relative_to(root).as_posix()
        c.require(relative in declared or relative in CONTROL_FILES or relative.startswith(CONTROL_PREFIXES),
                  'build-closure', 'undeclared repository read: ' + relative)


sys.addaudithook(_read_event)


@contextmanager
def read_boundary(repo, files, allowed=()):
    boundary = (Path(repo).absolute(), frozenset(files), tuple(Path(p).absolute() for p in allowed if p))
    token = READS.set(boundary)
    BOUNDARIES.append(boundary)
    try:
        yield
    finally:
        BOUNDARIES.remove(boundary)
        READS.reset(token)


@contextmanager
def inventory_reads():
    # Source provenance inventories intentionally describe the complete checkout.
    # This exception is restricted to capture, never stage execution.
    token = READS.set(False)
    try:
        yield
    finally:
        READS.reset(token)


def verify_source_reads(audit, files):
    declared = compilation_files(files)
    directories = {str(parent) for name in declared for parent in Path(name).parents}
    for path in audit['successful_opens']:
        if path.startswith('/src/'):
            c.require(path[5:] in declared or path[5:] in directories, 'build-closure', 'undeclared stage read: ' + path)


def seed_identity(lock):
    c.validate_lock(lock)
    return {'seed': {key: lock['seed'][key] for key in
                     ('kind', 'asset', 'sha256', 'size', 'target', 'version', 'build_id')},
            'std': {key: lock['std'][key] for key in ('algorithm', 'sha256')},
            'runtime': {key: lock['runtime'][key] for key in ('algorithm', 'sha256')}}


def toolchain_identity(value):
    # Observations retain the complete factual snapshot under its original name.
    # This digest is deliberately absent from compilation schema 2.
    return c.digest(c.canonical({key: value[key] for key in
                    ('recipe', 'compiler', 'driver', 'linker', 'inventory_sha256', 'executables')}))


def compilation(files, lock, tc):
    from native_seed import toolchain
    selected = compilation_files(files)
    c.require('selfhost/src/nmain.dawn' in selected, 'source-missing', 'native entry missing')
    recipe_sha = c.digest(selected['scripts/cc-units.sh'][1])
    return {'schema': 2, 'kind': 'native-compilation-inputs',
            'source_sha256': c.inventory_sha(c.inventory(selected)),
            'transform_sha256': c.digest(selected['scripts/native_seed/contract.py'][1]),
            'seed': seed_identity(lock), 'recipe_sha256': recipe_sha,
            'toolchain_sha256': c.digest(c.canonical(toolchain.recipe_identity(tc, recipe_sha)))}


def compilation_sha(files, lock, tc):
    return c.digest(c.canonical(compilation(files, lock, tc)))
