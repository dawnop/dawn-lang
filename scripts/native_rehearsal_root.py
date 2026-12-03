"""Use an authenticated distribution root instead of guessing its TLS layout.

Acquisition runs on the host with the existing bounded, pinned transport. Package
configuration runs offline inside the new root. Consumer commands see that root
read-only and one writable temporary work directory, with no host runtime mounts.
This fixture is deliberately outside the compiler's declared build closure.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from urllib.parse import urlsplit

import native_fetch as fetch
from native_seed_acquire import acquire_package

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
MANIFEST = ROOT / 'scripts/native-rehearsal-inputs.json'
TRUST = ROOT / 'scripts/native-rehearsal-trust'
SIGNER = '843938DF228D22F7B3742BC0D94AA3F0EFE21092'
SEARCH_PATH = '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
JAVA_FILES = frozenset(('java', 'javaw', 'javac', 'javap', 'javadoc', 'jar',
                        'jlink', 'jmod', 'jpackage', 'jshell', 'libjvm.so'))


def require(value, message):
    if not value:
        raise ValueError(message)


def verify_pin(path, expected):
    path = Path(path)
    require(re.fullmatch('[0-9a-f]{64}', expected), 'invalid rehearsal input SHA-256')
    require(path.is_file() and not path.is_symlink(), 'rehearsal input must be a regular file')
    require(hashlib.sha256(path.read_bytes()).hexdigest() == expected,
            'rehearsal input SHA-256 mismatch: ' + path.name)


def specification():
    value = json.loads(MANIFEST.read_text())
    require(value['schema'] == 1 and value['kind'] == 'native-rehearsal-root-inputs',
            'unexpected rehearsal root specification')
    root = value['rootfs']
    require(root['signer_fingerprint'] == SIGNER, 'unexpected Ubuntu signing key')
    require(root['name'] == 'ubuntu-base-24.04.4-base-amd64.tar.gz' and
            root['url'] == 'https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release/' + root['name'],
            'unexpected Ubuntu root filesystem origin')
    return value


def verify_signature(value):
    root = value['rootfs']
    for name, field in (('SHA256SUMS', 'checksum_sha256'),
                        ('SHA256SUMS.gpg', 'signature_sha256'),
                        ('ubuntu-cdimage.asc', 'key_sha256')):
        verify_pin(TRUST / name, root[field])
    # Dearmoring avoids a mutable user keyring or a keyserver during execution.
    with tempfile.TemporaryDirectory(prefix='native-root-trust-') as temporary:
        key = Path(temporary) / 'ubuntu.gpg'
        result = subprocess.run(['gpg', '--homedir', temporary, '--batch', '--no-options', '--dearmor',
                                 '--output', str(key), str(TRUST / 'ubuntu-cdimage.asc')],
                                capture_output=True)
        require(result.returncode == 0, 'cannot read the pinned Ubuntu signing key')
        result = subprocess.run(['gpgv', '--homedir', temporary, '--status-fd', '1', '--keyring', str(key),
                                 str(TRUST / 'SHA256SUMS.gpg'), str(TRUST / 'SHA256SUMS')],
                                capture_output=True, text=True)
    require(result.returncode == 0 and '[GNUPG:] VALIDSIG ' + SIGNER + ' ' in result.stdout,
            'Ubuntu root filesystem checksum signature is invalid')
    rows = [line.split()[0] for line in (TRUST / 'SHA256SUMS').read_text().splitlines()
            if len(line.split()) == 2 and line.split()[1].lstrip('*') == root['name']]
    require(rows == [root['sha256']], 'root filesystem pin differs from the signed checksum')
    return {'signer': SIGNER, 'checksum_sha256': root['checksum_sha256'],
            'signature_verified': True}


def assert_no_java(root):
    root = Path(root)
    require(root.is_dir() and not root.is_symlink(), 'rehearsal root must be a real directory')
    for path in root.rglob('*'):
        name = path.name.lower()
        runtime = (name in JAVA_FILES or name == 'jvm' or
                   re.fullmatch(r'(?:jdk|jre|openjdk|graalvm)(?:[-_.0-9].*)?', name))
        require(not runtime, 'Java runtime is forbidden in the rehearsal root: ' +
                path.relative_to(root).as_posix())
    status = root / 'var/lib/dpkg/status'
    if status.is_file():
        for name in re.findall(r'^Package: (.+)$', status.read_text(), re.M):
            require(not re.search(r'(?:openjdk|default-jdk|default-jre|java-common|ca-certificates-java)', name),
                    'Java package is forbidden in the rehearsal root: ' + name)


def api_token_input():
    token = os.environ.get('GITHUB_TOKEN')
    require(not token or ('\n' not in token and '\r' not in token), 'invalid API authentication token')
    return (token + '\n').encode() if token else None


def sandbox(root, work, command, *, network=False):
    root, work = Path(root).resolve(), Path(work).resolve()
    require(root != work and root not in work.parents and work not in root.parents,
            'root and work directories must be separate')
    require(work.is_dir(), 'rehearsal work directory is missing')
    for directory in (root, work):
        require(not any((parent / '.git').exists() for parent in (directory, *directory.parents)),
                'rehearsal paths must be outside a source checkout')
        assert_no_java(directory)
    (work / 'tmp').mkdir(exist_ok=True)
    (work / 'home').mkdir(exist_ok=True)
    argv = ['/usr/bin/bwrap', '--unshare-all', '--die-with-parent', '--new-session',
            '--cap-drop', 'ALL', '--clearenv', '--ro-bind', str(root), '/',
            '--bind', str(work), '/work', '--bind', str(work / 'tmp'), '/tmp',
            '--proc', '/proc', '--dev', '/dev', '--chdir', '/work',
            '--setenv', 'PATH', SEARCH_PATH, '--setenv', 'HOME', '/work/home',
            # /work is this namespace's private temporary root. Keep the
            # mapped old installation inside the unchanged rehearsal policy.
            '--setenv', 'TMPDIR', '/work', '--setenv', 'LANG', 'C.UTF-8',
            '--setenv', 'PYTHONDONTWRITEBYTECODE', '1',
            '--setenv', 'NATIVE_FETCH_LOG', '/work/fetch-attempts.jsonl']
    if network:
        argv.insert(2, '--share-net')
        if os.environ.get('GITHUB_TOKEN'):
            # stdin carries the optional secret, never the recorded argv or a file.
            argv += ['--setenv', 'DAWN_REHEARSAL_TOKEN_STDIN', '1']
        for name in ('HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy', 'NO_PROXY', 'no_proxy'):
            value = os.environ.get(name)
            if not value:
                continue
            if name.lower() != 'no_proxy':
                parsed = urlsplit(value)
                require(parsed.scheme in ('http', 'https') and parsed.hostname and
                        not parsed.username and not parsed.password,
                        'rehearsal proxy must not contain credentials')
            argv += ['--setenv', name, value]
    # The second check observes the actual PATH in the namespace, not a host
    # guess about whether an installed directory might be reachable.
    probe = ('import os,shutil,sys; '
             'assert shutil.which("java") is None,"Java is reachable in rehearsal PATH"; '
             'token=sys.stdin.buffer.readline().decode().rstrip("\\n") if os.environ.pop("DAWN_REHEARSAL_TOKEN_STDIN",None) else ""; '
             'os.environ.update({"GITHUB_TOKEN":token} if token else {}); '
             'os.execvpe(sys.argv[1],sys.argv[1:],os.environ)')
    return [*argv, '/usr/bin/python3', '-B', '-c', probe, *map(str, command)]


def run(root, work, command, *, network=False, timeout=600):
    return subprocess.run(sandbox(root, work, command, network=network),
                          input=api_token_input() if network else None,
                          capture_output=True, timeout=timeout)


def extract_root(archive, destination):
    # The verified distro contains absolute links such as /etc/mtab. Keep those
    # links intact; tar_filter prevents later members from escaping through them.
    with tarfile.open(archive, 'r:gz') as bundle:
        for member in bundle:
            require(member.isfile() or member.isdir() or member.issym() or member.islnk(),
                    'special file in the Ubuntu root filesystem')
        bundle.extractall(destination, filter='tar')


def prepare(destination, cache, *, profile='install'):
    destination, cache = Path(destination).absolute(), Path(cache).absolute()
    require(not destination.exists() and not destination.is_symlink(), 'new rehearsal root required')
    value = specification()
    require(profile in value['profiles'], 'unknown rehearsal dependency profile')
    signature = verify_signature(value)
    root = value['rootfs']
    archive = cache / (root['sha256'] + '.tar.gz')
    fetch.cached(root['url'], root['sha256'], archive)
    verify_pin(archive, root['sha256'])
    selected = value['profiles'][profile]
    by_name = {row['name']: row for row in value['packages']}
    require(len(by_name) == len(value['packages']) and len(set(selected)) == len(selected)
            and set(selected) <= by_name.keys(), 'duplicate or missing rehearsal package pin')
    packages = [by_name[name] for name in selected]
    for row in packages:
        path = cache / 'packages' / (row['sha256'] + '.deb')
        acquire_package(row, path)
        verify_pin(path, row['sha256'])
    destination.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix='.native-root-', dir=destination.parent))
    try:
        extract_root(archive, staging)
        for name in ('work', 'packages', 'proc', 'dev', 'tmp'):
            (staging / name).mkdir(exist_ok=True)
        # The distribution owns library and certificate layout. Use its dpkg,
        # maintainer scripts and update-ca-certificates without host installation.
        # Preserve the authenticated resolver's order and configure each package
        # before the next one's Pre-Depends, rather than merely unpacking all.
        package_names = ['/packages/' + row['sha256'] + '.deb' for row in packages]
        argv = ['/usr/bin/bwrap', '--unshare-all', '--die-with-parent', '--new-session',
                '--uid', '0', '--gid', '0', '--cap-drop', 'ALL', '--clearenv', '--bind', str(staging), '/',
                '--ro-bind', str(cache / 'packages'), '/packages', '--proc', '/proc',
                '--dev', '/dev', '--setenv', 'PATH', SEARCH_PATH,
                '--setenv', 'DEBIAN_FRONTEND', 'noninteractive', '--setenv', 'LANG', 'C.UTF-8',
                '/bin/sh', '-ec', 'for package do dpkg --install "$package"; done',
                'configure', *package_names]
        result = subprocess.run(argv, capture_output=True, timeout=300)
        evidence = Path(tempfile.mkdtemp(prefix='configuration-', dir=cache))
        (evidence / 'stdout').write_bytes(result.stdout)
        (evidence / 'stderr').write_bytes(result.stderr)
        (evidence / 'result.json').write_text(json.dumps({'exit_code': result.returncode,
                                                       'profile': profile}) + '\n')
        require(result.returncode == 0, 'rehearsal package configuration failed: ' +
                result.stderr.decode('utf-8', 'replace')[-4000:])
        (staging / 'var/log/rehearsal-configure.stdout').write_bytes(result.stdout)
        (staging / 'var/log/rehearsal-configure.stderr').write_bytes(result.stderr)
        # DNS is runtime configuration, never a borrowed runtime or CA store.
        resolv = staging / 'etc/resolv.conf'
        if resolv.is_symlink():
            resolv.unlink()
        resolv.write_bytes(Path('/etc/resolv.conf').read_bytes())
        assert_no_java(staging)
        receipt = {'schema': 1, 'kind': 'native-rehearsal-root', 'profile': profile,
                   'rootfs_sha256': root['sha256'], 'signature': signature,
                   'specification_sha256': fetch.digest(MANIFEST.read_bytes()),
                   'packages': [{'name': row['name'], 'version': row['version'],
                                 'sha256': row['sha256']} for row in packages],
                   'dns_sha256': fetch.digest(resolv.read_bytes()), 'java_free': True,
                   'configuration_stdout_sha256': fetch.digest(result.stdout),
                   'configuration_stderr_sha256': fetch.digest(result.stderr)}
        (staging / 'rehearsal-root.json').write_text(json.dumps(receipt, indent=2) + '\n')
        staging.rename(destination)
    finally:
        if staging.exists():
            shutil.rmtree(staging)
    return receipt


def install(root, installer, tag, prefix, assets=None, *, environment='rehearsal'):
    """Run the original standalone installer against the actual old installation."""
    prefix = Path(prefix).absolute()
    work = prefix.parent
    work.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.installer-attempt-', dir=work) as temporary:
        stage = Path(temporary)
        shutil.copyfile(installer, stage / 'install-native.py')
        inside = '/work/' + stage.name
        command = ['/usr/bin/python3', inside + '/install-native.py', '--tag', tag,
                   '--env', environment, '--prefix', '/work/' + prefix.name]
        if assets is not None:
            shutil.copytree(assets, stage / 'assets')
            command += ['--from-dir', inside + '/assets']
        return run(root, work, command, network=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='operation', required=True)
    build = sub.add_parser('prepare')
    build.add_argument('--out', type=Path, required=True)
    build.add_argument('--cache', type=Path, required=True)
    build.add_argument('--profile', choices=('install', 'hello'), default='install')
    execute = sub.add_parser('run')
    execute.add_argument('--root', type=Path, required=True)
    execute.add_argument('--work', type=Path, required=True)
    execute.add_argument('--network', action='store_true')
    execute.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.operation == 'prepare':
        print(json.dumps(prepare(args.out, args.cache, profile=args.profile)))
    else:
        command = args.command[1:] if args.command[:1] == ['--'] else args.command
        require(command, 'rehearsal command required')
        result = run(args.root, args.work, command, network=args.network)
        sys.stdout.buffer.write(result.stdout)
        sys.stderr.buffer.write(result.stderr)
        return result.returncode
    return 0
