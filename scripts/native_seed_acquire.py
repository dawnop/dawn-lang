"""Acquire once, verify every input, and run qualification without a network."""
import argparse
import json
import os
import re
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import urllib.parse

import native_fetch as fetch
from native_seed import builder, contract as c, lockchain

ROOT = Path(__file__).resolve().parents[1]


def runner_mirrors(apt=Path('/etc/apt')):
    """Read the configured Ubuntu mirrors without refreshing APT metadata."""
    uris = []
    files = [apt / 'sources.list', *sorted((apt / 'sources.list.d').glob('*.list')),
             *sorted((apt / 'sources.list.d').glob('*.sources'))]
    for path in files:
        if not path.is_file():continue
        text = path.read_text()
        if path.suffix == '.sources':
            for paragraph in re.split(r'\n\s*\n', text):
                fields, previous = {}, None
                for line in paragraph.splitlines():
                    if line.startswith('#'):continue
                    if line[:1].isspace() and previous:
                        fields[previous] += ' ' + line.strip()
                    elif ':' in line:
                        previous, value = line.split(':',1)
                        fields[previous] = value.strip()
                if fields.get('Enabled','yes').lower() == 'no' or 'deb' not in fields.get('Types','').split():continue
                if any(s == 'noble' or s.startswith('noble-') for s in fields.get('Suites','').split()):
                    uris.extend(fields.get('URIs','').split())
        else:
            uris.extend(re.findall(r'^deb\s+(?:\[[^]]*\]\s+)?(\S+)\s+noble(?:-\S+)?(?:\s|$)',text,re.M))
    mirrors = []
    for uri in uris:
        if uri.startswith('mirror+file:'):
            path = Path(urllib.parse.urlsplit(uri).path).resolve()
            fetch.require(path.is_relative_to(apt), 'APT mirror list must be local configuration')
            values = [line.split()[0] for line in path.read_text().splitlines() if line.strip() and not line.lstrip().startswith('#')]
        else:values = [uri]
        for value in values:
            parsed = urllib.parse.urlsplit(value)
            if parsed.scheme not in ('http','https') or not parsed.hostname:continue
            if not parsed.path.rstrip('/').endswith('/ubuntu'):continue
            fetch.require(not parsed.username and not parsed.password and not parsed.query and not parsed.fragment,
                          'APT mirror URI must not contain credentials, query or fragment')
            value = value.rstrip('/')
            if value not in mirrors:mirrors.append(value)
    return mirrors


def package_sources(row, mirrors):
    origin = 'https://archive.ubuntu.com/ubuntu/'
    fetch.require(row['url'].startswith(origin + 'pool/'), 'unexpected isolation package path')
    path = row['url'].removeprefix(origin)
    fetch.require('..' not in Path(path).parts and re.fullmatch(r'\d{8}T\d{6}Z',row['snapshot_id']),
                  'invalid isolation package snapshot')
    urls = [mirror.rstrip('/') + '/' + path for mirror in mirrors]
    urls += ['https://snapshot.ubuntu.com/ubuntu/' + row['snapshot_id'] + '/' + path, row['url']]
    return list(dict.fromkeys(urls))


def acquire_package(row, destination, *, mirrors=None):
    """Reject bad bytes from one source, then try the next pinned source."""
    destination = Path(destination)
    if destination.exists() or destination.is_symlink():
        return fetch.cached(row['url'], row['sha256'], destination)
    urls = package_sources(row, runner_mirrors() if mirrors is None else mirrors)
    for index, url in enumerate(urls, 1):
        evidence = dict(name='package:' + row['name'], attempt=1, source_index=index,
                        source_url=url, pin=row['sha256'], snapshot_id=row['snapshot_id'])
        try:
            data = fetch.bytes_url(url,row['sha256'])
        except (OSError, fetch.IntegrityError) as exc:
            fetch.record(dict(evidence,state='source-failed',error_type=type(exc).__name__,
                              http_status=getattr(exc,'code',None),integrity_error=isinstance(exc,fetch.IntegrityError)))
            continue
        destination.parent.mkdir(parents=True,exist_ok=True)
        fd, temporary = tempfile.mkstemp(prefix='.package-',dir=destination.parent)
        try:
            with os.fdopen(fd,'wb') as stream:stream.write(data)
            os.replace(temporary,destination)
        finally:
            if os.path.exists(temporary):os.unlink(temporary)
        fetch.record(dict(evidence,state='source-selected',response_sha256=fetch.digest(data)))
        return data
    raise fetch.FetchError('all configured isolation package sources failed: ' + row['name'])


def subject_path(mode):
    active = ROOT / 'scripts/native-seed-lock.json'
    if mode in ('initial', 'mechanism') and not lockchain.present(active.parent):
        return ROOT / 'scripts/native-seed-candidate-v0.104.0.json'
    return active


def specification(mode):
    path = subject_path(mode)
    subject = builder.load_lock(path, release=path.name == lockchain.LOCK_NAME)
    pins = c.read_json(ROOT / 'scripts/native-fetch-inputs.json')
    # The source commit pins the seed pair's Git objects. The mutable dispatch
    # checkout is platform bootstrap, not part of the reusable input cache.
    return dict(schema=1, kind='native-shared-input-pins', subject=subject,
                downloads=pins, bootstrap={name:(ROOT / 'scripts' / name).read_text() for name in
                ('seed-release.txt', 'seed-checksums.txt', 'seed-std-checksums.txt')})


def key(mode):
    return c.digest(c.canonical(specification(mode)))


def inventory(directory):
    rows = []
    for path in sorted(Path(directory).rglob('*')):
        fetch.require(not path.is_symlink(), 'shared input contains a symlink')
        if path.is_file():
            rows.append(dict(path=path.relative_to(directory).as_posix(), size=path.stat().st_size,
                             sha256=c.digest(path.read_bytes())))
        else:
            fetch.require(path.is_dir(), 'shared input contains a special file')
    return rows


def verify_inventory(directory, expected):
    fetch.require(inventory(directory) == expected, 'shared input inventory or SHA-256 differs')


def verify_cache(directory, mode):
    """Never trust a cache's own inventory to authorize its bytes."""
    directory = Path(directory)
    spec = specification(mode)
    inventory(directory)  # Reject links and special files before any reader.
    fetch.require(c.read_json(directory / 'pins.json') == spec, 'cached pin set differs')
    pins = spec['downloads']
    # These functions validate every existing item against repository pins;
    # a missing item is also fatal here, before the online acquisition helpers.
    expected = ['source.bundle', 'pins.json', c.ASSET]
    expected += ['jdk-downloads/' + r['sha256'] + '.tar.gz' for r in pins['jdks']]
    expected += ['packages/' + r['name'] + '.deb' for r in pins['isolation_packages']]
    tag = spec['bootstrap']['seed-release.txt'].strip()
    expected += ['cache/seeds/' + tag + '/seed.jar', 'cache/seeds/std-' + tag]
    expected += ['cache/coursier/' + r['url'].replace('https://', 'https/', 1) for r in pins['artifacts']]
    for name in expected:
        fetch.require((directory / name).exists() and not (directory / name).is_symlink(), 'incomplete input cache: ' + name)
    for row in pins['jdks']:
        fetch.cached(row['url'], row['sha256'], directory / 'jdk-downloads' / (row['sha256'] + '.tar.gz'))
    for row in pins['isolation_packages']:
        fetch.cached(row['url'], row['sha256'], directory / 'packages' / (row['name'] + '.deb'))
    fetch.prepare_jvm(directory / 'cache')
    fetch.seed(spec['subject'], directory / c.ASSET)
    # Import locally in a disposable repository, never from the public remote.
    with tempfile.TemporaryDirectory(prefix='native-input-git-') as temporary:
        fetch.command(['git', 'init', '-q', temporary])
        fetch.command(['git', '-C', temporary, 'fetch', '--no-tags', directory / 'source.bundle',
                       'refs/native-inputs/pair:refs/native-inputs/pair'])
        commit = spec['subject']['seed']['commit']
        fetch.require(fetch.command(['git', '-C', temporary, 'rev-parse', 'refs/native-inputs/pair']).decode().strip() == commit,
                      'cached source commit differs')
        fetch.command(['git', '-C', temporary, 'fsck', '--no-reflogs', '--no-dangling', commit])
        fetch.record(dict(name='cache:source.bundle', attempt=1, state='success', pin=commit,
                          response_sha256=c.digest((directory / 'source.bundle').read_bytes())))
    return spec


def acquire(directory, mode):
    directory = Path(directory)
    if directory.exists():
        verify_cache(directory, mode)
        return
    directory.mkdir(parents=True)
    spec = specification(mode)
    c.atomic_json(directory / 'pins.json', spec)
    pins = spec['downloads']
    for row in pins['jdks']:
        fetch.cached(row['url'], row['sha256'], directory / 'jdk-downloads' / (row['sha256'] + '.tar.gz'))
    for row in pins['isolation_packages']:
        acquire_package(row, directory / 'packages' / (row['name'] + '.deb'))
    fetch.prepare_jvm(directory / 'cache')
    fetch.seed(spec['subject'], directory / c.ASSET)
    commit = spec['subject']['seed']['commit']
    # The full Actions checkout normally contains the pinned ancestor. Avoid
    # another public fetch and never turn that checkout into a shallow repo.
    present = subprocess.run(['git', '-C', str(ROOT), 'cat-file', '-e', commit + '^{commit}'], capture_output=True)
    if present.returncode:
        fetch.acquire('git:' + commit,
            lambda: fetch.command(['git', 'fetch', '--no-tags', 'origin', commit]),
            lambda _: fetch.require(c.git(ROOT, 'rev-parse', commit + '^{commit}').decode().strip() == commit,
                                    'fetched source commit differs'), pin=commit)
    fetch.command(['git', 'fsck', '--no-reflogs', '--no-dangling', commit])
    ref = 'refs/native-inputs/pair'
    fetch.command(['git', 'update-ref', ref, commit])
    try:
        fetch.command(['git', 'bundle', 'create', directory / 'source.bundle', ref], timeout=300)
    finally:
        fetch.command(['git', 'update-ref', '-d', ref])
    verify_cache(directory, mode)


def pack(directory, mode, destination, origin_run):
    verify_cache(directory, mode)
    # Dynamic producer evidence belongs to this dispatch, never a stale cache.
    with tempfile.TemporaryDirectory(prefix='native-input-dispatch-') as temporary:
        stage = Path(temporary)
        shutil.copytree(directory, stage / 'inputs')
        if mode == 'promotion':
            from native_seed import provenance
            commit = c.git(ROOT, 'rev-parse', 'HEAD').decode().strip()
            execution = provenance.hosted(commit)
            fetch.require(origin_run and origin_run.isdigit(), 'explicit origin run required')
            info = fetch.api(f'repos/{execution["repository"]}/actions/runs/{origin_run}',
                lambda v: fetch.require(v.get('head_sha') == commit and v.get('path') == '.github/workflows/release.yml'
                    and v.get('status') == 'completed' and v.get('conclusion') == 'success', 'origin run differs'), pin=commit)
            fetch.artifact(origin_run, 'native-origin', stage / 'origin', commit)
            c.atomic_json(stage / 'origin-run.json', info)
        log = os.environ.get('NATIVE_FETCH_LOG')
        if log:
            shutil.copyfile(log, stage / 'acquire-attempts.jsonl')
        rows = inventory(stage)
        c.atomic_json(stage / 'manifest.json', rows)
        with tarfile.open(destination, 'w:gz') as archive:
            for path in sorted(stage.iterdir()):
                archive.add(path, arcname=path.name)
    return c.digest(Path(destination).read_bytes())


def unpack(archive, expected, destination, mode):
    fetch.require(c.digest(Path(archive).read_bytes()) == expected, 'input artifact digest differs')
    destination = Path(destination)
    fetch.require(not destination.exists(), 'new shared input destination required')
    with tarfile.open(archive, 'r:gz') as bundle:
        names = bundle.getnames()
        fetch.require(len(names) == len(set(names)), 'duplicate input artifact member')
        for member in bundle:
            fetch.require((member.isfile() or member.isdir()) and not Path(member.name).is_absolute()
                          and '..' not in Path(member.name).parts, 'unsafe input artifact member')
        bundle.extractall(destination, filter='data')
    rows = c.read_json(destination / 'manifest.json')
    (destination / 'manifest.json').unlink()
    verify_inventory(destination, rows)
    verify_cache(destination / 'inputs', mode)
    c.atomic_json(destination / 'manifest.json', rows)
    c.atomic_json(destination / 'transport.json', dict(artifact_sha256=expected, pin_set_sha256=key(mode)))


def materialize(directory, work, mode):
    directory, work = Path(directory), Path(work)
    verify_cache(directory / 'inputs', mode)
    source = directory / 'inputs'
    for name in ('manifest.json', 'transport.json', 'acquire-attempts.jsonl'):
        shutil.copyfile(directory / name, work / ('input-' + name if name != 'acquire-attempts.jsonl' else name))
    shutil.copytree(source / 'cache', work / 'cache')
    shutil.copyfile(source / c.ASSET, work / c.ASSET)
    fetch.command(['git', 'fetch', '--no-tags', source / 'source.bundle', 'refs/native-inputs/pair:refs/native-inputs/pair'])
    # The SDK helper sees only a preverified local archive and cannot download.
    for feature in ('21', '26'):
        fetch.jdk(feature, 'temurin', source / ('jdk-' + feature))
    if mode == 'promotion':
        shutil.copytree(directory / 'origin', work / 'origin')
        shutil.copyfile(directory / 'origin-run.json', work / 'origin-run.json')


def offline_command(command, hosted=False):
    if hosted:
        fetch.require(os.environ.get('GITHUB_ACTIONS') == 'true' and
                      os.environ.get('RUNNER_ENVIRONMENT') == 'github-hosted',
                      'privileged network setup requires the hosted qualification runner')
        # Create only a network namespace, then drop back to the runner UID
        # with an empty capability bounding set. The original cold sandbox
        # must remain free to create its own single user namespace.
        return ['sudo', '-n', '-E', 'unshare', '--net', '--', 'setpriv',
                '--reuid=' + str(os.getuid()), '--regid=' + str(os.getgid()),
                '--init-groups', '--bounding-set=-all', '--inh-caps=-all', '--ambient-caps=-all',
                '--', '/usr/bin/env', 'PATH=' + os.environ['PATH'], 'HOME=' + os.environ['HOME'], *command]
    return ['/usr/bin/bwrap', '--unshare-net', '--die-with-parent', '--new-session',
            '--cap-drop', 'ALL', '--bind', '/', '/', '--proc', '/proc', '--dev', '/dev', *command]


def network_check():
    parent = os.environ['NATIVE_PARENT_NETNS']
    current = os.readlink('/proc/self/ns/net')
    fetch.require(parent != current, 'root did not enter a new network namespace')
    status = Path('/proc/self/status').read_text()
    fetch.require(re.search(r'^CapBnd:\s+0+$',status,re.M), 'root retained a capability bounding set')
    with socket.socket(socket.AF_INET,socket.SOCK_STREAM) as stream:
        stream.settimeout(2)
        result = stream.connect_ex(('1.1.1.1',443))
    fetch.require(result != 0, 'external connection succeeded inside an offline root')
    fetch.record(dict(name='root-network',attempt=1,state='offline-network-verified',
                      pin='separate-network-namespace-and-no-capabilities',connect_errno=result))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('command', choices=('key', 'acquire', 'pack', 'unpack', 'materialize', 'offline', 'execute'))
    p.add_argument('--hosted', action='store_true')
    p.add_argument('--mode', choices=('initial','mechanism','pairs','promotion'), default='mechanism')
    p.add_argument('--directory', type=Path)
    p.add_argument('--work', type=Path)
    p.add_argument('--archive', type=Path)
    p.add_argument('--sha256')
    p.add_argument('--origin-run', default='')
    raw = sys.argv[1:]
    split = raw.index('--') if '--' in raw else len(raw)
    command = raw[split+1:]
    args = p.parse_args(raw[:split])
    if args.command == 'key':
        print(key(args.mode))
    elif args.command == 'acquire':
        acquire(args.directory, args.mode)
    elif args.command == 'pack':
        print(pack(args.directory, args.mode, args.archive, args.origin_run))
    elif args.command == 'unpack':
        unpack(args.archive, args.sha256, args.directory, args.mode)
    elif args.command == 'materialize':
        materialize(args.directory, args.work, args.mode)
    elif args.command == 'execute':
        network_check()
        os.execvpe(command[0],command,os.environ)
    else:
        fetch.require(command, 'offline command required')
        entry = [sys.executable, '-B', str(ROOT / 'scripts/native-seed-acquire.py'), 'execute', '--', *command]
        env = dict(os.environ,NATIVE_PARENT_NETNS=os.readlink('/proc/self/ns/net'))
        raise SystemExit(subprocess.run(offline_command(entry,hosted=args.hosted),env=env).returncode)


if __name__ == '__main__':
    main()
