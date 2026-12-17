#!/usr/bin/env python3
"""Keep JVM oracles explicit while the source launcher's default changes.

Each registered selection runs against a launcher whose default is native.
Removing that selection must fail the same capability probe. These probes do
not compile a second compiler or confuse a native subject with its JVM oracle.
The integration controls also drive the real site and copied shell boundaries.
"""

import argparse
import ast
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
INVENTORY = ROOT / 'scripts/seed-consumers.json'


def run(argv, env, **kwargs):
    return subprocess.run(argv, env=env, capture_output=True, text=True, **kwargs)


def selections(root):
    rows = json.loads((root / 'scripts/seed-consumers.json').read_text())
    for row in rows:
        source = (root / row['path']).read_text()
        pin = row['selection']
        expected = row.get('occurrences', 1)
        if source.count(pin) != expected:
            raise AssertionError(f"{row['path']}: selection must occur {expected} time(s)")
        if row['path'].endswith('.py'):
            nodes = ast.walk(ast.parse(source))
            assert any(ast.get_source_segment(source, node) == pin for node in nodes), (
                row['path'] + ': selection must be Python code, not a comment or string')
        else:
            assert any(pin in line and not line.lstrip().startswith('#')
                       for line in source.splitlines()), row['path'] + ': commented selection'
        yield row, source


def check(root):
    count = 0
    with tempfile.TemporaryDirectory(prefix='seed-consumers-') as temporary:
        work = Path(temporary)
        compiler = work / 'dawn'
        compiler.write_text('#!/bin/sh\n'
                            '[ "${DAWN_SEED_CHAIN:-native}" = jar ] || {\n'
                            ' echo "native default cannot serve JVM capability" >&2; exit 42; }\n'
                            'printf "jar oracle\\n"\n')
        compiler.chmod(0o755)
        env = dict(os.environ, PATH=str(work) + os.pathsep + os.environ['PATH'])
        env.pop('DAWN_SEED_CHAIN', None)
        for row, source in selections(root):
            pin = row['selection']
            # Execute the selection itself, then a capability that the native
            # default refuses. No inherited jar setting may mask a missing pin.
            if row['kind'] == 'shell':
                lines = source.splitlines(keepends=True)
                end = next(i + 1 for i, line in enumerate(lines) if pin in line)
                prefix = ''.join(lines[:end])
                command = ['bash', '-euc', prefix + '\nexec dawn __emit']
                mutant = ['bash', '-euc', prefix.replace(pin, '', 1) + '\nexec dawn __emit']
            elif row['kind'] == 'python':
                lines = source.splitlines(keepends=True)
                end = next(i + 1 for i, line in enumerate(lines) if pin in line)
                prefix = ''.join(lines[:end])
                tail = '\nimport subprocess\nraise SystemExit(subprocess.call(["dawn", "__emit"]))'
                command = [sys.executable, '-c', prefix + tail]
                mutant = [sys.executable, '-c', prefix.replace(pin, '', 1) + tail]
            elif row['kind'] == 'inline':
                assert 'DAWN_SEED_CHAIN=jar' in pin
                command = ['bash', '-euc', 'DAWN_SEED_CHAIN=jar dawn __emit']
                mutant = ['bash', '-euc', 'dawn __emit']
            elif row['kind'] == 'yaml-env':
                assert pin.split(':', 1) == ['DAWN_SEED_CHAIN', ' jar'], pin
                command = ['bash', '-euc', 'DAWN_SEED_CHAIN=jar dawn __emit']
                mutant = ['bash', '-euc', 'dawn __emit']
            elif row['kind'] == 'python-env':
                import re
                assert re.search(r'DAWN_SEED_CHAIN["\x27]?\]?\s*=\s*["\x27]jar["\x27]', pin), pin
                setup = ('import os, subprocess\nstate={"env":dict(os.environ)}\n'
                         'env=dict(os.environ)\nclean=dict(os.environ)\n')
                statement = 'env=' + pin if pin.startswith('dict(') else pin
                selected = 'clean' if pin.startswith('clean[') else 'env'
                command = [sys.executable, '-c',
                           setup + statement + '\nraise SystemExit(subprocess.call(["dawn", "__emit"], '
                           'env=' + selected + '))']
                mutant = ['bash', '-euc', 'dawn __emit']
            else:
                raise AssertionError('unknown selection kind: ' + row['kind'])
            good = run(command, env)
            bad = run(mutant, env)
            assert good.returncode == 0 and good.stdout == 'jar oracle\n', (row['path'], good.stderr)
            assert bad.returncode == 42 and not bad.stdout, row['path'] + ': missing selection survived'
            count += 1
        # D12-3 K5 retired the JVM stamp site_dawnc_stamp used to take from
        # ./bin/dawn. It now reads the native build closure identity alone, so a
        # launcher that would answer "jar oracle" on PATH, or a forced
        # DAWN_SEED_CHAIN=jar, must change nothing about it. The probe needs a
        # real tree (native_tool.py reads real lock and source files), so it
        # runs against root, not the isolated fixture directory.
        helper = root / 'site/dawnc.sh'
        probe = run(['bash', '-euc', '. "$1"; site_dawnc_stamp', '_', str(helper)], env, cwd=root)
        assert probe.returncode == 0 and len(probe.stdout.strip()) == 64, probe.stderr
        forced = run(['bash', '-euc', '. "$1"; site_dawnc_stamp', '_', str(helper)],
                     dict(env, DAWN_SEED_CHAIN='jar'), cwd=root)
        assert forced.stdout == probe.stdout, 'site stamp must not depend on DAWN_SEED_CHAIN'
    print(f'OK: {count} JVM consumer selections; {count} native-default removal controls; site stamp boundary')


def prototype_free(root):
    retired = 'scripts/' + 'native-seed-' + 'prototype'
    assert not (root / retired).exists(), 'retired protocol prototype still exists'
    names = subprocess.check_output(['git', '-C', str(root), 'ls-files', '-z']).decode().split('\0')
    for name in filter(None, names):
        path = root / name
        if path.is_file() and not path.is_symlink():
            assert retired.encode() not in path.read_bytes(), 'retired prototype reference: ' + name
    print('OK: retired prototype directory and tracked references are absent')


def prototype_control():
    with tempfile.TemporaryDirectory(prefix='prototype-reference-') as temporary:
        root = Path(temporary)
        subprocess.run(['git', '-C', str(root), 'init', '-q'], check=True)
        (root / 'leftover.sh').write_text('# scripts/' + 'native-seed-' + 'prototype/rehearse.py\n')
        subprocess.run(['git', '-C', str(root), 'add', 'leftover.sh'], check=True)
        try:
            prototype_free(root)
        except AssertionError as exc:
            assert 'reference: leftover.sh' in str(exc), str(exc)
        else:
            raise AssertionError('a retired prototype reference survived the guard')
    print('OK: a residual reference is refused even when the prototype directory is absent')


def preflight_controls(root):
    from unittest.mock import patch
    import hashlib
    spec = importlib.util.spec_from_file_location('deploy_preflight', root / 'playground/deploy/preflight.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix='deploy-identity-') as temporary:
        work = Path(temporary)
        for name in ('selfhost/src', 'build'):
            (work / name).mkdir(parents=True)
        (work / 'selfhost/src/version.dawn').write_text('pub const VERSION: String = "1.2.3"\n')
        jar = work / 'build/dawn-selfhost.jar'
        native, runner = work / 'compiler', work / 'runner'
        for path in (jar, native, runner):
            path.write_bytes(b'artifact fixture')
        rows = {name: '\tmain\t' + name + '\t(devel)\ts1:' + 'a' * 64 + '\n'
                for name in ('jar', 'native', 'runner', 'stale')}
        def identity(name):
            return 'b1:' + hashlib.sha256(rows[name].encode()).hexdigest()
        def listed(name):
            return 'fixture: dawn 1.2.3\n' + rows[name] + '\tbuild\t' + identity(name) + '\n'
        def emitted(name):
            raw = ('dawn-build-info 1\ntoolchain\tdawn 1.2.3\n' + rows[name]).encode()
            return '#elif defined(__ELF__)\n  ".byte ' + ','.join(map(str, raw)) + '\\n"\n'
        current = {}
        def command(argv):
            argv = list(map(str, argv))
            if argv[0] == sys.executable:
                return str(work / 'portable/selfhost/src/nmain.dawn') + '\n'
            if '__emitc' in argv:
                Path(argv[argv.index('--build-info') + 1]).write_text(emitted('native'))
                return ''
            if argv[1:] == ['--version']:
                if argv[0] == str(native):
                    return f'dawnc 1.2.3 (native) {identity(current.get(str(native), "native"))[:15]}\n'
                return f'dawn 1.2.3 (selfhost) {identity("jar")[:15]}\n'
            assert argv[1:3] == ['version', '-m'], argv
            name = {str(jar): 'jar', 'selfhost': 'jar', str(native): 'native',
                    str(runner): 'runner', 'playground': 'runner'}[argv[-1]]
            return listed(current.get(argv[-1], name))
        with patch.object(module, 'ROOT', work), patch.object(module, 'command', command):
            result = module.verify(native, runner)
            assert {v['build_id'] for v in result['products'].values()} == {identity(n) for n in ('jar', 'native', 'runner')}
            for target, reason in ((str(jar), 'JAR'), (str(native), 'native'), (str(runner), 'runner')):
                current[target] = 'stale'
                try:
                    module.verify(native, runner)
                except ValueError as exc:
                    assert reason.lower() in str(exc).lower() and 'stale' in str(exc), str(exc)
                else:
                    raise AssertionError('accepted stale ' + reason + ' with the same version')
                current.clear()
        try:
            module.listing(listed('native').replace(identity('native'), 'b1:' + '0' * 64), '1.2.3')
        except ValueError:
            pass
        else:
            raise AssertionError('accepted corrupt full build identity')
    print('OK: distinct JAR/native/runner identities; same-version stale products and corrupt manifests refused')


def native_driver_controls(root):
    """Verify ELF/banner enforcement and fail-closed --dawnc refusal across all 9 scripts."""
    contract_path = Path(__file__).with_name('native_driver_contract.py')
    spec = importlib.util.spec_from_file_location('native_driver_contract', contract_path)
    contract = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(contract)

    # Reject non-ELF (bin/dawn), missing files, non-executable files, and non-dawnc ELFs.
    launcher = root / 'bin/dawn'
    for bad_label, bad_path, want in (
        ('shell launcher', launcher, 'native ELF binary'),
        ('missing file', root / 'bin/nonexistent-dawnc', 'not an executable file'),
        ('wrong ELF banner', Path(sys.executable), 'unexpected --version banner'),
    ):
        try:
            contract.verify_native_dawnc(str(bad_path))
        except ValueError as exc:
            assert want in str(exc), f'{bad_label}: unexpected error {exc}'
        else:
            raise AssertionError(f'{bad_label}: verify_native_dawnc accepted {bad_path}')

    # Banner regex accepts both plain and stamped native banners, and rejects malformed ones.
    for good_banner in (
        'dawnc 0.107.0 (native)',
        'dawnc 0.107.0 (native) b1:0123456789ab',
    ):
        assert contract.BANNER_RE.fullmatch(good_banner), good_banner
    for bad_banner in (
        'dawn 0.107.0 (selfhost) b1:0123456789ab',
        'dawnc 0.107.0 (native) bogus',
        'dawnc 0.107.0 (native) b1:1234',
    ):
        assert contract.BANNER_RE.fullmatch(bad_banner) is None, bad_banner

    # Every one of the 9 pure-native/WASM scripts must refuse `--dawnc ./bin/dawn`
    # with zero Java sentinel hits and no silent fallback to the JVM chain.
    with tempfile.TemporaryDirectory(prefix='native-driver-controls-') as temporary:
        work = Path(temporary)
        sent_home = work / 'sentinel-jdk'
        sent_bin = sent_home / 'bin'
        sent_bin.mkdir(parents=True)
        sent_log = work / 'sentinel.log'
        for name in ('java', 'javac', 'javap', 'jar', 'jshell'):
            tool = sent_bin / name
            tool.write_text(
                '#!/bin/sh\n'
                f'printf "%s %s\\n" "$0" "$*" >> "{sent_log}"\n'
                'exit 97\n'
            )
            tool.chmod(0o755)
        env = dict(os.environ)
        env.pop('DAWN_SEED_CHAIN', None)
        env.pop('DAWN_SEED', None)
        env.pop('DAWNC_BIN', None)
        env['JAVA_HOME'] = str(sent_home)
        env['PATH'] = str(sent_bin) + os.pathsep + env.get('PATH', '')

        # Also verify the shell helper refuses bin/dawn directly.
        helper = Path(__file__).with_name('native_driver_contract.sh')
        res = run(
            ['bash', '-euc', '. "$1"; dawn_resolve_native_driver "$2" "$3"',
             '_', str(helper), str(root), str(launcher)],
            env,
            cwd=root,
        )
        assert res.returncode != 0 and 'native ELF binary' in res.stderr, res.stderr

        # Exercise all 9 scripts' --dawnc refusal without silent JVM fallback.
        shell_scripts = (
            Path(__file__).parent / 'wasm-contract/run.sh',
            Path(__file__).parent / 'frame-contract/run.sh',
            Path(__file__).parent / 'ctl-live-contract/run.sh',
            Path(__file__).parent / 'dict-owner-contract/run.sh',
            Path(__file__).parent / 'imm-contract/run.sh',
            Path(__file__).parent / 'rc-mode-contract/run.sh',
            Path(__file__).with_name('native-asan-tests.sh'),
            Path(__file__).parent / 'scalar-bench/run.sh',
        )
        for script in shell_scripts:
            res = run(['bash', str(script), '--dawnc', str(launcher)], env, cwd=root)
            assert res.returncode != 0 and 'native ELF binary' in res.stderr, (
                script.name, res.returncode, res.stderr
            )

        slab_script = Path(__file__).parent / 'slab-bench/run.py'
        res = run([sys.executable, '-B', str(slab_script), '--dawnc', str(launcher)], env, cwd=root)
        assert res.returncode != 0 and 'native ELF binary' in res.stderr, (
            'slab-bench --dawnc', res.returncode, res.stderr
        )
        res_both = run(
            [sys.executable, '-B', str(slab_script), '--dawn', str(launcher), '--dawnc', str(launcher)],
            env,
            cwd=root,
        )
        assert res_both.returncode != 0 and 'mutually exclusive' in res_both.stderr, (
            'slab-bench --dawn + --dawnc', res_both.returncode, res_both.stderr
        )
        slab_spec = importlib.util.spec_from_file_location('slab_bench_run', slab_script)
        slab_mod = importlib.util.module_from_spec(slab_spec)
        slab_spec.loader.exec_module(slab_mod)
        clean_native, _ = slab_mod.benchmark_environment(native=True)
        assert 'DAWN_SEED_CHAIN' not in clean_native, 'native slab-bench set DAWN_SEED_CHAIN'
        clean_jvm, _ = slab_mod.benchmark_environment(native=False)
        assert clean_jvm.get('DAWN_SEED_CHAIN') == 'jar', 'default slab-bench lost jar pin'

        hits = sent_log.read_text().splitlines() if sent_log.exists() else []
        assert not hits, f'Java sentinel was hit during native driver controls: {hits}'
    print('OK: native driver ELF/banner contract and 9-script --dawnc fail-closed controls')


def nightly_native_b_controls(root):
    """Run nightly-native-b.py self-test in a throwaway subprocess."""
    helper = root / 'scripts/nightly-native-b.py'
    res = run([sys.executable, '-B', str(helper), 'selftest'], dict(os.environ), cwd=root)
    assert res.returncode == 0, (res.returncode, res.stdout, res.stderr)
    print(res.stdout.strip())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--root', type=Path, default=ROOT)
    parser.add_argument('--prototype-only', action='store_true')
    args = parser.parse_args()
    if not args.prototype_only:
        check(args.root.resolve())
        preflight_controls(args.root.resolve())
        native_driver_controls(args.root.resolve())
        nightly_native_b_controls(args.root.resolve())
    prototype_free(args.root.resolve())
    prototype_control()


if __name__ == '__main__':
    main()
