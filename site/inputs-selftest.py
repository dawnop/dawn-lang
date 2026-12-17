#!/usr/bin/env python3
"""Exercise metadata publication and receipt refusals without compiler rebuilds.

Producer fixtures inject failures before publication. Consumer fixtures start
from accepted byte identities and must name the broken identity rather than
silently accepting a cache or an empty document. Neither tests compiler semantics.
The no-Java detector's own controls run here too: this is the site job's
per-push entry for input contracts, and a detector that is only exercised when
someone remembers to run it is not a contract (docs/site-prepare-native-design.md).
"""
import copy
import importlib.util
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from unittest.mock import patch
import warnings
import zipfile

spec = importlib.util.spec_from_file_location('site_inputs', Path(__file__).with_name('inputs.py'))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
trace_spec = importlib.util.spec_from_file_location(
    'site_no_java_trace', Path(__file__).with_name('no-java-trace.py'))
no_java = importlib.util.module_from_spec(trace_spec)
trace_spec.loader.exec_module(no_java)


def metadata_producer_controls():
    spec = importlib.util.spec_from_file_location(
        'java_metadata_prepare', m.ROOT / 'scripts/java-metadata/prepare.py')
    producer = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(producer)
    payloads = {'fixture.base': b'first class bytes', 'fixture.extra': b'second class bytes'}
    cases = [
        ('success', None, None),
        ('release digest', ValueError, 'JDK release identity mismatch'),
        ('module digest', ValueError, 'JDK module identity mismatch: fixture.extra'),
        ('duplicate entry', ValueError, 'duplicate archive entry'),
        ('missing class', KeyError, 'classes/fixture/Second.class'),
        ('class size', ValueError, 'class identity mismatch: fixture.Second'),
        ('class digest', ValueError, 'class identity mismatch: fixture.Second'),
        ('second class write', OSError, 'injected second class write'),
        ('manifest write', OSError, 'injected manifest write'),
        ('rename', OSError, 'injected rename'),
        ('existing directory', ValueError, 'metadata destination already exists'),
        ('existing file', ValueError, 'metadata destination already exists'),
    ]
    for label, error_type, diagnostic in cases:
        with tempfile.TemporaryDirectory(prefix='metadata-producer-') as work:
            root = Path(work)
            jdk = root / 'jdk'
            (jdk / 'jmods').mkdir(parents=True)
            release = b'JAVA_VERSION="fixture"\n'
            (jdk / 'release').write_bytes(release)
            lock = {'platform': {'release_sha256': m.sha(release)},
                    'modules': [], 'classes': [], 'required_roots': ['fixture.First']}
            for module, name in [('fixture.base', 'fixture.First'),
                                 ('fixture.extra', 'fixture.Second')]:
                archive_path = jdk / 'jmods' / (module + '.jmod')
                relative = 'classes/' + name.replace('.', '/') + '.class'
                data = payloads[module]
                # These are extraction fixtures, not valid JVM class files or a JDK.
                with zipfile.ZipFile(archive_path, 'w') as archive:
                    if label != 'missing class' or name != 'fixture.Second':
                        archive.writestr(relative, data)
                    archive.writestr('classes/fixture/Unselected.class', b'not selected')
                    if label == 'duplicate entry' and name == 'fixture.Second':
                        with warnings.catch_warnings():
                            warnings.filterwarnings('ignore', message='Duplicate name:',
                                                    category=UserWarning)
                            archive.writestr(relative, data)
                lock['modules'].append({'name': module, 'sha256': m.sha(archive_path.read_bytes())})
                lock['classes'].append({'module': module, 'name': name,
                                       'path': 'classes/' + module + '/' + relative[8:],
                                       'size': len(data), 'sha256': m.sha(data)})
            if label == 'release digest':
                lock['platform']['release_sha256'] = '0' * 64
            if label == 'module digest':
                lock['modules'][1]['sha256'] = '0' * 64
            if label == 'class size':
                lock['classes'][1]['size'] += 1
            if label == 'class digest':
                lock['classes'][1]['sha256'] = '0' * 64
            lock['classes_sha256'] = m.identity(lock['classes'])
            fixture_lock = root / 'producer-lock.json'
            # Formatting is deliberately preserved by the producer's manifest copy.
            raw = (json.dumps(lock, indent=2) + '\n').encode()
            fixture_lock.write_bytes(raw)
            site_lock = root / 'site-lock.json'
            m.write_json(site_lock, dict(lock, manifest_size=len(raw), manifest_sha256=m.sha(raw)))
            parent = root / 'published'
            parent.mkdir()
            destination = parent / 'metadata'
            if label == 'existing directory':
                (destination / 'nested').mkdir(parents=True)
                (destination / 'nested/old.class').write_bytes(b'keep old class')
                (destination / 'manifest.json').write_bytes(b'keep old manifest')
            if label == 'existing file':
                destination.write_bytes(b'keep old destination')
            before = m.tree_records(parent)
            entries_before = sorted(parent.iterdir())
            first, second = [entry['path'] for entry in lock['classes']]
            write_bytes, rename = Path.write_bytes, Path.rename
            writes, commits = [], []

            def write(target, data):
                if target.is_relative_to(parent):
                    assert not destination.exists(), label + ': published before writes completed'
                    if target.as_posix().endswith(second) or target.name == 'manifest.json':
                        staging = parent / target.relative_to(parent).parts[0]
                        assert (staging / first).read_bytes() == payloads['fixture.base']
                    writes.append(target.relative_to(parent).as_posix().split('/', 1)[1])
                    if ((label == 'second class write' and target.as_posix().endswith(second)) or
                            (label == 'manifest write' and target.name == 'manifest.json')):
                        write_bytes(target, data[:1])
                        raise OSError('injected ' + label)
                return write_bytes(target, data)

            def publish(staging, target):
                assert target == destination
                assert not destination.exists(), label + ': destination exists before commit'
                assert (staging / 'manifest.json').read_bytes() == raw
                assert writes == [first, second, 'manifest.json'], label + ': incomplete commit'
                commits.append(target)
                if label == 'rename':
                    raise OSError('injected rename')
                return rename(staging, target)

            with patch.object(producer, 'LOCK', fixture_lock), \
                    patch.object(Path, 'write_bytes', write), patch.object(Path, 'rename', publish):
                try:
                    result = producer.prepare(jdk, destination)
                except Exception as error:
                    assert error_type is not None and isinstance(error, error_type), (label, error)
                    assert diagnostic in str(error), (label, error)
                else:
                    assert error_type is None, label + ': failure was accepted'
                    assert result == m.sha(raw)
            if error_type is None:
                expected = {entry['path']: payloads[entry['module']] for entry in lock['classes']}
                expected['manifest.json'] = raw
                actual = {p.relative_to(destination).as_posix(): p.read_bytes()
                          for p in destination.rglob('*') if p.is_file()}
                assert actual == expected, 'success: wrong published inventory or bytes'
                assert list(parent.iterdir()) == [destination], 'success: staging leaked'
                assert commits == [destination]
                with patch.object(m, 'LOCK', site_lock):
                    m.check_data(destination / 'manifest.json')
            else:
                assert sorted(parent.iterdir()) == entries_before, label + ': destination or staging leaked'
                assert m.tree_records(parent) == before, label + ': old destination changed'
                if label not in ('release digest', 'existing directory', 'existing file'):
                    assert first in writes, label + ': did not reach extraction'
                if label == 'rename':
                    assert commits == [destination], 'rename failure was not exercised'
                else:
                    assert not commits, label + ': reached publication after failure'
            print('PASS: metadata producer ' + label)
    print('OK: ' + str(len(cases)) + ' metadata producer controls')


def cache_key_recipe_controls(original):
    """Ensure site/cache-keys.sh tracks every file in site/inputs.py RECIPE.

    If a recipe file changes without moving the primary cache key, actions/cache
    reports a primary hit on the stale cache, site/prepare.sh cold-rebuilds, and
    Post cache refuses to overwrite the entry on every subsequent push.
    """
    key_re = re.compile(r'^native=[0-9a-f]{64}$')
    with tempfile.TemporaryDirectory(prefix='site-cache-key-controls-') as work:
        root = Path(work)
        (root / 'site').mkdir()
        for name in ('cache-keys.sh', 'dawnc.sh', 'inputs.py'):
            shutil.copy2(original / 'site' / name, root / 'site' / name)
        (root / 'site/native_tool.py').write_text(
            'import json\n'
            'print(json.dumps({"compilation_without_toolchain_sha256": "' + 'a' * 64 + '"}))\n'
        )
        (root / 'site/native-progs.txt').write_text('demo prog\n')
        (root / 'prog/src').mkdir(parents=True)
        (root / 'prog/dawn.toml').write_text('name = "demo"\n')
        (root / 'prog/src/main.dawn').write_text('fn main() -> Unit = ()\n')
        for rel in m.RECIPE:
            target = root / rel
            if not target.exists():
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text('# fixture\n')
        unrelated = root / 'unrelated.txt'
        unrelated.write_text('hello\n')

        def run_key(script):
            res = subprocess.run(['bash', str(script)], cwd=root, capture_output=True, text=True, check=True)
            out = res.stdout.strip()
            m.require(key_re.fullmatch(out) is not None, 'unexpected cache-keys output: ' + repr(out))
            return out

        script = root / 'site/cache-keys.sh'
        baseline = run_key(script)
        for rel in m.RECIPE:
            target = root / rel
            before = target.read_bytes()
            try:
                target.write_bytes(before + b'\n# mutated\n')
                after = run_key(script)
                m.require(after != baseline, 'cache key did not change when recipe file moved: ' + rel)
            finally:
                target.write_bytes(before)
            m.require(run_key(script) == baseline, 'cache key did not restore after reverting: ' + rel)

        # Non-recipe, non-program files must leave the primary key untouched.
        unrelated.write_text('changed\n')
        m.require(run_key(script) == baseline, 'cache key moved on unrelated file edit')

        # Program sources still move the primary key.
        prog_src = root / 'prog/src/main.dawn'
        prog_before = prog_src.read_bytes()
        try:
            prog_src.write_bytes(prog_before + b'# mutated\n')
            m.require(run_key(script) != baseline, 'cache key did not move on program source edit')
        finally:
            prog_src.write_bytes(prog_before)
        m.require(run_key(script) == baseline, 'cache key did not restore after reverting program source')

        # Negative control: stripping the recipe digest from cache-keys.sh must
        # lose sensitivity to a recipe file edit.
        snippet = 'python3 -B site/inputs.py recipe-sha; '
        script_text = script.read_text()
        m.require(snippet in script_text, 'expected recipe-sha invocation in site/cache-keys.sh')
        mutant = root / 'site/cache-keys-mutant.sh'
        mutant.write_text(script_text.replace(snippet, '', 1))
        mutant_base = run_key(mutant)
        probe_target = root / m.RECIPE[4]
        probe_before = probe_target.read_bytes()
        try:
            probe_target.write_bytes(probe_before + b'\n# mutated\n')
            m.require(run_key(mutant) == mutant_base, 'mutant unexpectedly saw recipe edit')
        finally:
            probe_target.write_bytes(probe_before)
    print('OK: ' + str(len(m.RECIPE)) + ' recipe cache-key controls + stability + negative control')


def main():
    no_java.selftest()
    metadata_producer_controls()
    original = m.ROOT
    cache_key_recipe_controls(original)
    with tempfile.TemporaryDirectory(prefix='site-input-controls-') as work:
        m.ROOT = Path(work)
        m.NATIVE = m.ROOT / 'site/build/native'
        m.TOOL = m.NATIVE / 'dawnc.tool.json'
        m.PREPARE_LOCK = m.ROOT / 'site/build/.prepare.lock'
        m.PREPARED = m.ROOT / 'site/build/prepared.json'
        m.DATA = m.ROOT / 'site/build/java-metadata/manifest.json'
        m.LOCK = m.ROOT / 'site/java-metadata.lock.json'
        m.NATIVE.mkdir(parents=True)
        shutil.copytree(original / 'site/build/java-metadata', m.DATA.parent)
        shutil.copy(original / 'site/java-metadata.lock.json', m.LOCK)
        # app/dep and std are read back by source_state() and tree_records()
        # once the bundle section below replaces plan() with a fixed manifest;
        # native_tool.py's own file-content sensitivity is exercised against
        # the real repository (docs/site-prepare-native-design.md section 7),
        # not reproduced here as a second, mocked copy of that coverage.
        for name in [*m.RECIPE, 'std/prelude.dawn', 'app/dawn.toml', 'app/src/main.dawn',
                     'dep/dawn.toml', 'dep/src/api.dawn']:
            path = m.ROOT / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('fixture\n')
        # Only consumed later, once the bundle section replaces plan() with
        # this fixed manifest: source_state() still parses and hashes it.
        records = sorted(['R\tF\tapp/dawn.toml', 'R\tO\tapp/dawn.lock',
                          'R\tT\tapp/src', 'R\tF\tdep/dawn.toml', 'R\tT\tdep/src'])
        manifest = 'dawn-source-inputs-v1\n' + '\n'.join(records) + '\n'

        key = 'a' * 64
        binary_dir = m.NATIVE / 'tools' / key
        binary_dir.mkdir(parents=True)
        artifacts = {'dawnc': b'native fixture', 'chain-receipt.json': b'chain fixture',
                     'generation.json': b'generation fixture', 'committed.json': b'committed fixture'}
        for name, body in artifacts.items():
            (binary_dir / name).write_bytes(body)
        (binary_dir / 'dawnc').chmod(0o755)
        build_id = 'b1:' + 'c' * 64

        compilation = {'schema': 2, 'kind': 'native-compilation-inputs', 'source_sha256': 'b' * 64,
                       'transform_sha256': 'c' * 64,
                       'seed': {'seed': {'sha256': '9' * 64}, 'std': {}, 'runtime': {}},
                       'recipe_sha256': 'd' * 64, 'toolchain_sha256': 'e' * 64}
        controls = {'lock_sha256': 'f' * 64, 'revoked_sha256': 'a' * 64,
                    'history_sha256': 'b' * 64, 'seed_sha256': '9' * 64}

        def without_toolchain(value):
            return {k: v for k, v in value.items() if k != 'toolchain_sha256'}

        capture = {
            'compilation': compilation, 'compilation_sha256': m.native_identity(compilation),
            'compilation_without_toolchain_sha256': m.native_identity(without_toolchain(compilation)),
            'controls': controls, 'development_cc': False,
        }
        live = dict(capture)

        def fake_run_native_tool(*argv):
            if argv == ('capture',):
                return {'compilation_without_toolchain_sha256': live['compilation_without_toolchain_sha256'],
                        'controls': live['controls']}
            if argv == ('capture', '--full'):
                return dict(live)
            if len(argv) == 3 and argv[:2] == ('probe-binary', '--binary'):
                return {'elf_sha256': m.sha(Path(argv[2]).read_bytes()), 'version': 'fixture',
                        'source_version': 'fixture', 'build_id': build_id}
            raise AssertionError('unexpected native_tool invocation: ' + repr(argv))

        m.run_native_tool = fake_run_native_tool

        def recompute(target, **changes):
            updated = dict(target['compilation'], **changes)
            target['compilation'] = updated
            target['compilation_sha256'] = m.native_identity(updated)
            target['compilation_without_toolchain_sha256'] = m.native_identity(without_toolchain(updated))

        recipe = m.recipe_records()
        tool = {
            'schema': m.TOOL_SCHEMA, 'backend': 'native', 'producer': 'native-launcher-generation-copy',
            'execution': {'development': True, 'development_cc': False},
            'source_commit': '1' * 40,
            'compilation': capture['compilation'], 'compilation_sha256': capture['compilation_sha256'],
            'compilation_without_toolchain_sha256': capture['compilation_without_toolchain_sha256'],
            'generation': {'key': key, 'generation_json_sha256': m.sha(artifacts['generation.json']),
                           'committed_sha256': m.sha(artifacts['committed.json']),
                           'chain_receipt_sha256': m.sha(artifacts['chain-receipt.json'])},
            'binary': {'path': 'tools/' + key + '/dawnc',
                       'elf_sha256': m.sha(artifacts['dawnc']), 'build_id': build_id},
            'controls': capture['controls'], 'recipe': recipe,
            'capture_before': m.capture_fields(capture, m.identity(recipe)),
        }
        m.write_json(m.TOOL, tool)
        prepared = {'schema': m.PREPARED_SCHEMA,
                    'tool_identity_sha256': m.sha(m.TOOL.read_bytes()),
                    'java_manifest_sha256': m.sha(m.DATA.read_bytes()),
                    'java_lock_sha256': m.sha(m.LOCK.read_bytes())}
        m.write_json(m.PREPARED, prepared)
        m.check_prepared()
        passed = []
        check = m.check_prepared

        def refused(label, change, restore, expected):
            try:
                change()
                try:
                    check()
                except (ValueError, OSError, KeyError) as error:
                    m.require(expected in str(error), label + ': wrong diagnostic: ' + str(error))
                else:
                    raise AssertionError(label + ': mutation was accepted')
            finally:
                restore()
            check()
            passed.append(label)

        def mutate_file(label, path, raw, expected):
            before = path.read_bytes() if path.exists() else None
            refused(label, lambda: path.write_bytes(raw),
                    lambda: path.write_bytes(before) if before is not None else path.unlink(), expected)

        mutate_file('compiler bytes', binary_dir / 'dawnc', b'old compiler',
                    'not the one the receipt attests')
        refused('nonexecutable tool', lambda: (binary_dir / 'dawnc').chmod(0o644),
                lambda: (binary_dir / 'dawnc').chmod(0o755), 'not executable')
        mutate_file('compiler recipe', m.ROOT / m.RECIPE[0], b'changed', 'stale site tool receipt: recipe')

        # Control records are the one staleness prepare repairs in place: no
        # new seed or binary is named, so nothing is rebuilt.
        def rebuild_forbidden(capture_before):
            raise AssertionError('controls-only staleness rebuilt the tool')

        live['controls'] = dict(controls, lock_sha256='0' * 64)
        try:
            try:
                m.check_tool()
            except m.Stale as error:
                m.require('controls' in str(error), 'controls refresh: wrong diagnostic: ' + str(error))
            else:
                raise AssertionError('controls refresh: stale controls were accepted')
            with patch.object(m, 'cold_build_tool', rebuild_forbidden):
                m.prepare_tool()
            refreshed = m.read_json(m.TOOL)
            m.require(refreshed['controls'] == live['controls'], 'controls refresh: receipt not rewritten')
            m.require(refreshed['compilation'] == tool['compilation'] and
                      refreshed['binary'] == tool['binary'], 'controls refresh: tool was replaced')
            m.check_tool()
        finally:
            live.clear()
            live.update(capture)
            m.write_json(m.TOOL, tool)
        passed.append('stale controls refresh without rebuild')

        data = m.read_json(m.DATA)
        entry = data['classes'][0]
        class_path = m.DATA.parent / entry['path']
        raw = class_path.read_bytes()
        mutate_file('class bytes', class_path, raw + b'X', 'class identity')
        refused('missing class', class_path.unlink, lambda: class_path.write_bytes(raw),
                'missing regular input')
        def class_link():
            class_path.unlink()
            class_path.symlink_to(original / 'site/build/java-metadata' / entry['path'])
        def restore_class():
            class_path.unlink()
            class_path.write_bytes(raw)
        refused('class symlink', class_link, restore_class, 'symbolic input')
        mutate_file('extra class', m.DATA.parent / 'extra.class', b'X', 'directory inventory')
        manifest_raw = m.DATA.read_bytes()
        prepared_raw = m.PREPARED.read_bytes()
        def forged_manifest():
            forged = copy.deepcopy(data)
            class_path.write_bytes(raw + b'X')
            forged['classes'][0]['size'] = len(raw) + 1
            forged['classes'][0]['sha256'] = m.sha(raw + b'X')
            forged['classes_sha256'] = m.identity(forged['classes'])
            encoded = (json.dumps(forged, indent=2, sort_keys=True) + '\n').encode()
            m.require(len(encoded) == len(manifest_raw), 'forgery must preserve manifest size')
            m.DATA.write_bytes(encoded)
            changed = dict(prepared, java_manifest_sha256=m.sha(m.DATA.read_bytes()))
            m.write_json(m.PREPARED, changed)
        def restore_manifest():
            class_path.write_bytes(raw)
            m.DATA.write_bytes(manifest_raw)
            m.PREPARED.write_bytes(prepared_raw)
        refused('manifest self-hash forgery', forged_manifest, restore_manifest, 'site lock')
        mutate_file('missing preparation', m.PREPARED, b'{}', 'schema')

        # Expiry and corruption must not share an answer: preparation rebuilds
        # over the first and refuses the second, so each case states which it
        # is and whether prepare_tool() reached its cold path. The cold path
        # is cut at its first command, since what it would build is not the
        # question; run_native_tool is already the fixed fake throughout.
        class Rebuilt(Exception):
            """prepare_tool() decided this receipt was expired."""

        def rebuild(capture_before):
            raise Rebuilt(capture_before)

        tool_raw = m.TOOL.read_bytes()

        def classified(label, change, expired, expected, restore=None):
            try:
                change()
                try:
                    m.check_tool()
                except Exception as error:
                    m.require(isinstance(error, m.Stale) == expired,
                              label + ': wrong class: ' + repr(error))
                    m.require(expected in str(error),
                              label + ': wrong diagnostic: ' + repr(error))
                else:
                    raise AssertionError(label + ': mutation was accepted')
                with patch.object(m, 'cold_build_tool', rebuild):
                    try:
                        m.prepare_tool()
                    except Rebuilt:
                        m.require(expired, label + ': corruption was rebuilt over')
                    except Exception as error:
                        m.require(not expired, label + ': expiry was refused: ' + repr(error))
                    else:
                        raise AssertionError(label + ': prepare accepted the mutation')
            finally:
                if m.TOOL.is_symlink():
                    m.TOOL.unlink()
                m.TOOL.write_bytes(tool_raw)
                live.clear()
                live.update(capture)
                if restore is not None:
                    restore()
            m.check_prepared()
            passed.append(label)

        def write_tool(**changes):
            return lambda: m.write_json(m.TOOL, dict(tool, **changes))

        def tool_without(name):
            return lambda: m.write_json(m.TOOL, {k: v for k, v in tool.items() if k != name})

        def restore_artifacts():
            for entry in list(binary_dir.iterdir()):
                if entry.is_dir() and not entry.is_symlink():
                    shutil.rmtree(entry)
                else:
                    entry.unlink()
            for name, body in artifacts.items():
                (binary_dir / name).write_bytes(body)
            (binary_dir / 'dawnc').chmod(0o755)

        recipe_file = m.ROOT / m.RECIPE[1]
        recipe_before = recipe_file.read_bytes()

        def link_artifact():
            (binary_dir / 'committed.json').unlink()
            (binary_dir / 'committed.json').symlink_to(binary_dir / 'generation.json')

        classified('no receipt', m.TOOL.unlink, True, 'no site tool receipt')
        classified('receipt of the previous generation',
                   lambda: m.write_json(m.TOOL, {'schema': 'dawn-doc-tool-v1',
                                                 'planner_inputs_sha256': 'z' * 64}),
                   True, 'another generation')
        classified('unknown receipt generation', write_tool(schema='dawn-doc-tool-v9'),
                   True, 'another generation')
        classified('stale build closure', lambda: recompute(live, source_sha256='0' * 64), True,
                   'stale site tool receipt: compilation_without_toolchain_sha256')
        classified('stale producer recipe', lambda: recipe_file.write_bytes(b'changed\n'), True,
                   'stale site tool receipt: recipe', lambda: recipe_file.write_bytes(recipe_before))
        classified('missing receipt field', tool_without('recipe'), False, 'missing field(s): recipe')
        classified('unexpected receipt field', write_tool(extra='x'), False, 'unexpected field(s): extra')
        classified('receipt is not JSON', lambda: m.TOOL.write_bytes(tool_raw[:-4]), False, 'JSON')
        classified('duplicate receipt key',
                   lambda: m.TOOL.write_bytes(b'{"schema":"x","schema":"y"}'),
                   False, 'duplicate JSON key')
        classified('receipt is not canonical',
                   lambda: m.TOOL.write_bytes(json.dumps(tool, indent=2, sort_keys=True).encode() + b'\n'),
                   False, 'not in canonical form')
        classified('capture disagrees with the receipt',
                   write_tool(capture_before=dict(tool['capture_before'],
                                                  controls=dict(controls, lock_sha256='0' * 64))),
                   False, 'moved during preparation')
        classified('controls disagree with the compilation seed',
                   write_tool(controls=dict(controls, seed_sha256='0' * 64),
                              capture_before=dict(tool['capture_before'],
                                                  controls=dict(controls, seed_sha256='0' * 64))),
                   False, 'controls seed disagrees')
        classified('receipt attests another driver',
                   write_tool(binary=dict(tool['binary'], elf_sha256='0' * 64)),
                   False, 'not the one the receipt attests')
        classified('prepared driver is not executable', lambda: (binary_dir / 'dawnc').chmod(0o644),
                   False, 'not executable', restore_artifacts)
        classified('extra file in the tool directory', lambda: (binary_dir / 'extra').write_bytes(b'x'),
                   False, 'unexpected file(s)', restore_artifacts)
        classified('missing tool artifact', (binary_dir / 'committed.json').unlink,
                   False, 'missing prepared tool artifact(s)', restore_artifacts)
        classified('symlinked tool artifact', link_artifact, False, 'symbolic link', restore_artifacts)
        classified('tool artifact changed', lambda: (binary_dir / 'generation.json').write_bytes(b'other'),
                   False, 'disagrees with receipt', restore_artifacts)
        classified('stray entry in the tools directory', lambda: (m.NATIVE / 'tools' / 'stray').write_bytes(b'x'),
                   False, 'unexpected entry', lambda: (m.NATIVE / 'tools' / 'stray').unlink())

        # SourcePlan execution is covered by the real build and JVM manifest
        # comparison. These receipt fixtures supply one deterministic plan.
        m.plan = lambda project: manifest
        m.commit = lambda: '1' * 40
        lock = m.check_prepared()
        for name in lock['packages']:
            directory = m.ROOT / 'packages' / name
            directory.mkdir(parents=True)
            shutil.copy(original / 'packages' / name / 'dawn.toml', directory / 'dawn.toml')
        bundle = m.ROOT / 'bundle'
        (bundle / 'packages').mkdir(parents=True)
        m.write_json(bundle / 'stdlib.json', {'groups': [], 'traits': [], 'modules': []})
        items = m.targets(lock)
        for item in items:
            item['doc_schema'] = 'dawn-doc-project-v1'
            m.write_json(bundle / item['output'], {'modules': []})
        receipt = {
            'schema': 'dawn-doc-bundle-v1', 'source_commit': m.commit(),
            'tool_identity_sha256': m.sha(m.TOOL.read_bytes()),
            'java_manifest_sha256': m.sha(m.DATA.read_bytes()),
            'stdlib_sha256': m.identity(m.tree_records(m.ROOT / 'std')),
            'stdlib_argv': ['doc', '--stdlib'], 'stdlib_doc_schema': 'dawn-doc-stdlib-v1',
            'package_inventory_sha256': m.identity(lock['packages']),
            'targets': items, 'outputs': m.tree_records(bundle),
        }
        m.write_json(bundle / 'receipt.json', receipt)
        m.check_bundle(bundle)
        check = lambda: m.check_bundle(bundle)
        mutate_file('extra JSON', bundle / 'packages/old.json', b'{}', 'output inventory')
        first = bundle / items[0]['output']
        mutate_file('changed JSON', first, b'{"modules":[]}', 'output bytes')
        saved = first.read_bytes()
        refused('missing JSON', first.unlink, lambda: first.write_bytes(saved), 'output inventory')
        def mutate_receipt(label, field, value, expected):
            changed = copy.deepcopy(receipt)
            changed[field] = value
            mutate_file(label, bundle / 'receipt.json', m.canonical(changed) + b'\n', expected)
        mutate_receipt('old commit', 'source_commit', '2' * 40, 'source commit')
        changed = copy.deepcopy(items)
        changed[0]['argv'] += ['--java-signatures', 'other.json']
        mutate_receipt('wrong doc argv', 'targets', changed, 'target identity')
        changed = copy.deepcopy(items)
        changed[0]['source_inputs'] = 'dawn-source-inputs-v1\nR\tF\tapp/dawn.toml\n'
        mutate_receipt('truncated source plan', 'targets', changed, 'target identity')
        def invalid_schema():
            m.write_json(first, {'modules': {}})
            changed = copy.deepcopy(receipt)
            changed['outputs'] = [m.file_record(bundle / record['path'], record['path'])
                                  for record in receipt['outputs']]
            m.write_json(bundle / 'receipt.json', changed)
        def restore_schema():
            first.write_bytes(saved)
            m.write_json(bundle / 'receipt.json', receipt)
        refused('JSON schema with matching hash', invalid_schema, restore_schema, 'documentation schema')
        for label in passed:
            print('PASS: ' + label)
        print('OK: ' + str(len(passed)) + ' site input refusal controls')


if __name__ == '__main__':
    main()
