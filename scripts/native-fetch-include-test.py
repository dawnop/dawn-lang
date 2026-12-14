#!/usr/bin/env python3
"""Pin how `gh api --include` framing is removed before JSON validation.

The transport adds `--include` to every `gh api` call so a failed request
keeps its rate-limit headers. `gh` frames those headers differently per mode,
and the v0.107.0 release run failed because `--paginate --slurp` opens with
`[` before the first header block, which an anchored strip never matched.
Fixtures copy the framing observed from gh 2.97.0 byte for byte (a bare `\\n`
after the status line, `\\r\\n` elsewhere, `\\n,` between slurped pages)
while keeping bodies small; `--live` repeats the check against the real API.
Every caller of the shared core is mocked elsewhere, so only this file
exercises the real `command` adapter against each mode.
"""
from pathlib import Path
import importlib.util
import json
import sys
from unittest.mock import patch

import fetch_transport_core as f

ROOT = Path(__file__).resolve().parents[1]


def head(status, *rows):
    # gh writes the status line with a bare LF and every header with CRLF.
    lines = [f'HTTP/2.0 {status}\n'] + [name + ': ' + value + '\r\n' for name, value in rows]
    return ''.join(lines).encode() + b'\r\n'


OK = head('200 OK', ('Access-Control-Allow-Origin', '*'), ('Content-Type', 'application/json; charset=utf-8'),
          ('Link', '<https://api.github.com/repositories/1/releases?per_page=1&page=2>; rel="next"'),
          ('X-Github-Request-Id', 'ABCD:1234'), ('X-Ratelimit-Remaining', '4999'))
LAST = head('200 OK', ('Access-Control-Allow-Origin', '*'), ('X-Ratelimit-Remaining', '4998'))
# JSON escapes control characters, so a header-shaped string inside a body
# reaches the wire as `\r\n` escapes; the parse must still never touch it.
TRAP = 'HTTP/2.0 200 OK\r\nHeader: x\r\n\r\nkept'
PAGE1 = json.dumps([{'tag_name': 'v2', 'body': TRAP}], separators=(',', ':')).encode()
PAGE2 = json.dumps([{'tag_name': 'v1', 'body': 'A request HTTP/1.1 module for Dawn'}], separators=(',', ':')).encode()
PRETTY = b'{\r\n  "message": "API rate limit exceeded",\r\n  "status": "403"\r\n}'


class Result:
    def __init__(self, stdout, returncode=0, stderr=b''):
        self.stdout, self.returncode, self.stderr = stdout, returncode, stderr


def run(argv, stdout, returncode=0, stderr=b''):
    with patch.object(f.subprocess, 'run', return_value=Result(stdout, returncode, stderr)) as call:
        try:
            return f.command(argv)
        finally:
            assert call.call_args.args[0][:3] == ['gh', 'api', '--include']


def failure(argv, stdout, stderr):
    try:
        run(argv, stdout, 1, stderr)
    except f.FetchError as exc:
        return exc
    raise AssertionError('failed API command accepted')


def refused(argv, stdout):
    try:
        run(argv, stdout)
    except f.IntegrityError:
        return
    raise AssertionError('malformed framing accepted: ' + repr(stdout[:40]))


SLURP = ['gh', 'api', '--paginate', '--slurp', 'repos/o/r/releases?per_page=100']
PAGED = ['gh', 'api', '--paginate', 'repos/o/r/releases?per_page=100']
SINGLE = ['gh', 'api', 'repos/o/r/releases/tags/v1']


def slurp_pages():
    raw = run(SLURP, b'[' + OK + PAGE1 + b'\n,' + LAST + PAGE2 + b']')
    # Byte-identical to what gh prints for the same pages without --include.
    assert raw == b'[' + PAGE1 + b',' + PAGE2 + b']', raw[:80]
    value = f.json_value(raw)
    assert [[r['tag_name'] for r in page] for page in value] == [['v2'], ['v1']]
    assert value[0][0]['body'] == TRAP and value[1][0]['body'].startswith('A request HTTP/1.1')
    assert f.json_value(run(SLURP, b'[' + OK + PAGE1 + b']')) == [json.loads(PAGE1)]
    assert f.json_value(run(SLURP, b'[' + OK + b'{"artifacts":[]}\n,' + LAST + b'{"artifacts":[]}]')) == \
        [{'artifacts': []}, {'artifacts': []}]


def header_shaped_bodies():
    # The trap string survives every mode, including a raw (non-JSON) body.
    assert f.json_value(run(SINGLE, OK + PAGE1)) == json.loads(PAGE1)
    assert run(PAGED, OK + PAGE1 + b'\n' + LAST + PAGE2) == PAGE1 + b'\n' + PAGE2
    binary = b'PK\x03\x04\xff\xfe\nHTTP/1.1 200 OK\r\nX: y\r\n\r\n[]'
    assert run(['gh', 'api', 'repos/o/r/actions/artifacts/1/zip'], OK + binary) == binary


def paged_documents():
    import native_fetch  # noqa: F401  (its import puts the release evidence reader on the path)
    import release_evidence as evidence
    raw = run(PAGED, OK + PAGE1 + b'\n' + LAST + PAGE2)
    assert evidence.decode_pages(raw.decode(), 'path') == [json.loads(PAGE1), json.loads(PAGE2)]


def malformed_framing():
    refused(SLURP, OK + PAGE1)                                  # slurp without its array
    refused(SLURP, b'[' + OK + PAGE1 + b'\n,' + PAGE2 + b']')   # second page lost its headers
    refused(SLURP, b'[' + OK + PAGE1 + b'\n,' + LAST + PAGE2)   # truncated before `]`
    refused(SLURP, b'[' + OK + PAGE1 + b']trailing')
    refused(SLURP, b'[' + OK + b'[{"tag_name":"v2"}')           # truncated page body
    refused(PAGED, OK + PAGE1 + b'\n' + PAGE2)
    refused(PAGED, PAGE1)
    refused(SINGLE, PAGE1)


def slurp_errors():
    limited = head('429 Too Many Requests', ('Retry-After', '83'), ('X-Ratelimit-Reset', '1001'),
                   ('X-Github-Request-Id', 'SECRET:1'))
    for stdout in (b'[' + OK + PAGE1 + b'\n,' + limited + PRETTY + b']',   # second page refused
                   b'[' + limited + PRETTY + b']'):                         # first page refused
        exc = failure(SLURP, stdout, b'gh: API rate limit exceeded (HTTP 429)\n')
        assert exc.code == 429 and f.transient(exc) and f.rate_limit_signals(exc) == ['http429']
        assert exc.headers == {'retry-after': '83', 'Retry-After': '83', 'x-ratelimit-reset': '1001'}, exc.headers
        assert f.rate_wait(exc) == (83, 'retry-after')
    forbidden = head('403 Forbidden', ('Retry-After', '7'), ('X-Ratelimit-Remaining', '0'),
                     ('X-Ratelimit-Reset', '1001'), ('Set-Cookie', 'secret'))
    exc = failure(SLURP, b'[' + OK + PAGE1 + b'\n,' + forbidden + PRETTY + b']',
                  b'gh: API rate limit exceeded (HTTP 403)\n')
    assert exc.code == 403 and f.transient(exc)
    assert f.rate_limit_signals(exc) == ['remaining-zero', 'retry-after', 'error-message']
    assert exc.headers == {'retry-after': '7', 'Retry-After': '7', 'x-ratelimit-reset': '1001',
                           'x-ratelimit-remaining': '0'}, exc.headers
    # Non-slurp pagination reports the refused page, not page one's 200.
    exc = failure(PAGED, OK + PAGE1 + b'\n' + forbidden + PRETTY, b'gh: Forbidden (HTTP 403)\n')
    assert exc.headers['retry-after'] == '7' and 'remaining-zero' in f.rate_limit_signals(exc)
    # An ordinary denial on a later page stays a terminal failure.
    plain = head('403 Forbidden', ('X-Ratelimit-Remaining', '4000'))
    exc = failure(SLURP, b'[' + OK + PAGE1 + b'\n,' + plain + b'{"message":"denied"}]', b'gh: denied (HTTP 403)\n')
    assert exc.code == 403 and not f.transient(exc) and f.rate_limit_signals(exc) == []
    # Unparseable error framing still yields a classified failure.
    exc = failure(SLURP, b'[' + limited + b'<html>', b'gh: (HTTP 429)\n')
    assert exc.code == 429 and exc.headers['Retry-After'] == '83'
    try:
        run(SLURP, b'[' + head('404 Not Found') + b'{"message":"Not Found"}]', 1, b'gh: Not Found (HTTP 404)\n')
    except f.NotFound:
        pass
    else:
        raise AssertionError('404 not classified')


def slurp_retry():
    forbidden = head('403 Forbidden', ('Retry-After', '7'), ('X-Ratelimit-Remaining', '0'))
    outputs = [Result(b'[' + OK + PAGE1 + b'\n,' + forbidden + PRETTY + b']', 1, b'gh: (HTTP 403)\n'),
               Result(b'[' + OK + PAGE1 + b'\n,' + LAST + PAGE2 + b']')]
    token = f.QUIET.set(True)
    try:
        with patch.object(f.subprocess, 'run', side_effect=outputs) as call, patch.object(f.time, 'sleep') as sleep:
            raw = f.acquire('slurp', lambda: f.command(SLURP), f.json_value, pin='test')
    finally:
        f.QUIET.reset(token)
    assert call.call_count == 2 and sleep.call_args.args[0] >= 7 and len(f.json_value(raw)) == 2


def archive_listing():
    # The incident call site, unmocked down to the subprocess boundary.
    spec = importlib.util.spec_from_file_location('qualification_asset', ROOT / 'scripts/native-seed-archive.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    page = lambda tag: json.dumps([{'tag_name': tag, 'draft': False, 'prerelease': False, 'assets': [],
                                    'body': TRAP}]).encode()
    stdout = b'[' + OK + page('v2') + b'\n,' + LAST + page('v1') + b']'
    token = f.QUIET.set(True)
    try:
        with patch.object(f.subprocess, 'run', return_value=Result(stdout)):
            value = json.loads(module.gh('api', '--paginate', '--slurp', 'repos/o/r/releases?per_page=100'))
    finally:
        f.QUIET.reset(token)
    assert [p[0]['tag_name'] for p in value] == ['v2', 'v1'] and value[0][0]['body'] == TRAP


def live():
    import repo_env
    endpoint = f'repos/{repo_env.github_repo()}/releases?per_page=100'
    raw = f.command(['gh', 'api', '--paginate', '--slurp', endpoint], timeout=120)
    value = f.json_value(raw)
    assert type(value) is list and len(value) >= 2 and all(type(p) is list for p in value), len(value)
    print(f'LIVE {endpoint}: {len(raw)} bytes, {len(value)} pages, {sum(map(len, value))} releases, '
          f'sha256 {f.digest(raw)}')
    import native_fetch  # noqa: F401
    import release_evidence
    pages = release_evidence.decode_pages(f.command(['gh', 'api', '--paginate', endpoint], timeout=120).decode(), endpoint)
    assert pages == value, 'paginate and slurp disagree'
    print(f'LIVE --paginate: {len(pages)} documents, identical to the slurped pages')


def main():
    if sys.argv[1:] == ['--live']:
        live()
        return
    failures = []
    for name, action in [('slurp pages lose only their framing', slurp_pages),
                         ('header-shaped bodies survive every mode', header_shaped_bodies),
                         ('non-slurp pages stay separate documents', paged_documents),
                         ('malformed framing is refused', malformed_framing),
                         ('slurp failures keep the refused page headers', slurp_errors),
                         ('slurp rate limit honors Retry-After', slurp_retry),
                         ('qualification archive release listing', archive_listing)]:
        try:
            action()
        except Exception as exc:
            failures.append(name)
            print(f'RED {name}: {type(exc).__name__}: {exc}'[:400])
        else:
            print('OK ' + name)
    if failures:
        raise SystemExit(1)
    print('OK gh api --include framing controls')


if __name__ == '__main__':
    main()
