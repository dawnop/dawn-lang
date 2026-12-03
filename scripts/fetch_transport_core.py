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
    selected = log or os.environ.get('NATIVE_FETCH_LOG')
    if selected:
        path = Path(selected)
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open('a') as output:
            output.write(line + '\n')
    if not QUIET.get():
        print('NATIVE_FETCH_ATTEMPT ' + line, file=sys.stderr, flush=True)


def transient(exc):
    status = getattr(exc, 'code', None)
    if status is not None:
        return status == 429 or 500 <= status <= 599
    if isinstance(exc, FetchError):
        return exc.retryable
    reason = exc.reason if isinstance(exc, urllib.error.URLError) else exc
    if isinstance(reason, ssl.SSLError):
        return isinstance(reason, ssl.SSLEOFError) or 'UNEXPECTED_EOF' in str(reason)
    return isinstance(exc, (urllib.error.URLError, TimeoutError, ConnectionError,
                            socket.timeout, subprocess.TimeoutExpired, http.client.IncompleteRead))


def backoff(attempt):
    return random.uniform(0, min(BACKOFF_CAP, BACKOFF_BASE * 2 ** (attempt - 1)))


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
            header = getattr(exc, 'headers', {}).get('Retry-After') if getattr(exc, 'headers', None) else None
            if retry and status == 429 and header is not None:
                try:
                    hint = header.strip()
                    requested = max(0, int(hint)) if hint.isdigit() else max(0, (
                        email.utils.parsedate_to_datetime(hint) - datetime.datetime.now(datetime.timezone.utc)).total_seconds())
                    wait = max(wait, requested)
                except (ValueError, TypeError, OverflowError, AttributeError):
                    pass
            if wait > BACKOFF_CAP or wait >= remaining() or waited + wait > MAX_BACKOFF:
                retry, wait = False, 0
            record(dict(row, state='transport-error', error_type=type(exc).__name__, http_status=status,
                        retry=retry, backoff_seconds=wait, retry_after=header,
                        jitter_cap_seconds=min(BACKOFF_CAP, BACKOFF_BASE * 2 ** (attempt-1)),
                        backoff_budget_seconds=MAX_BACKOFF, total_elapsed_seconds=time.monotonic()-overall,
                        elapsed_seconds=time.monotonic()-started), log)
            if not retry:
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
        with urllib.request.urlopen(url, timeout=min(30, remaining())) as response:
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


def command(argv, *, cwd=None, timeout=45):
    argv = list(map(str, argv))
    included = argv[:2] == ['gh', 'api']
    if included:
        argv.insert(2, '--include')
    result = subprocess.run(list(map(str, argv)), cwd=cwd, capture_output=True, timeout=min(timeout, remaining()))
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
        retry = bool(re.search(r'(?:HTTP |error: )(429|5[0-9]{2})|timed? out|[Tt]imeout|[Cc]onnection|[Cc]ould not resolve|EOF|[Cc]ouldn.t connect|[Cc]onnection reset', error))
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



def url_bytes(url, *, timeout=60, limit=None):
    with urllib.request.urlopen(url, timeout=min(timeout, remaining())) as response:
        return response.read() if limit is None else response.read(limit)


def redirect_url(url):
    with urllib.request.urlopen(url, timeout=min(60, remaining())) as response:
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
