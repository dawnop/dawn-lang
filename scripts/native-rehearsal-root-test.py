#!/usr/bin/env python3
"""Refuse Java and unpinned input bytes before a rehearsal root can execute."""
from pathlib import Path
import ast
import copy
import hashlib
import shutil
import tempfile
from unittest.mock import patch
import native_rehearsal_root as roots


def refuses(action):
    try:
        action()
    except (ValueError, OSError):
        return
    raise AssertionError('invalid rehearsal root or digest was accepted')


def main():
    with tempfile.TemporaryDirectory(prefix='native-root-controls-') as temp:
        root = Path(temp) / 'root'
        (root / 'usr/bin').mkdir(parents=True)
        roots.assert_no_java(root)
        for name in ('usr/bin/java', 'usr/lib/jvm/default-java/lib/libjvm.so', 'opt/jdk-21/bin/java'):
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b'forbidden Java input')
            refuses(lambda: roots.assert_no_java(root))
            path.unlink()
            # The runtime directory itself also remains forbidden.
            while path.parent != root / 'usr' and path.parent != root:
                path = path.parent
                if path.is_dir() and not list(path.iterdir()):
                    path.rmdir()
                else:
                    break
        roots.assert_no_java(root)
        archive = Path(temp) / 'archive'
        archive.write_bytes(b'pinned bytes')
        roots.verify_pin(archive, hashlib.sha256(archive.read_bytes()).hexdigest())
        refuses(lambda: roots.verify_pin(archive, '0' * 64))
        work = Path(temp) / 'work'
        work.mkdir()
        command = roots.sandbox(root, work, ['/usr/bin/python3', '-V'])
        assert '--clearenv' in command and '--ro-bind' in command
        assert '--share-net' not in command and 'SSL_CERT_FILE' not in command
        assert 'shutil.which' in command[-3]
        injected = work / 'java'
        injected.write_bytes(b'Java in the writable mount')
        refuses(lambda: roots.sandbox(root, work, ['/usr/bin/python3', '-V']))
        injected.unlink()
        spec = roots.specification()
        roots.verify_signature(spec)
        changed = copy.deepcopy(spec)
        changed['rootfs']['sha256'] = '0' * 64
        refuses(lambda: roots.verify_signature(changed))
        trust = Path(temp) / 'trust'
        shutil.copytree(roots.TRUST, trust)
        signature = trust / 'SHA256SUMS.gpg'
        data = signature.read_bytes()
        middle = len(data) // 2
        signature.write_bytes(data[:middle] + bytes([data[middle] ^ 1]) + data[middle + 1:])
        changed = copy.deepcopy(spec)
        changed['rootfs']['signature_sha256'] = hashlib.sha256(signature.read_bytes()).hexdigest()
        with patch.object(roots, 'TRUST', trust):
            refuses(lambda: roots.verify_signature(changed))
        cache = Path(temp) / 'cache'
        cache.mkdir()
        (cache / (spec['rootfs']['sha256'] + '.tar.gz')).write_bytes(b'changed root archive')
        with patch.object(roots.fetch, 'bytes_url', side_effect=AssertionError('unexpected network')):
            refuses(lambda: roots.prepare(Path(temp) / 'rejected-root', cache))
        assert not (Path(temp) / 'rejected-root').exists()
        # Removing the structural guard must turn the same negative control red.
        injected.write_bytes(b'Java in the writable mount')
        with patch.object(roots, 'assert_no_java', return_value=None):
            try:
                refuses(lambda: roots.sandbox(root, work, ['/usr/bin/python3', '-V']))
            except AssertionError:
                pass
            else:
                raise AssertionError('removed Java guard survived the negative control')
        injected.unlink()
        tree = ast.parse((roots.HERE / 'native-seed-rehearse.py').read_text())
        upgrade = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == 'upgrade_controls')
        assert 'root' in [n.arg for n in upgrade.args.kwonlyargs]
        calls = [n for n in ast.walk(upgrade) if isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute)]
        assert any(isinstance(n.func.value, ast.Name) and n.func.value.id == 'native_rehearsal_root'
                   and n.func.attr == 'install' for n in calls)
        assert not any(isinstance(n.func.value, ast.Name) and n.func.value.id == 'installer'
                       and n.func.attr == 'install' for n in calls)
    print('OK rehearsal root Java, digest and isolation controls')


if __name__ == '__main__':
    main()
