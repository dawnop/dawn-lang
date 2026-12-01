"""Compare control records with a readable Git tree, even before initial.

An absent working-tree lock is insufficient evidence of a pre-initial checkout:
the entire chain could have been deleted. Read the base inventory first and
distinguish missing paths from object-read failures before deciding that case.
"""

from pathlib import Path
import subprocess
import tempfile

from native_seed import contract as c, lockchain as L


def records_at(repo, revision):
    c.require(bool(revision), 'lock-base', 'base revision must not be empty')
    known = subprocess.run(['git', '-C', str(repo), 'rev-parse', '--verify', '--end-of-options',
                            revision + '^{commit}'], capture_output=True, text=True)
    c.require(known.returncode == 0, 'lock-base', f'unknown base revision {revision}')
    revision = known.stdout.strip()
    names = [f'scripts/{name}' for name in (L.LOCK_NAME, L.HISTORY_NAME, L.REVOKED_NAME)]
    tree = subprocess.run(['git', '-C', str(repo), 'ls-tree', '-rz', '--full-tree', revision,
                           '--', *names], capture_output=True)
    c.require(tree.returncode == 0, 'lock-base', f'cannot read control inventory at {revision}')
    records = {}
    for entry in tree.stdout.split(b'\0'):
        if not entry:
            continue
        metadata, path = entry.split(b'\t', 1)
        mode, kind, oid = metadata.decode('ascii').split()
        name = path.decode('utf-8').removeprefix('scripts/')
        c.require(mode in ('100644', '100755') and kind == 'blob', 'lock-base',
                  f'base control record is not a regular file: {name}')
        raw = subprocess.run(['git', '-C', str(repo), 'cat-file', 'blob', oid], capture_output=True)
        c.require(raw.returncode == 0, 'lock-base', f'cannot read {name} at {revision}')
        records[name] = raw.stdout
    return revision, records


def check(scripts_dir, repo, revision):
    revision, records = records_at(repo, revision)
    print(f'native seed base: {revision}', flush=True)
    if not records and not L.present(scripts_dir):
        print('OK native seed base: no control records at either end (before initial)')
        return None
    # Refuse malformed or partial base records as well as a damaged current tree.
    # Git does not record empty directories; every stored base path is materialized.
    if records:
        with tempfile.TemporaryDirectory(prefix='native-seed-base-') as directory:
            for name, raw in records.items():
                target = Path(directory) / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(raw)
            L.load(directory)
    loaded = L.load(scripts_dir)
    L.check_base(loaded, records.get(L.LOCK_NAME), records.get(L.REVOKED_NAME))
    for name, raw in records.items():
        current = Path(scripts_dir) / name
        c.require(current.exists() and not current.is_symlink() and current.is_file(),
                  'lock-base', f'a base control record was removed: {name}')
        if name.startswith(L.HISTORY_NAME + '/'):
            c.require(c.regular_bytes(current) == raw, 'lock-base', f'base history bytes changed: {name}')
    return loaded
