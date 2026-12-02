"""Verified external acquisition for qualification and release orchestration.

Only transfers are retried. Validation is outside the transport exception
handler, so a wrong digest or origin stops the first successful response.
The builder, standalone installer and source launcher remain unchanged.
"""
import hashlib
import email.utils
import datetime
import http.client
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

ATTEMPTS = 4
MAX_BACKOFF = 900
ROOT = Path(__file__).resolve().parents[2]


class IntegrityError(ValueError):
    pass


def require(value, message):
    if not value:
        raise IntegrityError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def record(row, log=None):
    line = json.dumps(dict(schema=1, kind='native-external-fetch', **row), sort_keys=True)
    selected = log or os.environ.get('NATIVE_FETCH_LOG')
    if selected:
        path = Path(selected)
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open('a') as output:
            output.write(line + '\n')
    print('NATIVE_FETCH_ATTEMPT ' + line, file=sys.stderr, flush=True)


def transient(exc):
    if isinstance(exc, FetchError):
        return exc.retryable
    if isinstance(exc, urllib.error.HTTPError):
        return exc.code in (403, 408, 429, 500, 502, 503, 504)
    return isinstance(exc, (urllib.error.URLError, TimeoutError, ConnectionError,
                            socket.timeout, subprocess.TimeoutExpired, http.client.IncompleteRead))


def acquire(name, operation, validate, *, pin, log=None):
    waited = 0
    for attempt in range(1, ATTEMPTS + 1):
        started = time.monotonic()
        row = dict(name=name, attempt=attempt, pin=pin)
        record(dict(row, state='started', elapsed_seconds=0), log)
        try:
            value = operation()
        except IntegrityError:
            record(dict(row, state='integrity-error', retry=False, elapsed_seconds=time.monotonic()-started), log)
            raise
        except (OSError, subprocess.SubprocessError, http.client.IncompleteRead) as exc:
            retry = transient(exc) and attempt < ATTEMPTS
            wait = 2 ** (attempt - 1) if retry else 0
            status = getattr(exc, 'code', None)
            header = getattr(exc, 'headers', {}).get('Retry-After') if getattr(exc, 'headers', None) else None
            if retry and status == 429:
                wait = 60 * 2 ** (attempt - 1)
                if header is not None:
                    try:
                        wait = max(0, int(header)) if header.isdigit() else max(0, (
                            email.utils.parsedate_to_datetime(header) - datetime.datetime.now(datetime.timezone.utc)).total_seconds())
                    except (ValueError, TypeError, OverflowError):
                        pass
                # Do not shorten a server's requested delay. Refuse when it
                # exceeds the per-acquisition budget instead of retrying early.
                if waited + wait > MAX_BACKOFF:
                    retry, wait = False, 0
            record(dict(row, state='transport-error', error_type=type(exc).__name__, http_status=getattr(exc, 'code', None),
                        retry=retry, backoff_seconds=wait, retry_after=header,
                        backoff_budget_seconds=MAX_BACKOFF,
                        elapsed_seconds=time.monotonic()-started), log)
            if not retry:
                raise
            time.sleep(wait)
            waited += wait
            continue
        try:
            validate(value)
        except Exception:
            record(dict(row, state='integrity-error', retry=False,
                        response_sha256=digest(value) if isinstance(value, bytes) else None,
                        elapsed_seconds=time.monotonic()-started), log)
            raise
        record(dict(row, state='success',
                    response_sha256=digest(value) if isinstance(value, bytes) else None,
                    elapsed_seconds=time.monotonic()-started), log)
        return value


def bytes_url(url, expected, *, log=None):
    require(re.fullmatch('[0-9a-f]{64}', expected), 'a SHA-256 pin is required')
    def transfer():
        with urllib.request.urlopen(url, timeout=30) as response:
            return response.read()
    def validate(data):
        require(digest(data) == expected, 'download SHA-256 mismatch: ' + url)
    return acquire(url, transfer, validate, pin=expected, log=log)


class FetchError(OSError):
    def __init__(self, message, retryable=False, code=None, headers=None):
        super().__init__(message)
        self.retryable = retryable
        self.code = code
        self.headers = headers or {}


class NotFound(FetchError):
    pass


def command(argv, *, cwd=ROOT, timeout=45):
    argv = list(map(str, argv))
    included = argv[:2] == ['gh', 'api']
    if included:
        argv.insert(2, '--include')
    result = subprocess.run(list(map(str, argv)), cwd=cwd, capture_output=True, timeout=timeout)
    headers = {}
    output = result.stdout
    if included:
        pattern = rb'HTTP/[0-9.]+ [0-9]{3}[^\r\n]*\r?\n(?:[^\r\n]+\r?\n)*\r?\n'
        first = re.match(pattern, output)
        if first:
            for line in first[0].decode('utf-8', 'replace').splitlines()[1:]:
                if ':' in line:
                    name, value = line.split(':', 1)
                    headers[name.lower()] = value.strip()
            output = output[first.end():]
            if '--paginate' in argv:
                output = re.sub(pattern, b'', output)
    if result.returncode:
        error = result.stderr.decode('utf-8', 'replace')
        if 'HTTP 404' in error:
            raise NotFound('external object not found', code=404)
        retry = bool(re.search(r'(?:HTTP |error: )(403|408|429|50[0234])|timed? out|[Tt]imeout|[Cc]onnection|[Cc]ould not resolve|EOF|[Cc]ouldn.t connect|[Cc]onnection reset', error))
        status = re.search(r'(?:HTTP |error: )([0-9]{3})', error)
        raise FetchError('external transfer failed: ' + str(argv[0]), retry, int(status[1]) if status else None,
                         {'Retry-After':headers['retry-after']} if 'retry-after' in headers else {})
    return output


def json_value(raw):
    def constant(name):
        raise IntegrityError('invalid JSON constant: ' + name)
    def unique(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, 'duplicate JSON key')
            result[key] = value
        return result
    try:
        return json.loads(raw, object_pairs_hook=unique, parse_constant=constant)
    except (ValueError, TypeError) as exc:
        raise IntegrityError('invalid external JSON') from exc


def coordinate():
    import repo_env
    return repo_env.github_repo()


def api(endpoint, validate, *, pin):
    raw = acquire(endpoint, lambda: command(['gh', 'api', endpoint]),
                  lambda data: validate(json_value(data)), pin=pin)
    return json_value(raw)


def cached(url, expected, destination):
    destination = Path(destination)
    if destination.exists() or destination.is_symlink():
        require(destination.is_file() and not destination.is_symlink(), 'cache must be a regular file')
        return acquire('cache:' + destination.name, destination.read_bytes,
                       lambda data: require(digest(data) == expected, 'cached SHA-256 mismatch'), pin=expected)
    data = bytes_url(url, expected)
    destination.parent.mkdir(parents=True, exist_ok=True)
    import tempfile
    fd, temporary = tempfile.mkstemp(prefix='.fetch-', dir=destination.parent)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data)
        os.replace(temporary, destination)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return data


def git_commit(repo, commit):
    require(re.fullmatch('[0-9a-f]{40}', commit), 'a full Git commit pin is required')
    def validate(_):
        actual = command(['git', 'rev-parse', commit + '^{commit}'], cwd=repo).decode().strip()
        require(actual == commit, 'fetched Git commit differs')
        command(['git', 'fsck', '--no-reflogs', '--no-dangling', commit], cwd=repo)
    return acquire('git:' + commit,
                   lambda: command(['git', 'fetch', '--no-tags', '--depth', '1', 'origin', commit], cwd=repo),
                   validate, pin=commit)


def seed(lock, destination):
    value = lock['seed']
    url = 'https://github.com/' + coordinate() + '/releases/download/' + value['tag'] + '/' + value['asset']
    data = cached(url, value['sha256'], destination)
    require(len(data) == value['size'], 'native seed size differs')
    Path(destination).chmod(0o755)
    return data


def tree_digest(files):
    sha = hashlib.sha256()
    for name, data in sorted(files.items()):
        sha.update(f'{len(data)} ./{name}\n'.encode()); sha.update(data)
    return sha.hexdigest()


def prepare_jvm(cache):
    """Populate only pinned bytes; the unchanged JVM recipe runs afterwards."""
    import io
    import shutil
    import tarfile
    import tempfile
    tag = (ROOT / 'scripts/seed-release.txt').read_text().strip()
    def pin_file(name):
        rows = [s.split()[0] for s in (ROOT / ('scripts/' + name)).read_text().splitlines()
                if len(s.split()) == 2 and s.split()[1] == tag]
        require(len(rows) == 1, 'missing unique JVM bootstrap pin')
        return rows[0]
    cache = Path(cache)
    cached('https://github.com/' + coordinate() + '/releases/download/' + tag + '/dawn-selfhost.jar',
           pin_file('seed-checksums.txt'), cache / 'seeds' / tag / 'seed.jar')
    # The released std is independently pinned, including when a tag moves.
    expected = pin_file('seed-std-checksums.txt')
    target = cache / 'seeds' / ('std-' + tag)
    def std_files():
        require(not target.is_symlink() and not any(p.is_symlink() for p in target.rglob('*')), 'std cache contains a symlink')
        return {p.relative_to(target).as_posix(): p.read_bytes() for p in target.rglob('*') if p.is_file()}
    if target.exists():
        acquire('cached-std:' + tag, std_files,
                lambda files: require(tree_digest(files) == expected, 'cached std digest differs'), pin=expected)
    else:
        def transfer():
            command(['git', 'fetch', '--no-tags', '--depth', '1', 'origin', 'refs/tags/' + tag], cwd=ROOT)
            return command(['git', 'archive', 'FETCH_HEAD', 'std'], cwd=ROOT)
        files = {}
        def validate(raw):
            with tarfile.open(fileobj=io.BytesIO(raw)) as archive:
                for member in archive:
                    require(member.isdir() or member.isfile(), 'std archive contains links or special files')
                    if member.isfile():
                        name = member.name.removeprefix('std/')
                        require(member.name.startswith('std/') and '..' not in Path(name).parts,
                                'invalid std archive path')
                        require(name not in files, 'duplicate std path')
                        files[name] = archive.extractfile(member).read()
            require(tree_digest(files) == expected, 'bootstrap std digest differs')
        acquire('git-std:' + tag, transfer, validate, pin=expected)
        target.parent.mkdir(parents=True, exist_ok=True)
        staging = Path(tempfile.mkdtemp(prefix='.std-', dir=target.parent))
        try:
            for name, data in files.items():
                path = staging / name; path.parent.mkdir(parents=True, exist_ok=True); path.write_bytes(data)
            staging.rename(target)
        finally:
            if staging.exists(): shutil.rmtree(staging)
    manifest = json_value((ROOT / 'scripts/native-fetch-inputs.json').read_bytes())
    locked = {s.split()[2]: s.split()[1] for s in (ROOT / 'selfhost/dawn.lock').read_text().splitlines()
              if s.startswith('artifact ')}
    jars = {row['url'].rsplit('/', 1)[1]: row['sha256'] for row in manifest['artifacts'] if row['url'].endswith('.jar')}
    require(jars == locked, 'offline JVM pins differ from dawn.lock')
    for row in manifest['artifacts']:
        url = row['url']; require(url.startswith('https://repo1.maven.org/maven2/'), 'unexpected Maven origin')
        dest = cache / 'coursier' / url.replace('https://', 'https/', 1)
        data = cached(url, row['sha256'], dest)
        # Coursier bookkeeping is derived from SHA-256-verified bytes, never
        # downloaded as a weaker replacement for the reviewed pins.
        base = dest.with_name('.' + dest.name)
        Path(str(base) + '.checked').touch()
        Path(str(base) + '__sha1').write_text(hashlib.sha1(data).hexdigest())
        Path(str(base) + '__sha1.computed').write_bytes(hashlib.sha1(data).digest())
        Path(str(base) + '__md5').write_text(hashlib.md5(data).hexdigest())


def artifact(run, name, destination, commit, *, expected_names=None):
    """Pin an immutable Actions ZIP before any byte is extracted."""
    import io
    import zipfile
    endpoint = f'repos/{coordinate()}/actions/runs/{run}/artifacts?per_page=100'
    def valid(info):
        require(info.get('total_count') == len(info.get('artifacts', [])), 'artifact enumeration incomplete')
        for row in info['artifacts']:
            require(row.get('workflow_run', {}).get('head_sha') == commit, 'artifact source differs')
    info = api(endpoint, valid, pin=commit)
    matched = [r for r in info['artifacts'] if r['name'] == name]
    require(len(matched) == 1 and not matched[0]['expired'], 'missing, duplicate or expired artifact')
    row = matched[0]; expected = row['digest'].removeprefix('sha256:')
    require(re.fullmatch('[0-9a-f]{64}', expected), 'artifact has no SHA-256 pin')
    def validate(raw):
        require(digest(raw) == expected, 'artifact ZIP digest differs')
    raw = acquire('artifact:' + str(row['id']),
                  lambda: command(['gh', 'api', f'repos/{coordinate()}/actions/artifacts/{row["id"]}/zip'], timeout=300),
                  validate, pin=expected)
    destination = Path(destination); destination.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(io.BytesIO(raw)) as archive:
        require(expected_names is None or sorted(archive.namelist()) == sorted(expected_names), 'unexpected artifact members')
        require(archive.testzip() is None and len(archive.namelist()) == len(set(archive.namelist())), 'invalid artifact ZIP')
        for member in archive.infolist():
            path = Path(member.filename)
            require(not path.is_absolute() and '..' not in path.parts and
                    ((member.external_attr >> 16) & 0o170000) != 0o120000, 'unsafe artifact path')
        archive.extractall(destination)


def origin_downloads(installer, tag, mode, commit):
    """Keep the original installer as protocol authority, adapting only reads."""
    from contextlib import contextmanager
    @contextmanager
    def scope():
        original = installer.download
        def checked(url):
            def validate(raw):
                value = json_value(raw)
                if '/releases/tags/' in url:
                    require(value.get('tag_name') == tag and value.get('draft') is False and
                            value.get('prerelease') is (mode == 'rehearsal'), 'origin release identity differs')
                else:
                    if '/git/ref/' in url:
                        require(value.get('ref') == 'refs/tags/' + tag, 'origin ref identity differs')
                    if '/git/tags/' in url:
                        require(value.get('sha') == url.rsplit('/', 1)[-1], 'origin tag object digest differs')
                    obj = value.get('object', {})
                    require(obj.get('type') in ('tag', 'commit') and
                            re.fullmatch('[0-9a-f]{40}', obj.get('sha', '')), 'invalid origin tag object')
                    if obj['type'] == 'commit':
                        require(obj['sha'] == commit, 'origin tag/metadata commit mismatch')
            return acquire(url, lambda: original(url), validate,
                           pin=dict(tag=tag, environment=mode, commit=commit))
        installer.download = checked
        try:
            yield
        finally:
            installer.download = original
    return scope()


def release_info(tag, *, repo=None):
    repo = repo or coordinate()
    def validate(info):
        require(info.get('tag_name') == tag, 'release tag identity differs')
        rows = info.get('assets', [])
        require(len({a['name'] for a in rows}) == len(rows), 'duplicate release assets')
    return api(f'repos/{repo}/releases/tags/{tag}', validate, pin=dict(tag=tag))


def release_asset(tag, name, *, repo=None, expected=None):
    repo = repo or coordinate()
    info = release_info(tag, repo=repo)
    rows = [r for r in info['assets'] if r['name'] == name]
    require(len(rows) == 1, 'missing release asset: ' + name)
    pin = rows[0].get('digest', '').removeprefix('sha256:')
    require(re.fullmatch('[0-9a-f]{64}', pin), 'release asset has no SHA-256 pin')
    require(expected is None or expected == pin, 'release digest differs from pinned bytes')
    return bytes_url(f'https://github.com/{repo}/releases/download/{tag}/{name}', pin)


def results(run, destination, commit):
    info = api(f'repos/{coordinate()}/actions/runs/{run}/artifacts?per_page=100',
               lambda v: require(v['total_count'] == len(v['artifacts']), 'incomplete result enumeration'), pin=commit)
    for row in info['artifacts']:
        if row['name'].startswith('qualification-result-'):
            artifact(run, row['name'], Path(destination) / row['name'], commit)



def previous_api(current, destination):
    repo = coordinate()
    releases = api(f'repos/{repo}/releases?per_page=100',
                   lambda v: require(type(v) is list and all('tag_name' in r for r in v), 'invalid release listing'),
                   pin=dict(repository=repo, purpose='previous-pub-api'))
    previous = next((r for r in releases if not r['draft'] and not r['prerelease'] and
                     r['tag_name'] != current), None)
    if previous is None or not any(r['name'] == 'dawn-pub-api.json' for r in previous['assets']):
        return
    data = release_asset(previous['tag_name'], 'dawn-pub-api.json')
    json_value(data)
    destination = Path(destination); destination.mkdir(parents=True, exist_ok=True)
    (destination / 'dawn-pub-api.json').write_bytes(data)


def isolation_tools(apt_log):
    require(os.environ.get('GITHUB_ACTIONS') == 'true' and
            os.environ.get('RUNNER_ENVIRONMENT') == 'github-hosted',
            'isolation package acquisition requires the hosted qualification runner')
    options = ['-o', 'Acquire::Retries=0', '-o', 'Acquire::http::Timeout=30',
               '-o', 'Acquire::https::Timeout=30', '-o', 'APT::Update::Error-Mode=any']
    for args in (['update'], ['install', '-y', 'bubblewrap', 'strace', 'apparmor-profiles']):
        def transfer():
            result = subprocess.run(['sudo', 'apt-get', *options, *args],
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=180,
                                    env=dict(os.environ, LANG='C', LC_ALL='C'))
            with Path(apt_log).open('ab') as output: output.write(result.stdout)
            if result.returncode:
                error = result.stdout.decode('utf-8', 'replace')
                if any(s in error for s in ('Hash Sum mismatch', 'File has unexpected size', 'not signed', 'signatures were invalid', 'NO_PUBKEY')):
                    raise IntegrityError('APT authenticated digest or signature mismatch')
                raise FetchError('APT acquisition failed', bool(re.search(
                    r'Failed to fetch|[Cc]onnect|[Tt]imed out|[Tt]emporary failure|429|50[0234]', error)))
            return result.stdout
        acquire('apt:' + args[0], transfer, lambda raw: None,
                pin='Ubuntu signed Release and package SHA256; unauthenticated packages forbidden')


def jdk(feature, distribution, destination):
    import tempfile
    import tarfile
    import shutil
    destination = Path(destination)
    require(not destination.exists(), 'JDK destination must be new')
    if distribution == 'graalvm':
        require(feature == '21', 'the metadata producer requires locked GraalVM 21')
        platform = json_value((ROOT / 'scripts/java-metadata/jdk21.lock.json').read_bytes())['platform']
        url, sha = platform['archive_url'], platform['archive_sha256']
    else:
        manifest = json_value((ROOT / 'scripts/native-fetch-inputs.json').read_bytes())
        rows = [r for r in manifest['jdks'] if r['feature'] == feature and r['distribution'] == distribution]
        require(len(rows) == 1, 'missing or duplicate reviewed JDK pin')
        url, sha = rows[0]['url'], rows[0]['sha256']
        require(url.startswith('https://github.com/adoptium/temurin' + feature + '-binaries/releases/download/') and
                ('OpenJDK' + feature + 'U-jdk_x64_linux_hotspot_') in url and
                re.fullmatch('[0-9a-f]{64}', sha), 'invalid reviewed JDK pin')
    archive = destination.parent / 'jdk-downloads' / (sha + '.tar.gz')
    cached(url, sha, archive)
    destination.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix='.jdk-', dir=destination.parent))
    try:
        with tarfile.open(archive, 'r:gz') as bundle: bundle.extractall(staging, filter='data')
        roots = list(staging.iterdir())
        require(len(roots) == 1 and (roots[0] / 'bin/java').is_file(), 'invalid JDK archive layout')
        release = (roots[0] / 'release').read_bytes()
        if distribution == 'graalvm':
            require(digest(release) == platform['release_sha256'], 'GraalVM release digest differs')
        else:
            require(re.search(rb'^JAVA_VERSION="' + feature.encode() + rb'(?:[."]|$)', release, re.M),
                    'installed JDK major differs')
        roots[0].rename(destination)
    finally:
        shutil.rmtree(staging)
    record(dict(name='jdk:' + distribution + ':' + feature, attempt=1, state='verified-jdk',
                pin=sha, java_sha256=digest((destination / 'bin/java').read_bytes())))
    if os.environ.get('GITHUB_ENV'):
        with open(os.environ['GITHUB_ENV'], 'a') as stream:
            stream.write(f'JAVA_HOME={destination}\nJAVA_HOME_{feature}_X64={destination}\n')
        with open(os.environ['GITHUB_PATH'], 'a') as stream: stream.write(str(destination / 'bin') + '\n')

def main():
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('jdk'); p.add_argument('--feature', choices=('21','26'), required=True); p.add_argument('--distribution', choices=('temurin','graalvm'), default='temurin'); p.add_argument('--out', type=Path, required=True)
    p = sub.add_parser('jvm'); p.add_argument('--cache', type=Path, required=True)
    p = sub.add_parser('isolation-tools'); p.add_argument('--apt-log', type=Path, required=True)
    p = sub.add_parser('previous-api'); p.add_argument('--current', required=True); p.add_argument('--out', type=Path, required=True)
    p = sub.add_parser('seed'); p.add_argument('--out', type=Path, required=True)
    for name in ('artifact', 'results'):
        p = sub.add_parser(name)
        p.add_argument('--run', required=True); p.add_argument('--commit', required=True); p.add_argument('--out', type=Path, required=True)
        if name == 'artifact':p.add_argument('--name', required=True)
    args = parser.parse_args()
    try:
        if args.command == 'jdk': jdk(args.feature, args.distribution, args.out)
        elif args.command == 'jvm': prepare_jvm(args.cache)
        elif args.command == 'isolation-tools': isolation_tools(args.apt_log)
        elif args.command == 'previous-api': previous_api(args.current, args.out)
        elif args.command == 'seed':
            from native_seed import builder
            lock = builder.load_lock(ROOT / 'scripts/native-seed-lock.json', release=True)
            seed(lock, args.out)
            git_commit(ROOT, lock['seed']['commit'])
        elif args.command == 'artifact': artifact(args.run, args.name, args.out, args.commit)
        else: results(args.run, args.out, args.commit)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print('REJECT external-fetch: ' + str(exc), file=__import__('sys').stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
