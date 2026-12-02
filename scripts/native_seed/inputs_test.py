"""Exercise compilation boundaries and discover omissions independently of the list.

The import walk starts at the builder rather than at the declared list. Real
file reads and the actual shell recipe expose omissions that hashing alone
cannot notice. These are controls, never qualification evidence.
"""

import ast
from concurrent.futures import ThreadPoolExecutor
import copy
from contextlib import chdir
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from unittest.mock import patch
from contextlib import nullcontext

from native_seed import builder, contract as c, inputs, test_support, toolchain


def run(repo, files, lock):
    tc = test_support.compiler_record()
    baseline = inputs.compilation_sha(files, lock, tc)
    failures = []

    def check(name, thunk):
        try:
            assert thunk(), name
        except (AssertionError, AttributeError, c.Rejected, KeyError) as exc:
            failures.append(name)
            print('RED compilation boundary ' + name + ': ' + str(exc), flush=True)
        else:
            print('OK compilation boundary ' + name, flush=True)

    for name in ('scripts/native-seed-orchestration-test.py', '.github/workflows/release.yml',
                 'docs/native-seed-cutover-design.md', 'selfhost/README.md', 'std/CHANGELOG.md',
                 'packages/web/test/main.dawn', 'bin/dawn', 'scripts/install-native.py'):
        changed = dict(files)
        mode, data = changed.get(name, ('100644', b''))
        changed[name] = (mode, data + b'\n')
        check('exclude ' + name, lambda: inputs.compilation_sha(changed, lock, tc) == baseline)
    # Mutate every declared file, as well as absent lock states. The legacy
    # baseline only needs the representative classes to expose its mismatch.
    bound = set(inputs.compilation_files(files)) if hasattr(inputs, 'BUILDER_FILES') else set()
    for name in sorted(bound | {
            'selfhost/src/nmain.dawn', 'compiler-plan/src/manifestv.dawn',
            'packages/json/src/value.dawn', 'std/str.dawn', 'runtime/c/dawn_rt.c',
            'selfhost/src/embed/stdsrc.dawn', 'selfhost/dawn.toml', 'selfhost/dawn.lock'}):
        changed = dict(files)
        mode, data = changed.get(name, ('100644', b''))
        changed[name] = (mode, data + b'\n')
        check('bind ' + name, lambda: inputs.compilation_sha(changed, lock, tc) != baseline)
    for path in ('usr/bin/ld', 'usr/bin/ld.bfd'):
        changed = copy.deepcopy(tc)
        for row in changed['inventory']:
            if row['path'] == path:
                row['sha256'] = 'e' * 64
                changed['executables']['/' + path] = row['sha256']
        changed['inventory_sha256'] = c.inventory_sha(changed['inventory'])
        check('exclude environment ' + path, lambda: inputs.compilation_sha(files, lock, changed) == baseline)
    mutations = {
        'clang bytes': lambda x: x['compiler'].update(sha256='e' * 64),
        'clang version': lambda x: x['compiler'].update(version='changed'),
        'clang target': lambda x: x['compiler'].update(triple='changed'),
        'flags': lambda x: x['driver'].update(flags=['--changed']),
        'ld version': lambda x: x['linker'].update(version='GNU ld changed'),
    }
    for name in toolchain.DRIVER_INPUTS:
        path = tc['driver']['files'][name].lstrip('/')
        mutations[name + ' bytes'] = lambda x, p=path: next(r for r in x['inventory'] if r['path'] == p).update(sha256='e' * 64)
        mutations[name + ' path'] = lambda x, n=name: x['driver']['files'].update({n: '/changed/' + n})
    for name, edit in mutations.items():
        changed = copy.deepcopy(tc)
        edit(changed)
        for row in changed['inventory']:
            if '/' + row['path'] == changed['compiler']['executable']:
                row['sha256'] = changed['compiler']['sha256']
        changed['inventory_sha256'] = c.inventory_sha(changed['inventory'])
        changed['executables'] = {'/' + row['path']: row['sha256']
                                  for row in changed['inventory'] if row['executable']}
        def invalidates():
            try:
                return inputs.compilation_sha(files, lock, changed) != baseline
            except (c.Rejected, KeyError):
                return True
        check('bind recipe ' + name, invalidates)

    def imported_closure():
        pending, seen = ['scripts/native_seed/builder.py'], set()
        while pending:
            name = pending.pop()
            if name in seen:
                continue
            seen.add(name)
            if not name.endswith('.py'):
                continue
            tree = ast.parse(files[name][1].decode())
            for node in ast.walk(tree):
                if isinstance(node, ast.Constant) and isinstance(node.value, str):
                    # Dynamic importlib loads and generator/shell paths are not
                    # Python import statements. Discover their literal targets too.
                    for path in (node.value, 'scripts/' + node.value,
                                 str(Path(name).parent / node.value)):
                        if path in files and path not in inputs.CONTROL_FILES and not path.startswith(inputs.CONTROL_PREFIXES):
                            pending.append(path)
                names = []
                if isinstance(node, ast.Import):
                    names = [a.name for a in node.names]
                elif isinstance(node, ast.ImportFrom) and node.module:
                    names = [node.module + '.' + a.name for a in node.names] if node.module == 'native_seed' else [node.module]
                for module in names:
                    path = 'scripts/' + module.replace('.', '/') + '.py'
                    if path in files:
                        pending.append(path)
        declared = inputs.compilation_files(files)
        assert seen <= declared.keys(), sorted(seen - declared.keys())
        return seen

    check('complete builder import graph', imported_closure)
    if hasattr(inputs, 'BUILDER_FILES'):
        # Removing a transitive module must make the independent discovery red.
        for omitted in ('scripts/native_seed/stat_cache.py', 'scripts/native_seed/policy.py', 'scripts/gen-rtsrc.py'):
            with patch.object(inputs, 'BUILDER_FILES', inputs.BUILDER_FILES - {omitted}):
                try:
                    imported_closure()
                except (AssertionError, c.Rejected):
                    print('OK compilation boundary detects omitted executable input ' + omitted)
                else:
                    failures.append('omitted executable input escaped: ' + omitted)

    def undeclared_read():
        with tempfile.TemporaryDirectory(prefix='builder-read-control-') as directory:
            root = Path(directory)
            (root / 'undeclared.txt').write_text('actually read by the builder\n')
            try:
                with inputs.read_boundary(root, {}):
                    (root / 'undeclared.txt').read_bytes()
            except c.Rejected as exc:
                return str(exc).startswith('build-closure:')
        return False
    check('reject actual undeclared Python read', undeclared_read)

    def undeclared_worker_read():
        with tempfile.TemporaryDirectory(prefix='builder-worker-control-') as directory:
            root = Path(directory)
            hidden = root / 'undeclared.txt'
            hidden.write_bytes(b'worker input')
            try:
                with inputs.read_boundary(root, {}), ThreadPoolExecutor(max_workers=1) as pool:
                    pool.submit(hidden.read_bytes).result()
            except c.Rejected as exc:
                return str(exc).startswith('build-closure:')
        return False
    check('reject actual undeclared worker read', undeclared_worker_read)

    def descriptor_reads():
        with tempfile.TemporaryDirectory(prefix='builder-descriptor-control-') as directory:
            root = Path(directory)
            repo, external = root / 'repo', root / 'external'
            repo.mkdir()
            external.mkdir()
            (repo / 'undeclared.txt').write_bytes(b'actual descriptor input')
            fd = os.open(repo, os.O_RDONLY | os.O_DIRECTORY)
            try:
                with chdir(external), inputs.read_boundary(repo, {}):
                    try:
                        opened = os.open('undeclared.txt', os.O_RDONLY, dir_fd=fd)
                    except c.Rejected as exc:
                        return str(exc).startswith('build-closure:')
                    else:
                        os.close(opened)
            finally:
                os.close(fd)
        return False
    check('reject actual undeclared descriptor read', descriptor_reads)

    def descriptor_cleanup():
        with tempfile.TemporaryDirectory(prefix='builder-cleanup-control-') as directory:
            root = Path(directory)
            repo, external = root / 'repo', root / 'external'
            repo.mkdir()
            (external / 'selfhost/src').mkdir(parents=True)
            (external / 'selfhost/src/nmain.dawn').write_bytes(b'private generated fixture')
            with chdir(repo), inputs.read_boundary(repo, {'selfhost/src/nmain.dawn'}):
                shutil.rmtree(external)
            return not external.exists()
    check('allow external descriptor cleanup', descriptor_cleanup)

    def generated_input_control():
        changed = dict(files)
        script = 'scripts/gen-stdsrc.py'
        mode, data = changed[script]
        changed[script] = (mode, data + b"\n(STD / 'undeclared.txt').read_bytes()\n")
        changed['std/undeclared.txt'] = ('100644', b'undeclared generator input')
        selected = inputs.compilation_files(changed)
        class Prepared(RuntimeError):
            pass
        # Owned generator bytes isolate materialization from implementation
        # equality; production still checks its actual code before executing it.
        with patch.object(inputs, 'verify_implementation'), \
             patch.object(toolchain, 'prepare', side_effect=Prepared):
            try:
                builder.build_captured(repo, None, None, None, None, None, 1, 'B', False, False,
                                       False, False, lock, 'a' * 40, None, None, changed, selected)
            except c.Rejected as exc:
                return str(exc).startswith('generated-pairing:')
            except Prepared:
                return False
        return False
    check('reject actual undeclared generator read', generated_input_control)

    def builder_undeclared_read():
        with tempfile.TemporaryDirectory(prefix='builder-api-read-control-') as directory:
            root = Path(directory)
            seed = root / 'seed'
            seed.write_bytes(b'controlled bytes')
            hidden = root / 'unlisted-input'
            hidden.write_bytes(b'an added builder input, absent from the declaration')
            with patch.object(builder, 'load_lock', return_value=lock), \
                 patch.object(builder.lockchain, 'verify_seed_bytes'), \
                 patch.object(builder, 'source_files', return_value=('b' * 40, files)), \
                 patch.object(builder.c, 'git', return_value=b'a' * 40 + b'\n'), \
                 patch.object(builder, 'build_captured', side_effect=lambda *args: hidden.read_bytes()):
                try:
                    builder.build(root, root / 'lock', seed, None, root / 'out', '/unused/clang')
                except c.Rejected as exc:
                    return str(exc).startswith('build-closure:')
        return False
    check('reject added builder API read', builder_undeclared_read)
    if hasattr(inputs, 'read_boundary'):
        with patch.object(inputs, 'read_boundary', lambda *args, **kwargs: nullcontext()):
            assert not builder_undeclared_read(), 'read control missed a disabled builder boundary'
        print('OK compilation boundary detects disabled builder read guard')


    def omitted_recipe_input():
        with tempfile.TemporaryDirectory(prefix='builder-shell-control-') as directory:
            root = Path(directory)
            selected = inputs.compilation_files(files)
            selected['scripts/cc-units.sh'] = ('100755', b'set -eu\ncat "$(dirname "$0")/undeclared.txt"\n' + files['scripts/cc-units.sh'][1])
            # The repository contains the extra file; the declared build tree cannot expose it.
            with_extra = dict(selected, **{'scripts/undeclared.txt': ('100644', b'not declared\n')})
            c.write_tree(root / 'all', with_extra)
            c.write_tree(root / 'declared', inputs.compilation_files(with_extra))
            argv = ['/usr/bin/bash', 'scripts/cc-units.sh', '--print-qualification-flags']
            good = subprocess.run(argv, cwd=root / 'all', capture_output=True)
            bad = subprocess.run(argv, cwd=root / 'declared', capture_output=True)
            return good.returncode == 0 and bad.returncode != 0 and b'undeclared.txt' in bad.stderr
    check('reject actual undeclared shell read', omitted_recipe_input)
    assert not failures, 'compilation boundary failures: ' + ', '.join(failures)
