"""One bounded transfer and validation rule for hosted and standalone consumers.

Keep repository discovery out of this module so the release can embed its
exact source. Validation runs outside transfer exception handling: a received
wrong object is never repaired by another request.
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
import ssl
import random
import signal
import threading
from contextlib import contextmanager
import subprocess
import sys
import time
import urllib.error
import urllib.request
import urllib.parse

from contextvars import ContextVar
QUIET = ContextVar("consumer_fetch_quiet", default=False)
CONSUMER_LOG = None

ATTEMPTS = 4
MAX_BACKOFF = 900
BACKOFF_BASE = 2
BACKOFF_CAP = 60
TOTAL_SECONDS = 900
DEADLINE = ContextVar("fetch_deadline", default=None)


class IntegrityError(ValueError):
    pass


def require(value, message):
    if not value:
        raise IntegrityError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def record(row, log=None):
    line = json.dumps(dict(schema=1, kind='native-external-fetch', **row), sort_keys=True)
    for key in ('GITHUB_TOKEN', 'GH_TOKEN'):
        secret = os.environ.get(key)
        if secret:
            line = line.replace(json.dumps(secret)[1:-1], '[REDACTED]')
    selected = log or os.environ.get('NATIVE_FETCH_LOG')
    if selected:
        path = Path(selected)
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open('a') as output:
            output.write(line + '\n')
    if not QUIET.get():
        print('NATIVE_FETCH_ATTEMPT ' + line, file=sys.stderr, flush=True)


def response_headers(exc):
    return {name.lower(): str(value) for name, value in (getattr(exc, 'headers', None) or {}).items()}


def rate_signals(status, headers, text=''):
    if status == 429:
        return ['http429']
    if status != 403:
        return []
    signals = []
    if headers.get('x-ratelimit-remaining', '').strip() == '0':
        signals.append('remaining-zero')
    if 'retry-after' in headers:
        signals.append('retry-after')
    if re.search(r'rate[ -]?limit', text, re.I):
        signals.append('error-message')
    return signals


def rate_limit_signals(exc):
    cached = getattr(exc, '_rate_limit_signals', None)
    if cached is None:
        status = getattr(exc, 'code', None)
        headers = response_headers(exc)
        text = str(exc)
        if status == 403 and not rate_signals(status, headers, text) and isinstance(exc, urllib.error.HTTPError):
            try:
                text += exc.read(65536).decode('utf-8', 'replace')
            except (OSError, ValueError):
                pass
            finally:
                exc.close()
        cached = rate_signals(status, headers, text)
        exc._rate_limit_signals = cached
    return cached


def transient(exc):
    status = getattr(exc, 'code', None)
    if status is not None:
        return bool(rate_limit_signals(exc)) or 500 <= status <= 599
    if isinstance(exc, FetchError):
        return exc.retryable
    reason = exc.reason if isinstance(exc, urllib.error.URLError) else exc
    if isinstance(reason, ssl.SSLError):
        return isinstance(reason, ssl.SSLEOFError) or 'UNEXPECTED_EOF' in str(reason)
    return isinstance(exc, (urllib.error.URLError, TimeoutError, ConnectionError,
                            socket.timeout, subprocess.TimeoutExpired, http.client.IncompleteRead))


def backoff(attempt):
    return random.uniform(0, min(BACKOFF_CAP, BACKOFF_BASE * 2 ** (attempt - 1)))


def rate_wait(exc):
    headers = response_headers(exc)
    hint = headers.get('retry-after')
    if hint is not None:
        try:
            hint = hint.strip()
            delay = int(hint) if hint.isdigit() else (
                email.utils.parsedate_to_datetime(hint) - datetime.datetime.now(datetime.timezone.utc)).total_seconds()
            return max(0, delay), 'retry-after'
        except (ValueError, TypeError, OverflowError, AttributeError):
            pass
    reset = headers.get('x-ratelimit-reset', '').strip()
    if reset.isdigit():
        return max(0, int(reset) - time.time()), 'rate-limit-reset'
    return 0, 'jitter'


def remaining():
    deadline = DEADLINE.get()
    return TOTAL_SECONDS if deadline is None else max(0, deadline - time.monotonic())


@contextmanager
def acquisition_deadline():
    started = time.monotonic()
    outer = DEADLINE.get()
    end = min(started + TOTAL_SECONDS, outer) if outer is not None else started + TOTAL_SECONDS
    token = DEADLINE.set(end)
    # Main-thread callers also bound arbitrary transfer/validation callbacks.
    # Worker I/O uses the same remaining deadline through the adapters below.
    main = threading.current_thread() is threading.main_thread()
    if main:
        previous = signal.getsignal(signal.SIGALRM)
        timer = signal.getitimer(signal.ITIMER_REAL)
        ours = timer[0] == 0 or end - started < timer[0]
        if ours:
            def expired(*_):
                raise FetchError('external acquisition total deadline exceeded')
            signal.signal(signal.SIGALRM, expired)
            signal.setitimer(signal.ITIMER_REAL, max(.000001, end - started))
    try:
        yield
    finally:
        DEADLINE.reset(token)
        if main and ours:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, previous)
            if timer[0]:
                signal.setitimer(signal.ITIMER_REAL, max(.000001, timer[0] - (time.monotonic() - started)), timer[1])


def acquire(name, operation, validate, *, pin, log=None):
    with acquisition_deadline():
        return _acquire(name, operation, validate, pin=pin, log=log)


def _acquire(name, operation, validate, *, pin, log=None):
    overall = time.monotonic()
    waited = 0
    for attempt in range(1, ATTEMPTS + 1):
        require(remaining() > 0, 'external acquisition deadline exhausted')
        started = time.monotonic()
        row = dict(name=name, attempt=attempt, pin=pin, total_budget_seconds=TOTAL_SECONDS,
                   total_elapsed_seconds=started-overall, remaining_seconds=remaining())
        record(dict(row, state='started', elapsed_seconds=0), log)
        try:
            value = operation()
        except IntegrityError:
            record(dict(row, state='integrity-error', retry=False, elapsed_seconds=time.monotonic()-started), log)
            raise
        except (OSError, subprocess.SubprocessError, http.client.IncompleteRead) as exc:
            retry = transient(exc) and attempt < ATTEMPTS
            wait = backoff(attempt) if retry else 0
            status = getattr(exc, 'code', None)
            headers = response_headers(exc)
            limited = rate_limit_signals(exc)
            requested, reason = rate_wait(exc) if retry and limited else (0, None)
            wait = max(wait, requested)
            exhausted = retry and (wait >= remaining() or waited + wait > MAX_BACKOFF)
            if exhausted:
                retry, wait = False, 0
            record(dict(row, state='transport-error', error_type=type(exc).__name__, http_status=status,
                        retry=retry, backoff_seconds=wait, retry_after=headers.get('retry-after'),
                        rate_limit_reset=headers.get('x-ratelimit-reset'), rate_limit_signals=limited,
                        server_wait_seconds=requested, wait_reason=reason, wait_budget_exceeded=bool(exhausted),
                        jitter_cap_seconds=min(BACKOFF_CAP, BACKOFF_BASE * 2 ** (attempt-1)),
                        backoff_budget_seconds=MAX_BACKOFF, total_elapsed_seconds=time.monotonic()-overall,
                        elapsed_seconds=time.monotonic()-started), log)
            if not retry:
                if exhausted and limited:
                    raise FetchError('rate limit wait exceeds the remaining acquisition budget', code=status) from None
                raise
            time.sleep(wait)
            waited += wait
            continue
        try:
            require(remaining() > 0, 'external acquisition deadline exhausted')
            validate(value)
        except Exception:
            record(dict(row, state='integrity-error', retry=False,
                        response_sha256=digest(value) if isinstance(value, bytes) else None,
                        elapsed_seconds=time.monotonic()-started), log)
            raise
        record(dict(row, state='success', total_elapsed_seconds=time.monotonic()-overall,
                    response_sha256=digest(value) if isinstance(value, bytes) else None,
                    elapsed_seconds=time.monotonic()-started), log)
        return value


def bytes_url(url, expected, *, log=None):
    require(re.fullmatch('[0-9a-f]{64}', expected), 'a SHA-256 pin is required')
    def transfer():
        with url_response(url, timeout=30) as response:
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


HEAD = r'HTTP/[0-9.]+ [0-9]{3}[^\r\n]*\r?\n((?:[^\r\n]+\r?\n)*)\r?\n'
HEAD_BYTES = re.compile(HEAD.encode())
HEAD_TEXT = re.compile(HEAD)


def header_fields(block):
    fields = {}
    for line in (block.decode('utf-8', 'replace') if isinstance(block, bytes) else block).splitlines():
        if ':' in line:
            name, value = line.split(':', 1)
            fields[name.lower()] = value.strip()
    return fields


def unframe(output, *, paginate, slurp, segments):
    """Return what `gh api` prints without --include, appending (headers, body) per response.

    gh frames each response as a header block followed by its body. A single
    request is one frame; --paginate concatenates frames with a newline;
    --slurp wraps them as `[frame\\n,frame]`. Header blocks are only accepted
    where a response starts, and a page ends where its JSON value ends, so a
    body that quotes a header is never rewritten. Any other shape raises
    ValueError; `segments` then still holds every response read before it,
    the last possibly with an unparsed body, so a failure keeps its headers.
    """
    if not paginate:
        head = HEAD_BYTES.match(output)
        if not head:
            raise ValueError('response headers missing')
        segments.append((header_fields(head[1]), output[head.end():]))
        return output[head.end():]
    text = output.decode('utf-8')
    decoder = json.JSONDecoder()
    space = re.compile(r'\s*')
    pos = 1 if slurp else 0
    if slurp and not text.startswith('['):
        raise ValueError('slurped pages are not an array')
    while True:
        head = HEAD_TEXT.match(text, space.match(text, pos).end())
        if not head:
            raise ValueError('page headers missing')
        start = space.match(text, head.end()).end()
        segments.append((header_fields(head[1]), text[start:].encode()))
        _, pos = decoder.raw_decode(text, start)
        segments[-1] = (segments[-1][0], text[start:pos].encode())
        pos = space.match(text, pos).end()
        if slurp:
            if text[pos:pos + 1] == ',':
                pos += 1
                continue
            if text[pos:pos + 1] != ']' or text[pos + 1:].strip():
                raise ValueError('slurped pages are not a closed array')
            return b'[' + b','.join(body for _, body in segments) + b']'
        if pos == len(text):
            return b'\n'.join(body for _, body in segments)


def command(argv, *, cwd=None, timeout=45):
    argv = list(map(str, argv))
    included = argv[:2] == ['gh', 'api']
    if included:
        argv.insert(2, '--include')
    result = subprocess.run(list(map(str, argv)), cwd=cwd, capture_output=True, timeout=min(timeout, remaining()))
    headers = {}
    output = result.stdout
    if included:
        segments = []
        try:
            output = unframe(output, paginate='--paginate' in argv, slurp='--slurp' in argv, segments=segments)
        except ValueError as exc:
            if not result.returncode:
                raise IntegrityError('unexpected gh api response framing') from exc
        # A failed page is the last frame gh wrote; classify by its headers and
        # body, never by an earlier page's 200 or by header names.
        if result.returncode and segments:
            headers, output = segments[-1]
    if result.returncode:
        error = result.stderr.decode('utf-8', 'replace')
        if 'HTTP 404' in error:
            raise NotFound('external object not found', code=404)
        retry = bool(re.search(r'(?:HTTP |error: )(429|5[0-9]{2})|timed? out|[Tt]imeout|[Cc]onnection|[Cc]ould not resolve|EOF|[Cc]ouldn.t connect|[Cc]onnection reset', error))
        status = re.search(r'(?:HTTP |error: )([0-9]{3})', error)
        status = int(status[1]) if status else None
        # Keep only classification signals, never an API response body or credentials.
        safe_headers = {k:v for k,v in headers.items() if k in ('retry-after','x-ratelimit-reset','x-ratelimit-remaining')}
        if 'retry-after' in safe_headers:
            safe_headers['Retry-After'] = safe_headers['retry-after']
        failure = FetchError('external transfer failed: ' + str(argv[0]), retry, status, safe_headers)
        failure._rate_limit_signals = rate_signals(status, headers, error + output.decode('utf-8', 'replace'))
        raise failure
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



def api_request(url):
    """Keep optional API credentials off URLs, redirects and evidence records."""
    token = os.environ.get('GITHUB_TOKEN')
    if not token:
        return url
    try:
        parsed = urllib.parse.urlsplit(url)
        allowed = (parsed.scheme == 'https' and parsed.hostname == 'api.github.com' and
                   parsed.port in (None, 443) and parsed.username is None and parsed.password is None)
    except ValueError:
        allowed = False
    if not allowed:
        return url
    require(token.isascii() and all(32 < ord(ch) < 127 for ch in token), 'invalid API authentication token')
    request = urllib.request.Request(url)
    # urllib's redirect handler copies headers but omits unredirected headers.
    request.add_unredirected_header('Authorization', 'Bearer ' + token)
    return request


@contextmanager
def url_response(url, *, timeout):
    request = api_request(url)
    try:
        with urllib.request.urlopen(request, timeout=min(timeout, remaining())) as response:
            yield response
    except urllib.error.HTTPError as exc:
        if isinstance(request, urllib.request.Request) and request.has_header('Authorization'):
            failure = FetchError('GitHub API request failed with HTTP ' + str(exc.code),
                                 code=exc.code, headers=response_headers(exc))
            failure._rate_limit_signals = rate_limit_signals(exc)
            exc.close()
            raise failure from None
        raise


def url_bytes(url, *, timeout=60, limit=None):
    with url_response(url, timeout=timeout) as response:
        return response.read() if limit is None else response.read(limit)


def redirect_url(url):
    with url_response(url, timeout=60) as response:
        return response.geturl()


def consumer_acquire(name, operation, validate, *, pin):
    # Preserve normal CLI streams while retaining every attempt, including
    # the first success. An explicit evidence path overrides the private log.
    global CONSUMER_LOG
    selected = os.environ.get('NATIVE_FETCH_LOG')
    if not selected:
        if CONSUMER_LOG is None:
            import tempfile
            with tempfile.NamedTemporaryFile(prefix='dawn-fetch-', suffix='.jsonl', delete=False) as stream:
                CONSUMER_LOG = stream.name
        selected = CONSUMER_LOG
    token = QUIET.set(True)
    try:
        return acquire(name, operation, validate, pin=pin, log=selected)
    finally:
        QUIET.reset(token)
